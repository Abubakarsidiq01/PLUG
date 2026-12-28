package app.plug.neighbor;

import app.plug.foundation.ApiException;
import app.plug.request.IdempotencyKey;
import app.plug.request.RequestService;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.annotation.JsonValue;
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
import java.time.temporal.ChronoUnit;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.regex.Pattern;
import org.slf4j.MDC;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/// Neighbor help step 5 (contract 0.15.0): messages between the asker and the helper of an
/// accepted reply. Bodies are untrusted: never logged, never audited, never sent to the model.
@RestController
@Transactional
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.neighbors.enabled"}, havingValue = "true")
public class NeighborMessageController {
    private static final Pattern AFTER = Pattern.compile("nmg_[A-Za-z0-9-]{1,60}");
    private static final Pattern HIDDEN = Pattern.compile("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]");
    private static final Duration OPEN_FOR = Duration.ofDays(7);
    private static final int PER_DAY = 50;

    /// One query: id format, caller is a party, reply accepted, no block either way. Any miss is the same 404.
    /// closed: closed by a party, 7 days after accept, helper opted out, or either party suspended.
    private static final String THREAD = """
            SELECT n.id, CASE WHEN a.asker_id=? THEN 'asker' ELSE 'helper' END AS role,
                   (n.closed_at IS NOT NULL OR n.accepted_at<=?
                    OR NOT EXISTS (SELECT 1 FROM neighbor_preferences p WHERE p.user_id=a.helper_id AND p.adult_confirmed_at IS NOT NULL)
                    OR EXISTS (SELECT 1 FROM provider_profiles pp WHERE pp.user_id IN (a.asker_id, a.helper_id) AND pp.standing='suspended')
                   ) AS closed
            FROM neighbor_replies n JOIN neighbor_asks a ON a.id=n.ask_id
            WHERE ? ~ '^nrp_[A-Za-z0-9-]{1,60}$' AND n.id=? AND (a.asker_id=? OR a.helper_id=?)
              AND n.accepted_at IS NOT NULL AND NOT\s""" + NeighborAskController.BLOCKED;

    private final JdbcTemplate db;
    private final Clock clock;
    private final RequestService requests;
    private final ObjectMapper mapper;

    NeighborMessageController(JdbcTemplate db, Clock clock, RequestService requests, ObjectMapper mapper) {
        this.db = db;
        this.clock = clock;
        this.requests = requests;
        this.mapper = mapper;
    }

    record Thread(String replyId, String role, boolean closed) {}

    /// Spring MVC logs a returned body through toString at DEBUG level; message bodies must not reach the log.
    static final class Redacted {
        @JsonValue final JsonNode json;
        Redacted(JsonNode json) { this.json = json; }
        @Override public String toString() { return "NeighborMessage[redacted]"; }
    }

    private Instant now() { return clock.instant().truncatedTo(ChronoUnit.MICROS); }

    private void authorize(PlugPrincipal caller, String bucket, int perMinute) {
        requests.limitCaller(caller, bucket + caller.userId(), perMinute, perMinute);
        requests.lockAccount(caller);
        requests.requireConsent(caller);
    }

    private Thread thread(PlugPrincipal caller, String replyId, boolean lock) {
        var rows = db.query(THREAD + (lock ? " FOR UPDATE OF n" : ""),
                (rs, i) -> new Thread(rs.getString("id"), rs.getString("role"), rs.getBoolean("closed")),
                caller.userId(), Timestamp.from(now().minus(OPEN_FOR)), replyId, replyId, caller.userId(), caller.userId());
        if (rows.isEmpty()) throw ApiException.notFound("Not found.");
        return rows.getFirst();
    }

    private ObjectNode message(ResultSet rs) throws SQLException {
        var out = mapper.createObjectNode();
        out.put("message_id", rs.getString("id"));
        out.put("sender_role", rs.getString("sender_role"));
        out.put("body", rs.getString("body"));
        out.put("created_at", rs.getTimestamp("created_at").toInstant().toString());
        return out;
    }

    @GetMapping("/v1/neighbors/replies/{replyId}/messages")
    public ResponseEntity<Redacted> list(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String replyId,
            @RequestParam(value = "after", required = false) String after) {
        authorize(caller, "neighbor-message-read:", 60);
        var thread = thread(caller, replyId, false);
        String sql = "SELECT id, sender_role, body, created_at FROM neighbor_messages m WHERE m.reply_id=?";
        List<Object> args = new java.util.ArrayList<>(List.of(thread.replyId()));
        if (after != null) {
            // The cursor must be a message of this thread; paging is by its (created_at, id), never by id alone.
            var cursor = AFTER.matcher(after).matches()
                    ? db.queryForList("SELECT created_at, id FROM neighbor_messages WHERE id=? AND reply_id=?", after, thread.replyId())
                    : List.<Map<String, Object>>of();
            if (cursor.isEmpty()) throw ApiException.validation("after", "invalid", "Check the highlighted fields.");
            sql += " AND (m.created_at, m.id) > (?, ?)";
            args.add(cursor.getFirst().get("created_at"));
            args.add(cursor.getFirst().get("id"));
        }
        var items = db.query(sql + " ORDER BY m.created_at, m.id LIMIT 100", (rs, i) -> message(rs), args.toArray());
        var out = mapper.createObjectNode();
        out.putArray("items").addAll(items);
        out.put("closed", thread.closed());
        return ResponseEntity.ok().header("Cache-Control", "no-store").body(new Redacted(out));
    }

