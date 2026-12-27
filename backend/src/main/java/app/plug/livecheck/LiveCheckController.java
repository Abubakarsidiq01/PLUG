package app.plug.livecheck;

import app.plug.request.IdempotencyKey;
import app.plug.request.RequestService;

import app.plug.foundation.ApiException;
import app.plug.livecheck.LivePlaceReader.Place;
import app.plug.livecheck.LiveCheckPolicy.Topic;
import app.plug.request.RequestPayloads.PlaceProgress;
import app.plug.security.PlugPrincipal;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import org.slf4j.MDC;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.ResponseStatus;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/v1")
@Transactional
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.live-checks.enabled"}, havingValue = "true")
public class LiveCheckController {
    private final JdbcTemplate db;
    private final Clock clock;
    private final RequestService requests;

    public LiveCheckController(JdbcTemplate db, Clock clock, RequestService requests, PlaceWebFeed webFeed) {
        this.db = db;
        this.reader = new LivePlaceReader(db, webFeed);
        this.clock = clock;
        this.requests = requests;
    }

    record Start(@NotBlank @Pattern(regexp = "plc_[A-Za-z0-9-]{1,60}") String placeId, @NotNull Topic topic) {}
    private final LivePlaceReader reader;
    record Directory(List<Place> places) {}
    @com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.ALWAYS)
    record Result(String status, LiveCheckPolicy.Answer answer, PlaceWebFeed.WebAnswer webAnswer) {}
    @com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.ALWAYS)
    record Check(String checkId, String placeId, Topic topic, String status, PlaceProgress progress,
                 Instant expiresAt, Result result) {}
    record Preference(@NotNull Boolean enabled, String initials, Double latitude, Double longitude) {}
    record Saved(boolean enabled) {}
    @com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.ALWAYS)
    record Availability(Instant availableUntil) {}
    record Task(String taskId, String placeId, String placeName, Topic topic, Instant expiresAt) {}
    record Tasks(List<Task> tasks) {}
    record Reply(@NotNull Topic topic, @NotBlank String option) {}
    record Receipt(String taskId, String outcome, int creditsAwarded) {}

    private static ApiException missing() { return ApiException.notFound("This item is unavailable."); }
    private static ApiException invalid(String field) {
        return ApiException.validation(field, "invalid", "Check this value and try again.");
    }

    private void lock(PlugPrincipal caller, String key) {
        if (!IdempotencyKey.valid(key)) throw invalid("Idempotency-Key");
        requests.lockAccount(caller);
    }

    private void event(String id, String outcome) {
        db.update("INSERT INTO live_events(resource_id,outcome,request_id,recorded_at) VALUES(?,?,?,?)",
                id, outcome, MDC.get("request_id"), Timestamp.from(clock.instant()));
    }

    @GetMapping("/live-checks/places")
    public Directory directory() {
        return new Directory(reader.directory());
    }

    private void approved(String id) {
        if (db.queryForList("""
                SELECT l.place_id FROM live_places l JOIN live_directory d ON d.id=l.place_id
                WHERE l.place_id=? AND l.approved AND NOT EXISTS (
                    SELECT 1 FROM live_directory other WHERE other.id<>d.id
                    AND lower(other.display_name)=lower(d.display_name))
                FOR SHARE OF l
                """, String.class, id).isEmpty()) throw missing();
    }

    @GetMapping("/now")
    public Result current(@RequestParam(name = "place_id", required = false) String place,
            @RequestParam(name = "topic", required = false) String rawTopic) {
        Topic topic = approvedTopic(place, rawTopic);
        return evidence(place, topic, clock.instant(), false);
    }

    private Topic approvedTopic(String place, String rawTopic) {
        if (place == null || !place.matches("plc_[A-Za-z0-9-]{1,60}")) throw invalid("place_id");
        if (rawTopic == null) throw invalid("topic");
        Topic topic;
        try { topic = Topic.valueOf(rawTopic); }
        catch (IllegalArgumentException badTopic) { throw invalid("topic"); }
        approved(place);
        return topic;
    }

    record Trends(List<LivePlaceReader.Hour> hours) {}

    @GetMapping("/live-checks/trends")
    public Trends trends(@RequestParam(name = "place_id", required = false) String place,
                         @RequestParam(name = "topic", required = false) String rawTopic) {
        Topic topic = approvedTopic(place, rawTopic);
        if (topic != Topic.busy && topic != Topic.line) throw invalid("topic");
        return new Trends(reader.trends(place, topic, clock.instant()));
    }

    private Result evidence(String place, Topic topic, Instant now, boolean allowWeb) {
        var result = reader.evidence(place, topic, now, allowWeb);
        return new Result(result.answer() == null ? "unknown" : "answered", result.answer(), result.webAnswer());
    }

    @PostMapping("/live-checks")
    @ResponseStatus(HttpStatus.CREATED)
    public Check create(@AuthenticationPrincipal PlugPrincipal caller,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @Valid @RequestBody Start start) {
        lock(caller, key);
        requests.requireConsent(caller);
        var replay = requests.replay(caller, "live-start", key, start, Check.class);
        if (replay != null) return replay;
        approved(start.placeId());
        Instant now = clock.instant();
        var starts = db.query("SELECT started_at FROM live_checks WHERE requester=? AND started_at>? ORDER BY started_at DESC LIMIT 4",
                (r, i) -> r.getTimestamp(1).toInstant(), caller.userId(), Timestamp.from(now.minusSeconds(3600)));
        long wait = LiveCheckPolicy.retryAfterSeconds(now, starts);
        if (wait > 0) throw ApiException.rateLimited(Math.toIntExact(wait));
        if (!db.queryForList("""
                SELECT id FROM live_checks WHERE requester=? AND place_id=? AND topic=? AND NOT stopped AND expires_at>?
                """, caller.userId(), start.placeId(), start.topic().name(), Timestamp.from(now)).isEmpty()) {
            throw ApiException.conflict("You already have an active check for this question.");
        }
        String id = "chk_" + UUID.randomUUID();
        db.update("INSERT INTO live_checks(id,requester,place_id,topic,started_at,expires_at) VALUES(?,?,?,?,?,?)",
                id, caller.userId(), start.placeId(), start.topic().name(), Timestamp.from(now), Timestamp.from(now.plusSeconds(300)));
        invite(id, start.placeId(), caller.userId(), now);
        event(id, "created");
        Check check = read(caller, id);
        requests.remember(caller, "live-start", key, start, check);
        return check;
    }

    private static final String UNBLOCKED = """
            NOT EXISTS (SELECT 1 FROM live_blocks b WHERE
                (b.blocker=s.user_id AND b.blocked=c.requester) OR (b.blocked=s.user_id AND b.blocker=c.requester))
            """;

    private void invite(String id, String place, String requester, Instant now) {
        // Lock preference rows before counting. A concurrent check skips a busy Scout.
        var candidates = db.queryForList("""
                SELECT s.user_id FROM scout_preferences s JOIN users u ON u.id=s.user_id
                JOIN scout_presence p ON p.user_id=s.user_id JOIN live_checks c ON c.id=?
                WHERE p.place_id=? AND p.expires_at>? AND s.enabled AND s.user_id<>?
                AND u.status='active' AND u.account_type<>'guest' AND
                """ + UNBLOCKED + " ORDER BY random() LIMIT 50 FOR UPDATE OF s SKIP LOCKED",
                String.class, id, place, Timestamp.from(now), requester);
        if (candidates.isEmpty()) return;
        // A separate statement sees any invitations committed before we acquired the locks.
        // Ordinality retains the random draw even when a scout has reached either quota.
        db.update("""
                INSERT INTO scout_tasks(id, check_id, scout, invited_at)
                SELECT 'tsk_' || gen_random_uuid(), ?, eligible.scout, ?
                FROM (
                    SELECT c.scout FROM unnest(?::text[]) WITH ORDINALITY AS c(scout, position)
                    LEFT JOIN scout_tasks t ON t.scout=c.scout AND t.invited_at>?
                    GROUP BY c.position,c.scout
                    HAVING count(t.scout)<6 AND count(*) FILTER (WHERE t.invited_at>?)<2
                    ORDER BY c.position LIMIT 5
                ) eligible
                """, id, Timestamp.from(now), candidates.toArray(String[]::new),
                Timestamp.from(now.minusSeconds(86400)), Timestamp.from(now.minusSeconds(3600)));
    }

    @GetMapping("/live-checks/{id}")
    public Check read(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id) {
        Instant now = clock.instant();
        var rows = db.query("""
                SELECT c.place_id,c.topic,c.expires_at,c.stopped,count(t.id),count(*) FILTER(WHERE t.opened),
                count(*) FILTER(WHERE t.reply<>'skip') FROM live_checks c
                JOIN live_places l ON l.place_id=c.place_id AND l.approved
                LEFT JOIN scout_tasks t ON t.check_id=c.id WHERE c.id=? AND c.requester=? GROUP BY c.id
                """, (r, i) -> {
            Instant end = r.getTimestamp(3).toInstant();
            String state = r.getBoolean(4) ? "stopped" : end.isAfter(now) ? "asking" : "closed";
            String place = r.getString(1);
            Topic topic = Topic.valueOf(r.getString(2));
            return new Check(id, place, topic, state, new PlaceProgress(r.getInt(5), r.getInt(6), r.getInt(7)),
                    end, state.equals("closed") ? evidence(place, topic, now, r.getInt(7) == 0) : null);
        }, id, caller.userId());
        if (rows.isEmpty()) throw missing();
        return rows.getFirst();
    }

    @PostMapping("/live-checks/{id}/stop")
    public Check stop(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key) {
        lock(caller, key);
        var replay = requests.replay(caller, "live-stop", key, id, Check.class);
        if (replay != null) return replay;
        if (db.update("UPDATE live_checks SET stopped=true WHERE id=? AND requester=? AND NOT stopped AND expires_at>?",
                id, caller.userId(), Timestamp.from(clock.instant())) == 1) {
            db.update("UPDATE scout_tasks SET canceled=true WHERE check_id=? AND reply IS NULL", id);
            event(id, "stopped");
        }
        Check result = read(caller, id);
        requests.remember(caller, "live-stop", key, id, result);
        return result;
    }

    @Scheduled(fixedDelay = 15000)
    public void expirePresence() {
        Timestamp now = Timestamp.from(clock.instant());
        db.update("UPDATE scout_preferences SET enabled=false,initials=NULL,available_until=NULL WHERE enabled AND available_until<=?", now);
        db.update("DELETE FROM scout_presence WHERE expires_at<=?", now);
    }

    @GetMapping("/scout/preferences")
    public Availability availability(@AuthenticationPrincipal PlugPrincipal caller) {
        var dates = db.queryForList("""
                SELECT available_until FROM scout_preferences WHERE user_id=? AND enabled AND available_until>?
                """, Timestamp.class, caller.userId(), Timestamp.from(clock.instant()));
        return new Availability(dates.isEmpty() ? null : dates.getFirst().toInstant());
    }

    @PutMapping("/scout/preferences")
    public Saved preferences(@AuthenticationPrincipal PlugPrincipal caller, @Valid @RequestBody Preference body) {
        requests.lockAccount(caller);
        if (body.enabled()) requests.requireConsent(caller);
        String user = caller.userId();
        if (body.enabled() && (body.initials() == null || !body.initials().matches("[A-Z]{1,3}")
                || body.latitude() == null || body.longitude() == null
                || !(Math.abs(body.latitude()) <= 90 && Math.abs(body.longitude()) <= 180))) throw invalid("presence");
        if (!body.enabled() && (body.latitude() != null || body.longitude() != null || body.initials() != null)) throw invalid("enabled");
        Instant now = clock.instant();
        if (body.enabled()) {
            var prior = db.queryForList("""
                    SELECT last_latitude, last_longitude, last_location_at
                    FROM scout_preferences WHERE user_id=? AND last_location_at IS NOT NULL
                    """, user);
            if (!prior.isEmpty()) {
                double prevLat = ((Number) prior.getFirst().get("last_latitude")).doubleValue();
                double prevLon = ((Number) prior.getFirst().get("last_longitude")).doubleValue();
                Instant prevAt = ((Timestamp) prior.getFirst().get("last_location_at")).toInstant();
                long elapsedSeconds = Math.max(1L, java.time.Duration.between(prevAt, now).getSeconds());
                double meters = haversineMeters(prevLat, prevLon, body.latitude(), body.longitude());
                // Reject impossible travel (> 300 m/s or > 50 km inside 10 minutes).
                if ((meters > 50_000 && elapsedSeconds < 600) || (meters / elapsedSeconds > 300.0 && meters > 5_000)) {
                    throw ApiException.validation("presence", "impossible_travel",
                            "Your Scout location changed too quickly. Try again shortly.");
                }
            }
        }
        Timestamp end = body.enabled() ? Timestamp.from(now.plusSeconds(600)) : null;
        if (body.enabled()) {
            db.update("""
                    INSERT INTO scout_preferences(user_id,enabled,initials,available_until,last_latitude,last_longitude,last_location_at)
                    VALUES(?,?,?,?,?,?,?) ON CONFLICT(user_id)
                    DO UPDATE SET enabled=excluded.enabled,initials=excluded.initials,available_until=excluded.available_until,
                        last_latitude=excluded.last_latitude,last_longitude=excluded.last_longitude,last_location_at=excluded.last_location_at
                    """, user, true, body.initials(), end, body.latitude(), body.longitude(), Timestamp.from(now));
        } else {
            db.update("""
                    INSERT INTO scout_preferences(user_id,enabled,initials,available_until) VALUES(?,false,NULL,NULL) ON CONFLICT(user_id)
                    DO UPDATE SET enabled=false,initials=NULL,available_until=NULL
                    """, user);
        }
        db.update("DELETE FROM scout_presence WHERE user_id=?", user);
        if (body.enabled()) {
            db.update("""
                    INSERT INTO scout_presence SELECT ?,p.id,? FROM places p JOIN live_places l ON p.id=l.place_id
                    WHERE l.approved AND ST_DWithin(p.location,ST_SetSRID(ST_MakePoint(?,?),4326)::geography,500)
                    """, user, end,
                    Math.rint(body.longitude()*1000)/1000, Math.rint(body.latitude()*1000)/1000);
        } else {
            db.update("UPDATE scout_tasks SET canceled=true WHERE scout=? AND reply IS NULL", user);
        }
        event("scout", body.enabled() ? "opted_in" : "opted_out");
        return new Saved(body.enabled());
    }

    private static double haversineMeters(double lat1, double lon1, double lat2, double lon2) {
        double r = 6_371_000.0;
        double dLat = Math.toRadians(lat2 - lat1);
        double dLon = Math.toRadians(lon2 - lon1);
        double a = Math.sin(dLat / 2) * Math.sin(dLat / 2)
                + Math.cos(Math.toRadians(lat1)) * Math.cos(Math.toRadians(lat2))
                * Math.sin(dLon / 2) * Math.sin(dLon / 2);
        return 2 * r * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
    }

    private static final String ACTIVE = """
            FROM scout_tasks t JOIN live_checks c ON c.id=t.check_id
            JOIN live_places l ON l.place_id=c.place_id AND l.approved
            JOIN live_directory a ON a.id=l.place_id JOIN scout_preferences s ON s.user_id=t.scout AND s.enabled
            JOIN scout_presence p ON p.user_id=t.scout AND p.place_id=c.place_id
            WHERE t.scout=? AND NOT t.canceled AND NOT c.stopped AND c.expires_at>? AND p.expires_at>?
            AND t.reply IS NULL AND c.requester<>s.user_id AND
            """ + UNBLOCKED;

    @GetMapping("/scout/tasks")
    public Tasks tasks(@AuthenticationPrincipal PlugPrincipal caller) {
        Timestamp now = Timestamp.from(clock.instant());
        // Only rows actually changed by this reader emit an event, even for simultaneous opens.
        var tasks = db.query("""
                WITH visible AS (
                    SELECT t.id,c.place_id,a.display_name,c.topic,c.expires_at
                """ + ACTIVE + """
                    ORDER BY c.expires_at,t.id LIMIT 6
                ), opened AS (
                    UPDATE scout_tasks SET opened=true
                    WHERE id IN (SELECT id FROM visible) AND NOT opened RETURNING id
                ), logged AS (
                    INSERT INTO live_events(resource_id,outcome,request_id,recorded_at)
                    SELECT id,'opened',?,? FROM opened
                )
                SELECT id,place_id,display_name,topic,expires_at FROM visible ORDER BY expires_at,id
                """, (r, i) -> new Task(r.getString(1), r.getString(2), r.getString(3), Topic.valueOf(r.getString(4)),
                        r.getTimestamp(5).toInstant()), caller.userId(), now, now, MDC.get("request_id"), now);
        return new Tasks(tasks);
    }

    @PostMapping("/scout/tasks/{id}/answer")
    @ResponseStatus(HttpStatus.CREATED)
    public Receipt answer(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @Valid @RequestBody Reply reply) {
        lock(caller, key);
        requests.requireConsent(caller);
        String operation = "live-answer:" + id;
        var replay = requests.replay(caller, operation, key, reply, Receipt.class);
        if (replay != null) return replay;
        boolean skip = reply.option().equals("skip");
        if (!skip && !reply.topic().values.containsKey(reply.option())) throw invalid("option");
        var checks = db.queryForList("""
                SELECT c.id FROM scout_tasks t JOIN live_checks c ON c.id=t.check_id
                WHERE t.id=? AND t.scout=? FOR UPDATE OF c
                """, String.class, id, caller.userId());
        if (checks.isEmpty()) throw missing();
        db.queryForList("SELECT user_id FROM scout_preferences WHERE user_id=? FOR UPDATE", caller.userId());
        Instant now = clock.instant();
        Timestamp stamp = Timestamp.from(now);
        var places = db.queryForList("SELECT c.place_id " + ACTIVE + " AND t.id=? AND c.topic=? FOR UPDATE OF t",
                String.class, caller.userId(), stamp, stamp, id, reply.topic().name());
        if (places.isEmpty()) throw ApiException.conflict("This task is no longer available.");
        db.update("""
                UPDATE scout_tasks SET opened=true, reply=?,answered_at=?,
                initials=(SELECT initials FROM scout_preferences WHERE user_id=?) WHERE id=?
                """, reply.option(), stamp, caller.userId(), id);
        int credits = skip ? 0 : db.update("""
                INSERT INTO scout_credits SELECT ?,? FROM scout_credits cr
                JOIN scout_tasks t ON cr.task_id=t.id JOIN live_checks c ON c.id=t.check_id
                WHERE t.scout=? AND cr.earned_at>? HAVING count(*)<5
                AND count(*) FILTER(WHERE c.place_id=? AND cr.earned_at>?)=0
                """, id, stamp, caller.userId(), Timestamp.from(now.minusSeconds(86400)), places.getFirst(),
                Timestamp.from(now.minusSeconds(3600)));
        var receipt = new Receipt(id, skip ? "skipped" : "accepted", credits);
        event(id, receipt.outcome());
        requests.remember(caller, operation, key, reply, receipt);
        return receipt;
    }
}
