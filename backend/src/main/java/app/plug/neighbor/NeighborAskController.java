package app.plug.neighbor;

import app.plug.foundation.ApiException;
import app.plug.request.IdempotencyKey;
import app.plug.request.RequestService;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.annotation.JsonCreator;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.text.Normalizer;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.regex.Pattern;
import org.slf4j.MDC;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

/// Neighbor help steps 3-4 (contract 0.14.0): helper inbox and reply, asker list and accept.
/// A reply is not an Offer: never ranked or booked, and accepting never changes the request.
/// The note is untrusted text: never logged, never audited, never sent to the model.
@RestController
@Transactional
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.neighbors.enabled"}, havingValue = "true")
public class NeighborAskController {
    private static final Pattern ASK_ID = Pattern.compile("nbr_[A-Za-z0-9-]{1,60}");
    private static final Pattern REPLY_ID = Pattern.compile("nrp_[A-Za-z0-9-]{1,60}");
    private static final Pattern REQUEST_ID = Pattern.compile("req_[A-Za-z0-9-]{1,60}");
    private static final Pattern HIDDEN = Pattern.compile("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]");
    private static final Pattern EMOJI_JOIN = Pattern.compile("\\p{IsExtended_Pictographic}[\\x{1F3FB}-\\x{1F3FF}\\x{FE0F}]?\\x{200D}(?=\\p{IsExtended_Pictographic})");
    /// A neighbor ask is open while its request is live and unexpired.
    private static final String OPEN = "r.status IN ('routed','awaiting_responses','ranked','user_selected') AND r.expires_at>?";
    private static final Duration KEEP = Duration.ofDays(30);

    private final JdbcTemplate db;
    private final Clock clock;
    private final RequestService requests;
    private final ObjectMapper mapper;

    NeighborAskController(JdbcTemplate db, Clock clock, RequestService requests, ObjectMapper mapper) {
        this.db = db;
        this.clock = clock;
        this.requests = requests;
        this.mapper = mapper;
    }

    /// Spring MVC logs a decoded body through toString at DEBUG level; the note must not reach the log.
    static final class RedactedBody {
        final JsonNode json;
        @JsonCreator(mode = JsonCreator.Mode.DELEGATING) RedactedBody(JsonNode json) { this.json = json; }
        @Override public String toString() { return "RequestBody[redacted]"; }
    }

    private void authorize(PlugPrincipal caller) {
        requests.limitCaller(caller, "neighbor:" + caller.userId(), 60, 60);
        requests.lockAccount(caller);
        requests.requireConsent(caller);
    }

    /// Joiners are allowed only between emoji, where they draw one picture; anywhere else they hide text.
    static boolean hidden(String text) { return HIDDEN.matcher(EMOJI_JOIN.matcher(text).replaceAll("")).find(); }

    private static ApiException missing() { return ApiException.notFound("Not found."); }

    private Timestamp now() { return Timestamp.from(clock.instant()); }

    static final String BLOCKED = """
            EXISTS (SELECT 1 FROM live_blocks b WHERE (b.blocker=a.asker_id AND b.blocked=a.helper_id)
                    OR (b.blocker=a.helper_id AND b.blocked=a.asker_id))
            """;

    /// The helper is still opted in, active and not a suspended provider; otherwise their asks and
    /// replies vanish (list) or are the uniform 404 (reply, accept).
    private static final String OPTED_IN = """
             AND EXISTS (SELECT 1 FROM neighbor_preferences p JOIN users hu ON hu.id=p.user_id
                         WHERE p.user_id=a.helper_id AND p.adult_confirmed_at IS NOT NULL AND hu.status='active')
             AND NOT EXISTS (SELECT 1 FROM suspended_people s WHERE s.user_id=a.helper_id)
            """;

    private ObjectNode reply(ResultSet rs, boolean initials) throws SQLException {
        var out = mapper.createObjectNode();
        out.put("reply_id", rs.getString("id"));
        if (initials && rs.getString("initials") != null) out.put("initials", rs.getString("initials"));
        out.put("distance_m", rs.getInt("distance_m"));
        if (rs.getObject("price_cents") == null) out.putNull("price_cents");
        else out.put("price_cents", rs.getInt("price_cents"));
        out.put("currency", "USD");
        if (rs.getString("note") != null) out.put("note", rs.getString("note"));
        out.put("replied_at", rs.getTimestamp("replied_at").toInstant().toString());
        out.put("accepted", rs.getTimestamp("accepted_at") != null);
        return out;
    }

    private static final String REPLY_FIELDS = """
            SELECT n.id, n.price_cents, n.note, n.replied_at, n.accepted_at, a.distance_m,
                   (SELECT s.initials FROM scout_preferences s WHERE s.user_id=a.helper_id) AS initials
            FROM neighbor_replies n JOIN neighbor_asks a ON a.id=n.ask_id
            """;

    private ObjectNode readReply(String replyId, boolean helperView) {
        return db.query(REPLY_FIELDS + " WHERE n.id=?", (rs, i) -> reply(rs, helperView || rs.getTimestamp("accepted_at") != null), replyId)
                .getFirst();
    }