    @PostMapping("/v1/neighbors/replies/{replyId}/messages")
    public ResponseEntity<Redacted> send(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String replyId,
            @RequestHeader(value = "Idempotency-Key", required = false) String key,
            @RequestBody(required = false) NeighborAskController.RedactedBody redacted) {
        authorize(caller, "neighbor-message-send:", 10);
        // The shared check's wording is for providers; messages use the contract's own copy.
        try { requests.requireActiveStanding(caller.userId()); }
        catch (ApiException e) { throw ApiException.forbidden("This account cannot do that."); }
        // The reply row lock serializes sends in a thread, so the 24-hour count below is exact.
        var thread = thread(caller, replyId, true);
        IdempotencyKey.require(key);
        String text = body(redacted == null ? null : redacted.json);
        Map<String, Object> input = Map.of("body", text);
        String operation = "neighbor-message:" + thread.replyId();
        var prior = requests.replay(caller, operation, key, input, ObjectNode.class);
        if (prior != null) return ResponseEntity.status(201).header("Cache-Control", "no-store").body(new Redacted(prior));
        if (thread.closed())
            throw ApiException.requestError(409, "conflict", "reply_id", "messages_closed", "This chat is closed.");
        Instant now = now();
        if (db.queryForObject("SELECT count(*) FROM neighbor_messages WHERE reply_id=? AND sender_role=? AND created_at>?",
                Integer.class, thread.replyId(), thread.role(), Timestamp.from(now.minus(Duration.ofHours(24)))) >= PER_DAY)
            throw ApiException.rateLimited(3600);
        // The sender's two previous messages plus this one: stops a number split over several sends.
        var earlier = new java.util.ArrayList<>(db.queryForList("""
                SELECT body FROM neighbor_messages WHERE reply_id=? AND sender_role=? ORDER BY created_at DESC, id DESC LIMIT 2
                """, String.class, thread.replyId(), thread.role()));
        Collections.reverse(earlier);
        if (ContactFilter.hasContactDetails(earlier, text)) throw contact();
        String id = "nmg_" + UUID.randomUUID();
        db.update("INSERT INTO neighbor_messages(id,reply_id,sender_role,body,created_at) VALUES(?,?,?,?,?)",
                id, thread.replyId(), thread.role(), text, Timestamp.from(now));
        var out = mapper.createObjectNode();
        out.put("message_id", id);
        out.put("sender_role", thread.role());
        out.put("body", text);
        out.put("created_at", now.toString());
        requests.remember(caller, operation, key, input, out);
        return ResponseEntity.status(201).header("Cache-Control", "no-store").body(new Redacted(out));
    }

    @PostMapping("/v1/neighbors/replies/{replyId}/messages/close")
    public ResponseEntity<Void> close(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String replyId) {
        // Shared neighbor bucket; a suspended party may still close.
        authorize(caller, "neighbor:", 60);
        var thread = thread(caller, replyId, true);
        if (db.update("UPDATE neighbor_replies SET closed_at=? WHERE id=? AND closed_at IS NULL", Timestamp.from(now()), thread.replyId()) > 0)
            db.update("INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,request_id) VALUES(?,?,?,?,?,?)",
                    caller.userId(), "member", "neighbor.messages_closed", "neighbor_replies", thread.replyId(), MDC.get("request_id"));
        return ResponseEntity.noContent().build();
    }

    private static ApiException contact() {
        return ApiException.validation("body", "contact_details", "Phone numbers, links and handles aren’t allowed in messages.");
    }

    /// NFKC first, so fullwidth digits and letters are checked as their plain forms.
    private static String body(JsonNode json) {
        var invalid = ApiException.validation("body", "invalid", "Check the highlighted fields.");
        if (json == null || !json.isObject()) throw invalid;
        json.fieldNames().forEachRemaining(field -> {
            if (!"body".equals(field)) throw ApiException.validation(field, "unknown_field", "That field is not part of a message.");
        });
        JsonNode body = json.get("body");
        if (body == null || !body.isTextual() || body.asText().length() > 2000) throw invalid;
        String text = Normalizer.normalize(body.asText(), Normalizer.Form.NFKC);
        if (text.isBlank() || text.codePointCount(0, text.length()) > 500 || HIDDEN.matcher(text).find()) throw invalid;
        if (ContactFilter.hasContactDetails(text)) throw contact();
        return text;
    }
}
