package app.plug.livecheck;

import app.plug.livecheck.LiveCheckPolicy.Answer;
import app.plug.livecheck.LiveCheckPolicy.Report;
import app.plug.livecheck.LiveCheckPolicy.Topic;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.regex.Pattern;
import org.springframework.jdbc.core.JdbcTemplate;

/** Read-only projection shared by Ask and NOW. No invitations, writes or raw text forwarding. */
public final class LivePlaceReader {
    public record Place(String placeId, String name) {}
    public record Context(Topic topic, List<Place> places) {}
    public record Prompt(Topic topic, String name) {}
    public record Evidence(Answer answer, PlaceWebFeed.WebAnswer webAnswer) {}
    private final JdbcTemplate db;
    private final PlaceWebFeed webFeed;

    public LivePlaceReader(JdbcTemplate db, PlaceWebFeed webFeed) {
        this.db = db;
        this.webFeed = webFeed;
    }

    private static final Pattern PREFIX = Pattern.compile(
            "^(how (?:busy|crowded|packed) is|(?:how long is the )?(?:line|wait|queue) at|"
            + "(?:(?:is|is there|are there) )?(?:any )?(?:open )?parking(?: (?:spots?|spaces?))?"
            + "(?: (?:available|easy))? (?:at|near)|is it open (?:right now )?at) (.+?)(?: right now)?[?]?$");
    private static final Pattern SUFFIX = Pattern.compile("^is (.+?) (busy|crowded|packed|quiet|open|closed)(?: right now)?[?]?$");

    public static Optional<Prompt> prompt(String text) {
        String normalized = text.strip().toLowerCase(Locale.ROOT).replaceAll("\\s+", " ");
        var match = PREFIX.matcher(normalized);
        if (match.matches()) {
            String question = match.group(1);
            Topic topic = question.contains("parking") ? Topic.parking
                    : question.startsWith("is it open") ? Topic.open
                    : question.endsWith(" is") ? Topic.busy : Topic.line;
            return Optional.of(new Prompt(topic, match.group(2)));
        }
        match = SUFFIX.matcher(normalized);
        if (match.matches()) {
            Topic topic = switch (match.group(2)) {
                case "open", "closed" -> Topic.open;
                default -> Topic.busy;
            };
            return Optional.of(new Prompt(topic, match.group(1)));
        }
        return Optional.empty();
    }

    List<Place> directory() {
        return db.query("""
                SELECT id,display_name FROM live_directory d WHERE NOT EXISTS (
                    SELECT 1 FROM live_directory other WHERE other.id<>d.id
                    AND lower(other.display_name)=lower(d.display_name))
                ORDER BY display_name,id LIMIT 50
                """, (r, i) -> new Place(r.getString(1), r.getString(2)));
    }

    public Optional<Context> match(String text) {
        return prompt(text).flatMap(prompt -> {
            var places = db.query("""
                    SELECT id,display_name FROM live_directory
                    WHERE lower(base_name)=? OR lower(display_name)=?
                    ORDER BY display_name,id LIMIT 11
                    """, (r, i) -> new Place(r.getString(1), r.getString(2)), prompt.name(), prompt.name());
            if (places.isEmpty()) return Optional.empty();
            // Neither a truncated list nor two indistinguishable names is a safe selection.
            if (places.size() > 10 || places.stream().map(p -> p.name().toLowerCase(Locale.ROOT))
                    .distinct().count() != places.size()) places = List.of();
            return Optional.of(new Context(prompt.topic(), places));
        });
    }

    record Hour(int hourUtc, String option) {}

    // One vote per person per UTC hour of day. Complete days keep live answers out of the baseline.
    List<Hour> trends(String place, Topic topic, Instant now) {
        Instant end = now.truncatedTo(java.time.temporal.ChronoUnit.DAYS);
        String options = topic == Topic.busy ? "quiet,moderate,busy" : "none,1-5,6-10,11-15,16-30,31+";
        return db.query("""
                WITH reports AS (
                    SELECT t.scout, t.id, t.answered_at AT TIME ZONE 'UTC' AS observed,
                           array_position(string_to_array(?, ','), t.reply) AS level
                    FROM live_checks c JOIN scout_tasks t ON t.check_id=c.id
                    JOIN users u ON u.id=t.scout AND u.status='active'
                    WHERE c.place_id=? AND c.topic=? AND NOT t.canceled
                      AND t.answered_at>=? AND t.answered_at<?
                ), votes AS (
                    SELECT DISTINCT ON (scout, extract(hour FROM observed))
                           extract(hour FROM observed) AS hour_utc, observed::date AS day, level
                    FROM reports WHERE level IS NOT NULL
                    ORDER BY scout, extract(hour FROM observed), observed DESC, id DESC
                )
                SELECT hour_utc, percentile_disc(0.5) WITHIN GROUP (ORDER BY level)
                FROM votes GROUP BY hour_utc HAVING count(*)>=3 AND count(DISTINCT day)>=3
                ORDER BY hour_utc
                """, (r, i) -> new Hour(r.getInt(1), options.split(",")[r.getInt(2) - 1]),
                options, place, topic.name(), Timestamp.from(end.minusSeconds(28L * 86400)), Timestamp.from(end));
    }

    public Evidence evidence(String place, Topic topic, Instant now, boolean allowWeb) {
        var reports = db.query("""
                SELECT DISTINCT ON (t.scout) t.reply,t.initials,t.answered_at FROM scout_tasks t
                JOIN live_checks c ON c.id=t.check_id JOIN users u ON u.id=t.scout
                JOIN live_directory d ON d.id=c.place_id
                WHERE c.place_id=? AND c.topic=? AND t.answered_at>? AND t.answered_at<=?
                AND t.reply<>'skip' AND NOT t.canceled AND u.status='active'
                ORDER BY t.scout,t.answered_at DESC,t.id DESC
                """, (r, i) -> {
            Instant at = r.getTimestamp(3).toInstant();
            return new Report(place, topic, r.getString(1), r.getString(2), at, at.plus(topic.lifetime));
        }, place, topic.name(), Timestamp.from(now.minus(topic.lifetime)), Timestamp.from(now));
        // Disagreement stays Unknown. A fallback must not settle a human conflict.
        var answer = LiveCheckPolicy.resolve(place, topic, now, reports).orElse(null);
        var web = allowWeb && reports.isEmpty() ? webFeed.lookup(place, topic, now) : null;
        return new Evidence(answer, web);
    }
}