    private void audit(PlugPrincipal caller, String action, String replyId) {
        db.update("INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,request_id) VALUES(?,?,?,?,?,?)",
                caller.userId(), "member", action, "neighbor_replies", replyId, MDC.get("request_id"));
    }

    @GetMapping("/v1/neighbors/me/asks")
    public ResponseEntity<ObjectNode> asks(@AuthenticationPrincipal PlugPrincipal caller) {
        authorize(caller);
        // 0.15.0: open asks nearest first, then the caller's accepted asks while the thread is readable (until the purge).
        var items = db.query("""
                SELECT a.id, c.service_name, c.category, a.distance_m, r.expires_at, n.id AS reply_id,
                       n.accepted_at IS NOT NULL AS accepted, (""" + OPEN + """
                ) AS open
                FROM neighbor_asks a JOIN requests r ON r.id=a.request_id JOIN request_constraints c ON c.request_id=a.request_id
                LEFT JOIN neighbor_replies n ON n.ask_id=a.id
                WHERE a.helper_id=? AND (n.accepted_at IS NOT NULL OR\s""" + OPEN + ")" + OPTED_IN + " AND NOT " + BLOCKED + """
                ORDER BY open DESC, a.distance_m, r.expires_at, a.id LIMIT 20
                """, (rs, i) -> {
                    var item = mapper.createObjectNode();
                    item.put("ask_id", rs.getString("id"));
                    item.put("service_name", rs.getString("service_name"));
                    item.put("category", rs.getString("category"));
                    item.put("distance_m", rs.getInt("distance_m"));
                    item.put("expires_at", rs.getTimestamp("expires_at").toInstant().toString());
                    item.put("replied", rs.getString("reply_id") != null);
                    if (rs.getString("reply_id") != null) item.put("reply_id", rs.getString("reply_id"));
                    if (rs.getBoolean("accepted")) item.put("accepted", true);
                    return item;
                }, now(), caller.userId(), now());
        var out = mapper.createObjectNode();
        out.putArray("items").addAll(items);
        return ResponseEntity.ok().header("Cache-Control", "no-store").body(out);
    }

    @PostMapping("/v1/neighbors/me/asks/{askId}/reply")
    public ResponseEntity<ObjectNode> answer(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String askId,
            @RequestHeader(value = "Idempotency-Key", required = false) String key,
            @RequestBody(required = false) RedactedBody redacted) {
        authorize(caller);
        // Ownership first, in SQL: not this caller's and malformed are the same 404.
        if (!ASK_ID.matcher(askId).matches()) throw missing();
        var ask = db.queryForList("SELECT a.id, a.request_id, " + BLOCKED + " AS blocked FROM neighbor_asks a"
                + " WHERE a.id=? AND a.helper_id=?" + OPTED_IN + " FOR UPDATE OF a", askId, caller.userId());
        if (ask.isEmpty() || (Boolean) ask.getFirst().get("blocked")) throw missing();
        IdempotencyKey.require(key);
        JsonNode body = redacted == null ? null : redacted.json;
        if (body == null || !body.isObject()) throw ApiException.validation("price_cents", "required", "Send price_cents, or null for free.");
        body.fieldNames().forEachRemaining(field -> {
            if (!List.of("price_cents", "note").contains(field))
                throw ApiException.validation(field, "unknown_field", "That field is not part of a reply.");
        });
        JsonNode price = body.get("price_cents");
        if (price == null) throw ApiException.validation("price_cents", "required", "Send price_cents, or null for free.");
        if (!price.isNull() && (!price.isIntegralNumber() || price.longValue() < 1))
            throw ApiException.validation("price_cents", "invalid", "Enter a whole number of cents, or nothing for free.");
        if (!price.isNull() && price.longValue() > 500_000)
            throw ApiException.validation("price_cents", "too_large", "Keep the price at USD 5,000 or less.");
        JsonNode note = body.get("note");
        String text = note == null || !note.isTextual() ? null : Normalizer.normalize(note.asText(), Normalizer.Form.NFKC);
        if (note != null && (text == null || text.isBlank() || text.codePointCount(0, text.length()) > 200 || hidden(text)))
            throw ApiException.validation("note", "invalid", "Keep the note to 200 characters of plain text.");
        if (text != null && ContactFilter.hasContactDetails(text))
            throw ApiException.validation("note", "contact_details", "Leave out phone numbers, links and handles.");
        Map<String, Object> input = new java.util.TreeMap<>(Map.of("ask_id", askId, "price_cents", price.isNull() ? "free" : price.longValue()));
        if (text != null) input.put("note", text);
        var prior = requests.replay(caller, "neighbor-reply", key, input, ObjectNode.class);
        if (prior != null) return ResponseEntity.status(201).header("Cache-Control", "no-store").body(prior);
        String requestId = (String) ask.getFirst().get("request_id");
        if (db.queryForObject("SELECT count(*) FROM requests r WHERE r.id=? AND " + OPEN, Integer.class, requestId, now()) == 0)
            throw ApiException.requestError(409, "conflict", "ask_id", "request_closed", "This ask is closed.");
        if (db.queryForObject("SELECT count(*) FROM neighbor_replies WHERE ask_id=?", Integer.class, askId) > 0)
            throw ApiException.requestError(409, "conflict", "ask_id", "already_replied", "You already replied to this ask.");
        String replyId = "nrp_" + UUID.randomUUID();
        db.update("INSERT INTO neighbor_replies(id,ask_id,request_id,price_cents,note,replied_at) VALUES(?,?,?,?,?,?)",
                replyId, askId, requestId, price.isNull() ? null : price.intValue(), text, now());
        audit(caller, "neighbor.replied", replyId);
        var out = readReply(replyId, true);
        requests.remember(caller, "neighbor-reply", key, input, out);
        return ResponseEntity.status(201).header("Cache-Control", "no-store").body(out);
    }

