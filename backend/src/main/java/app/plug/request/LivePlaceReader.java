package app.plug.request;

import app.plug.request.LiveCheckPolicy.Answer;
import app.plug.request.LiveCheckPolicy.Report;
import app.plug.request.LiveCheckPolicy.Topic;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.regex.Pattern;
import org.springframework.jdbc.core.JdbcTemplate;

/** Read-only projection shared by Ask and NOW. No invitations, writes or raw text forwarding. */
final class LivePlaceReader {
    record Place(String placeId, String name) {}
    record Context(Topic topic, List<Place> places) {}
    record Prompt(Topic topic, String name) {}
    record Evidence(Answer answer, PlaceWebFeed.WebAnswer webAnswer) {}
    private final JdbcTemplate db;
    private final PlaceWebFeed webFeed;

    LivePlaceReader(JdbcTemplate db, PlaceWebFeed webFeed) {
        this.db = db;
        this.webFeed = webFeed;
    }

    private static final Pattern PREFIX = Pattern.compile(
            "^(how busy is|how long is the (?:line|wait) at|is parking easy at|is it open (?:right now )?at) (.+?)(?: right now)?[?]?$");
    private static final Pattern SUFFIX = Pattern.compile("^is (.+?) (busy|open)(?: right now)?[?]?$");

    static Optional<Prompt> prompt(String text) {
        String normalized = text.strip().toLowerCase(Locale.ROOT).replaceAll("\\s+", " ");
        var match = PREFIX.matcher(normalized);
        if (match.matches()) {
            Topic topic = switch (match.group(1)) {
                case "how busy is" -> Topic.busy;
                case "is parking easy at" -> Topic.parking;
                case "is it open at", "is it open right now at" -> Topic.open;
                default -> Topic.line;
            };
            return Optional.of(new Prompt(topic, match.group(2)));
        }
        match = SUFFIX.matcher(normalized);
        if (match.matches()) return Optional.of(new Prompt(Topic.valueOf(match.group(2)), match.group(1)));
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

    Optional<Context> match(String text) {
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

    Evidence evidence(String place, Topic topic, Instant now, boolean allowWeb) {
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
