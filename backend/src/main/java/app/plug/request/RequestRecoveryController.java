package app.plug.request;

import app.plug.foundation.ApiException;
import app.plug.identity.RatingApproval;
import app.plug.security.PlugPrincipal;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import org.slf4j.MDC;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

@RestController
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.request-recovery.enabled"}, havingValue = "true")
@Transactional
public class RequestRecoveryController {
    private final RequestService requests;
    private final RatingApproval approval;
    private final JdbcTemplate db;
    private final RequestClock time;

    RequestRecoveryController(RequestService requests, RatingApproval approval, JdbcTemplate db, RequestClock time) {
        this.requests = requests;
        this.approval = approval;
        this.db = db;
        this.time = time;
    }

    record Stalled(String requestId, String status, int revision, Instant updatedAt, Instant retryBefore) {}
    record Decision(String action, String reason, int revision) {}
    record Action(String requestId, Decision decision) {
        String binding() {
            return "retry_routing:" + requestId + ":" + decision.revision() + ":" + decision.reason();
        }
    }
    record Challenge(Instant expiresAt) {}
    record Event(String eventId, String actorId, String role, String action, String resourceId, String requestId,
                 String reason, String before, String after, Instant recordedAt) {}

    private static final String ELIGIBLE = """
            r.status='submitted' AND r.updated_at<=? AND r.created_at>? AND r.expires_at>?
            AND EXISTS (SELECT 1 FROM users u WHERE u.id=r.user_id AND u.status='active')
            AND NOT EXISTS (SELECT 1 FROM request_matches m WHERE m.request_id=r.id)
            AND NOT EXISTS (SELECT 1 FROM request_seed_work w WHERE w.request_id=r.id)
            """;

    private Object[] window(Instant now) {
        return new Object[] { Timestamp.from(now.minusSeconds(30)), Timestamp.from(now.minus(MatchService.FANOUT_STOP)),
                Timestamp.from(now) };
    }

    @GetMapping("/v1/admin/recovery")
    public List<Stalled> queue(@AuthenticationPrincipal PlugPrincipal owner) {
        approval.owner(owner);
        audit(owner, "recovery.queue_read", "queue");
        return db.query("SELECT id,status,revision,updated_at,created_at,expires_at FROM requests r WHERE "
                + ELIGIBLE + " ORDER BY updated_at,id LIMIT 50", (rs, n) -> {
            Instant deadline = rs.getTimestamp("created_at").toInstant().plus(MatchService.FANOUT_STOP);
            Instant expires = rs.getTimestamp("expires_at").toInstant();
            return new Stalled(rs.getString("id"), rs.getString("status"), rs.getInt("revision"),
                    rs.getTimestamp("updated_at").toInstant(), deadline.isBefore(expires) ? deadline : expires);
        }, window(time.clock().instant()));
    }

    private void audit(PlugPrincipal owner, String operation, String id) {
        db.update("""
                INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,request_id)
                VALUES(?,'owner',?,'request',?,?)
                """, owner.userId(), operation, id, MDC.get("request_id"));
    }

    private Action validate(PlugPrincipal owner, String id, String key, Decision decision) {
        approval.owner(owner);
        if (!id.matches("req_[A-Za-z0-9-]{1,60}")) throw ApiException.notFound("Request not found.");
        if (key == null || !key.matches("[A-Za-z0-9_-]{16,128}"))
            throw ApiException.validation("Idempotency-Key", "invalid", "Supply a retry key.");
        if (!"retry_routing".equals(decision.action()))
            throw ApiException.validation("action", "invalid", "Only a routing retry is supported.");
        if (decision.revision() < 1)
            throw ApiException.validation("revision", "invalid", "Supply the request revision.");
        String reason = decision.reason();
        if (reason == null || reason.isBlank() || reason.indexOf(0) >= 0 || reason.codePointCount(0, reason.length()) > 500)
            throw ApiException.validation("reason", "invalid", "Give a reason in up to 500 characters.");
        return new Action(id, decision);
    }

    private Instant lockPending(Action action) {
        var revisions = db.queryForList("SELECT revision FROM requests WHERE id=? FOR UPDATE", Integer.class, action.requestId());
        if (revisions.isEmpty()) throw ApiException.notFound("Request not found.");
        // A worker or cancellation may have committed while this transaction waited.
        Instant now = time.clock().instant();
        Object[] bounds = window(now);
        if (revisions.getFirst() != action.decision().revision() ||
                !Boolean.TRUE.equals(db.queryForObject("SELECT EXISTS (SELECT 1 FROM requests r WHERE id=? AND "
                        + ELIGIBLE + ")", Boolean.class, action.requestId(), bounds[0], bounds[1], bounds[2])))
            throw ApiException.conflict("Refresh the stalled request before retrying.");
        return now;
    }

    @PostMapping("/v1/admin/requests/{id}/recovery/challenge")
    public Challenge challenge(@AuthenticationPrincipal PlugPrincipal owner, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @RequestBody Decision decision) {
        var action = validate(owner, id, key, decision);
        String operation = "recovery_challenge:" + owner.sessionId();
        var prior = requests.replay(owner, operation, key, action, Challenge.class);
        if (prior != null) return prior;
        Instant now = lockPending(action);
        approval.issueRecovery(owner, action.binding(), id, now);
        audit(owner, "recovery.challenge", id);
        var result = new Challenge(now.plusSeconds(300));
        requests.remember(owner, operation, key, action, result);
        return result;
    }

    @PostMapping("/v1/admin/requests/{id}/recovery")
    public Event decide(@AuthenticationPrincipal PlugPrincipal owner, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key,
            @RequestHeader(name = "X-Recovery-Approval", required = false) String proof, @RequestBody Decision decision) {
        var action = validate(owner, id, key, decision);
        if (proof == null || !proof.matches("recovery_[A-Za-z0-9_-]{43,120}"))
            throw ApiException.forbidden("A recovery approval is required.");
        String operation = "recovery_decision:" + owner.sessionId();
        var prior = requests.replay(owner, operation, key, action, Event.class);
        if (prior != null) return prior;
        Instant now = lockPending(action);
        approval.consume(owner, action.binding(), proof, now);
        String after = requests.retryRouting(id);
        var event = new Event("evt_" + UUID.randomUUID(), owner.userId(), "owner", "recovery", id,
                MDC.get("request_id"), decision.reason(), "submitted", after, now);
        db.update("""
                INSERT INTO audit_events(event_id,actor_id,actor_role,action,resource,resource_id,request_id,
                                         reason,previous_state,resulting_state,occurred_at)
                VALUES(?,?,'owner',?,'request',?,?,?,jsonb_build_object('status',?::text),
                       jsonb_build_object('status',?::text),?)
                """, event.eventId(), owner.userId(), event.action(), id, event.requestId(), event.reason(),
                event.before(), event.after(), Timestamp.from(now));
        requests.remember(owner, operation, key, action, event);
        return event;
    }
}