    /// The caller's request, locked, with at least one neighbor fan-out; anything else is 404.
    private void ownRequest(PlugPrincipal caller, String requestId) {
        if (!REQUEST_ID.matcher(requestId).matches() || db.queryForList("""
                SELECT r.id FROM requests r WHERE r.id=? AND r.user_id=?
                AND EXISTS (SELECT 1 FROM neighbor_asks a WHERE a.request_id=r.id) FOR UPDATE OF r
                """, requestId, caller.userId()).isEmpty()) throw missing();
    }

    @GetMapping("/v1/requests/{requestId}/neighbor-replies")
    public ResponseEntity<ObjectNode> replies(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String requestId) {
        authorize(caller);
        ownRequest(caller, requestId);
        var items = db.query(REPLY_FIELDS + " WHERE n.request_id=?" + OPTED_IN + " AND NOT " + BLOCKED + " ORDER BY n.replied_at, n.id LIMIT 5",
                (rs, i) -> reply(rs, rs.getTimestamp("accepted_at") != null), requestId);
        var out = mapper.createObjectNode();
        out.putArray("items").addAll(items);
        return ResponseEntity.ok().header("Cache-Control", "no-store").body(out);
    }

    @PostMapping("/v1/requests/{requestId}/neighbor-replies/{replyId}/accept")
    public ResponseEntity<ObjectNode> accept(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String requestId,
            @PathVariable String replyId, @RequestHeader(value = "Idempotency-Key", required = false) String key) {
        authorize(caller);
        // The request row lock serializes accepts; the partial unique index is the backstop.
        ownRequest(caller, requestId);
        if (!REPLY_ID.matcher(replyId).matches()) throw missing();
        var found = db.queryForList("SELECT n.accepted_at IS NOT NULL AS accepted, " + BLOCKED + " AS blocked"
                + " FROM neighbor_replies n JOIN neighbor_asks a ON a.id=n.ask_id WHERE n.id=? AND n.request_id=?" + OPTED_IN + " FOR UPDATE OF n",
                replyId, requestId);
        if (found.isEmpty() || (Boolean) found.getFirst().get("blocked")) throw missing();
        IdempotencyKey.require(key);
        var ok = ResponseEntity.ok().header("Cache-Control", "no-store");
        if ((Boolean) found.getFirst().get("accepted")) return ok.body(readReply(replyId, false));
        var prior = requests.replay(caller, "neighbor-accept", key, Map.of("reply_id", replyId), ObjectNode.class);
        if (prior != null) return ok.body(prior);
        if (db.queryForObject("SELECT count(*) FROM requests r WHERE r.id=? AND " + OPEN, Integer.class, requestId, now()) == 0)
            throw ApiException.requestError(409, "conflict", "request_id", "request_closed", "This request is closed.");
        if (db.queryForObject("SELECT count(*) FROM neighbor_replies WHERE request_id=? AND accepted_at IS NOT NULL", Integer.class, requestId) > 0)
            throw ApiException.requestError(409, "conflict", "reply_id", "already_accepted", "You already accepted a neighbor reply.");
        db.update("UPDATE neighbor_replies SET accepted_at=? WHERE id=?", now(), replyId);
        audit(caller, "neighbor.accepted", replyId);
        var out = readReply(replyId, false);
        requests.remember(caller, "neighbor-accept", key, Map.of("reply_id", replyId), out);
        return ok.body(out);
    }

    /// Neighbor rows are kept 30 days; replies (and their notes) go with their ask. A held account's rows
    /// stay, and a deleted account's rows wait for its own erasure.
    @Scheduled(fixedDelay = 3_600_000)
    public void purgeOld() {
        db.update("""
                DELETE FROM neighbor_asks a WHERE a.created_at<? AND NOT EXISTS (SELECT 1 FROM users u
                    WHERE u.id IN (a.asker_id,a.helper_id) AND (u.id IN (SELECT user_id FROM held_accounts)
                        OR (u.status='deleted' AND u.erased_at IS NULL)))
                """, Timestamp.from(clock.instant().minus(KEEP)));
    }
}
