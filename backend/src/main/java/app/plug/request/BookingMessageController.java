package app.plug.request;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.annotation.JsonCreator;
import com.fasterxml.jackson.databind.JsonNode;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.CacheControl;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

/// Confirmed-booking coordination thread (V39): active only while the request is `confirmed`
/// on an in-app portal booking; participants may continue reading after completion.
@RestController
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.provider-inbox.enabled"}, havingValue = "true")
@Transactional
public class BookingMessageController {
    private static final Set<String> KINDS = Set.of("text", "arrival_status", "address_share");
    private static final Set<String> ARRIVAL_STATES = Set.of("on_my_way", "arrived");

    private final RequestService requests;
    private final JdbcTemplate jdbc;
    private final RequestClock clock;

    public BookingMessageController(RequestService requests, JdbcTemplate jdbc, RequestClock clock) {
        this.requests = requests;
        this.jdbc = jdbc;
        this.clock = clock;
    }

    /// Spring MVC logs a decoded body through toString at DEBUG level; message content must never reach logs.
    static final class RedactedBody {
        final JsonNode json;

        @JsonCreator(mode = JsonCreator.Mode.DELEGATING)
        RedactedBody(JsonNode json) {
            this.json = json;
        }

        @Override
        public String toString() {
            return "BookingMessageCreate[redacted]";
        }
    }

    record MessageInput(String kind, String body) {
        @Override
        public String toString() {
            return "MessageInput[redacted]";
        }
    }

    record Message(String messageId, String senderRole, String kind, String body, Instant createdAt) {
        @Override
        public String toString() {
            return "Message[redacted]";
        }
    }

    record MessageList(List<Message> messages) {
        @Override
        public String toString() {
            return "MessageList[redacted]";
        }
    }

    @GetMapping("/v1/requests/{id}/messages")
    public ResponseEntity<MessageList> list(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id) {
        requests.requireCaller(caller);
        requests.limit(requests.limiter, "messages:" + caller.userId(), 60);
        requests.lockAccount(caller);
        var booking = findBooking(caller, id);
        String status = (String) booking.get("status");
        if (!"confirmed".equals(status) && !"completed".equals(status) || (Boolean) booking.get("blocked")) {
            throw ApiException.notFound("Booking messages unavailable.");
        }
        List<Message> messages = jdbc.query("""
                SELECT id, sender_role, kind, body, created_at FROM (
                    SELECT id, sender_role, kind, body, created_at FROM booking_messages
                    WHERE request_id=? ORDER BY created_at DESC, id DESC LIMIT 100) newest
                ORDER BY created_at, id
                """, (rs, rowNum) -> new Message(
                rs.getString("id"),
                rs.getString("sender_role"),
                rs.getString("kind"),
                rs.getString("body"),
                rs.getTimestamp("created_at").toInstant()), id);
        return ResponseEntity.ok().cacheControl(CacheControl.noStore()).body(new MessageList(messages));
    }

    @PostMapping("/v1/requests/{id}/messages")
    public ResponseEntity<Message> send(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(value = "Idempotency-Key", required = false) String key,
            @RequestBody(required = false) RedactedBody payload) {
        requests.requireCaller(caller);
        requests.limit(requests.limiter, "messages:" + caller.userId(), 30);
        requests.lockAccount(caller);
        requests.requireConsent(caller);
        IdempotencyKey.require(key, "A retry key is required.");
        MessageInput input = validateInput(payload == null ? null : payload.json);
        Message replay = requests.replay(caller, "msg:" + id, key, input, Message.class);
        if (replay != null) {
            return ResponseEntity.status(201).body(replay);
        }
        var booking = findBooking(caller, id);
        // updateBlock locks both accounts first, so a block cannot land between this read and the insert.
        if (!"confirmed".equals(booking.get("status")) || (Boolean) booking.get("blocked") || (Boolean) booking.get("closed")) {
            throw requests.stateConflict("request_id", "messages_closed",
                    "Messages are available only while a booking is confirmed.");
        }
        // Read after the request lock, which deletion takes first: nobody can write to an account that has gone.
        if (!jdbc.queryForList("""
                SELECT 1 FROM requests r JOIN request_reservations v ON v.request_id=r.id AND v.status='confirmed'
                JOIN users u ON u.id IN (r.user_id,v.provider_id) WHERE r.id=? AND u.status='deleted'
                """, id).isEmpty()) {
            throw requests.stateConflict("request_id", "messages_closed", "You can't message a deleted account.");
        }
        boolean customer = caller.userId().equals(booking.get("user_id"));
        String messageId = "msg_" + UUID.randomUUID();
        String senderRole = customer ? "customer" : "provider";
        Instant now = clock.clock().instant();
        jdbc.update("""
                INSERT INTO booking_messages(id, request_id, sender_id, sender_role, kind, body, created_at)
                VALUES(?,?,?,?,?,?,?)
                """, messageId, id, caller.userId(), senderRole, input.kind(), input.body(), Timestamp.from(now));
        Message message = new Message(messageId, senderRole, input.kind(), input.body(), now);
        requests.remember(caller, "msg:" + id, key, input, message);
        return ResponseEntity.status(201).body(message);
    }

    private Map<String, Object> findBooking(PlugPrincipal caller, String id) {
        var rows = jdbc.queryForList("""
                SELECT r.user_id, r.status, EXISTS(SELECT 1 FROM live_blocks b
                    WHERE (b.blocker=r.user_id AND b.blocked=v.provider_id)
                       OR (b.blocker=v.provider_id AND b.blocked=r.user_id)) AS blocked,
                    """ + RequestService.NOT_VERIFIED + """
                     AS closed
                FROM requests r
                JOIN request_reservations v ON v.request_id=r.id
                JOIN request_offers o ON o.id=v.offer_id
                WHERE r.id=? AND v.status='confirmed' AND o.source='portal'
                  AND (r.user_id=? OR v.provider_id=?)
                FOR SHARE OF r
                """, Timestamp.from(clock.clock().instant()), id, caller.userId(), caller.userId());
        if (rows.isEmpty()) {
            throw ApiException.notFound("Booking messages unavailable.");
        }
        return rows.getFirst();
    }

    private static MessageInput validateInput(JsonNode body) {
        if (body == null || !body.isObject()) {
            throw ApiException.validation("body", "invalid", "Enter a message between 1 and 500 characters.");
        }
        body.fieldNames().forEachRemaining(field -> {
            if (!"kind".equals(field) && !"body".equals(field)) {
                throw ApiException.validation(field, "invalid", "That field is not part of a booking message.");
            }
        });
        JsonNode kindNode = body.get("kind");
        if (kindNode == null || !kindNode.isTextual() || !KINDS.contains(kindNode.asText())) {
            throw ApiException.validation("kind", "invalid", "Choose a valid message kind.");
        }
        String kind = kindNode.asText();
        JsonNode textNode = body.get("body");
        if (textNode == null || !textNode.isTextual()) {
            throw ApiException.validation("body", "invalid", "Enter a message between 1 and 500 characters.");
        }
        String text = textNode.asText();
        if (text.isBlank() || text.codePointCount(0, text.length()) > 500 || hasInvalidControlChar(text)) {
            throw ApiException.validation("body", "invalid", "Enter a message between 1 and 500 characters.");
        }
        if ("arrival_status".equals(kind) && !ARRIVAL_STATES.contains(text)) {
            throw ApiException.validation("body", "invalid", "Enter a message between 1 and 500 characters.");
        }
        return new MessageInput(kind, text);
    }

    private static boolean hasInvalidControlChar(String text) {
        return text.codePoints().anyMatch(cp -> cp == '\u0000' || (cp != '\n' && Character.isISOControl(cp)));
    }
}
