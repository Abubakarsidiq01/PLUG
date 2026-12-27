package app.plug.admin;

import app.plug.reputation.ReputationLedger;
import app.plug.request.IdempotencyKey;
import app.plug.request.RequestClock;
import app.plug.request.RequestService;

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
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.ratings.enabled"}, havingValue = "true")
@Transactional
public class RatingModerationController {
    private final RequestService requests;
    private final RatingApproval approval;
    private final JdbcTemplate jdbc;
    private final RequestClock clock;
    private final ReputationLedger ledger;

    RatingModerationController(RequestService requests, RatingApproval approval, JdbcTemplate jdbc, RequestClock clock,
                               ReputationLedger ledger) {
        this.ledger = ledger;
        this.requests = requests;
        this.approval = approval;
        this.jdbc = jdbc;
        this.clock = clock;
    }

    record Review(String ratingId, int score, String review, String status, boolean canDispute, Instant submittedAt) {}
    record Case(String caseId, int revision, String status, int score, String review, String disputeReason, String riskSignal) {}
    record Reason(String reason) {}
    record Dispute(String ratingId, String reason) {}
    record Receipt(String caseId, String status) {}
    record Decision(String outcome, String reason, int revision) {}
    record Action(String caseId, Decision decision) {}
    record Challenge(Instant expiresAt) {}
    record Event(String eventId, String actorId, String role, String action, String resourceId, String requestId,
                 String reason, String before, String after, Instant recordedAt) {}

    private void validate(String reason, String key) {
        IdempotencyKey.require(key, "Supply a retry key.");
        if (reason == null || reason.isBlank() || reason.indexOf(0) >= 0 || reason.codePointCount(0, reason.length()) > 500)
            throw ApiException.validation("reason", "invalid", "Give a reason in up to 500 characters.");
    }

    private void audit(PlugPrincipal actor, String action, String resource, String change) {
        jdbc.update("""
                INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,reason,request_id)
                VALUES(?,?,?,'rating_case',?,?,?)
                """, actor.userId(), actor.hasScope("admin") ? "owner" : "provider", action, resource, change, MDC.get("request_id"));
    }

    private static final String VISIBLE_REVIEWS = """
            FROM job_ratings j JOIN request_reservations v USING(request_id)
            WHERE v.status='confirmed' AND v.provider_id=? AND j.status <> 'submitted'
              AND (j.status <> 'overturned' OR j.disputed_at IS NOT NULL)
            """;

    @GetMapping("/v1/providers/me/ratings")
    public List<Review> reviews(@AuthenticationPrincipal PlugPrincipal caller,
            @RequestParam(required = false) String cursor, @RequestParam(name = "limit", required = false) String size) {
        requests.requireCaller(caller);
        requests.requireConsent(caller);
        if (size != null && !size.matches("[1-9]|[1-4][0-9]|50")) {
            throw ApiException.validation("limit", "out_of_range", "Choose 1 to 50 reviews.");
        }
        int limit = size == null ? 50 : Integer.parseInt(size);
        var args = new java.util.ArrayList<Object>();
        args.add(caller.userId());
        String boundary = "";
        if (cursor != null) {
            if (!cursor.matches("rat_[A-Za-z0-9-]{1,60}")) throw invalidCursor();
            // Resolve the timestamp on the server to retain full precision and scope the cursor to its owner.
            var at = jdbc.queryForList("SELECT j.submitted_at " + VISIBLE_REVIEWS + " AND j.id=?",
                    Timestamp.class, caller.userId(), cursor).stream().findFirst().orElseThrow(this::invalidCursor);
            boundary = " AND (j.submitted_at<? OR (j.submitted_at=? AND j.id>?))";
            args.add(at);
            args.add(at);
            args.add(cursor);
        }
        args.add(limit);
        return jdbc.query("""
                SELECT j.id,j.score,j.status,j.disputed_at,j.submitted_at,
                       CASE WHEN j.status='published' THEN j.review END AS review
                """ + VISIBLE_REVIEWS + boundary + " ORDER BY j.submitted_at DESC,j.id LIMIT ?", (rs, n) -> {
            boolean published = "published".equals(rs.getString("status"));
            return new Review(rs.getString("id"), rs.getInt("score"), rs.getString("review"),
                    rs.getString("status"), published && rs.getTimestamp("disputed_at") == null,
                    rs.getTimestamp("submitted_at").toInstant());
        }, args.toArray());
    }

    private ApiException invalidCursor() {
        return ApiException.validation("cursor", "invalid", "Refresh your reviews to start again.");
    }

    @PostMapping("/v1/ratings/{id}/disputes")
    public Receipt dispute(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @RequestBody Reason reason) {
        validate(reason.reason(), key);
        requests.lockAccount(caller);
        requests.requireConsent(caller);
        var input = new Dispute(id, reason.reason());
        var prior = requests.replay(caller, "rating_dispute", key, input, Receipt.class);
        if (prior != null) return prior;
        var cases = jdbc.queryForList("""
                SELECT j.case_id FROM job_ratings j JOIN request_reservations v USING(request_id)
                WHERE j.id=? AND v.provider_id=? AND v.status='confirmed' AND j.status<>'submitted' FOR UPDATE OF j
                """, String.class, id, caller.userId());
        if (cases.isEmpty()) throw ApiException.notFound("Rating not found.");
        if (jdbc.update("""
                UPDATE job_ratings SET status='held',dispute_reason=?,disputed_at=?,revision=revision+1
                WHERE id=? AND status='published' AND disputed_at IS NULL
                """, input.reason(), Timestamp.from(clock.clock().instant()), id) != 1)
            throw ApiException.conflict("This rating cannot be disputed again.");
        var result = new Receipt(cases.getFirst(), "received");
        ledger.refreshCase(result.caseId(), "rating_disputed");
        audit(caller, "rating.disputed", result.caseId(), "published:held");
        requests.remember(caller, "rating_dispute", key, input, result);
        return result;
    }

    @GetMapping("/v1/admin/ratings")
    public List<Case> queue(@AuthenticationPrincipal PlugPrincipal owner) {
        approval.owner(owner);
        audit(owner, "rating.queue_read", "queue", null);
        return jdbc.query("""
                SELECT case_id,revision,status,score,review,dispute_reason,risk_signal
                FROM job_ratings WHERE status IN ('submitted','held') ORDER BY submitted_at,id LIMIT 50
                """, (rs, n) -> new Case(rs.getString("case_id"), rs.getInt("revision"), rs.getString("status"),
                rs.getInt("score"), rs.getString("review"), rs.getString("dispute_reason"), rs.getString("risk_signal")));
    }

    private String check(String caseId, Decision decision) {
        var rows = jdbc.queryForList("SELECT status,revision FROM job_ratings WHERE case_id=? FOR UPDATE", caseId);
        if (rows.isEmpty()) throw ApiException.notFound("Case not found.");
        var row = rows.getFirst();
        String status = (String) row.get("status");
        if (!row.get("revision").equals(decision.revision()) || !List.of("submitted", "held").contains(status))
            throw ApiException.conflict("Refresh this case before deciding.");
        if (!"uphold".equals(decision.outcome()) && !"overturn".equals(decision.outcome()))
            throw ApiException.validation("outcome", "invalid", "Uphold or overturn the rating.");
        return status;
    }

    @PostMapping("/v1/admin/cases/{id}/challenge")
    public Challenge challenge(@AuthenticationPrincipal PlugPrincipal owner, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @RequestBody Decision decision) {
        approval.owner(owner);
        validate(decision.reason(), key);
        var action = new Action(id, decision);
        var prior = requests.replay(owner, "rating_challenge:" + owner.sessionId(), key, action, Challenge.class);
        if (prior != null) return prior;
        check(id, decision);
        Instant now = clock.clock().instant();
        approval.issue(owner, action.toString(), decision.outcome() + " rating for " + id, now);
        audit(owner, "rating.challenge", id, decision.outcome());
        var result = new Challenge(now.plusSeconds(300));
        requests.remember(owner, "rating_challenge:" + owner.sessionId(), key, action, result);
        return result;
    }

    @PostMapping("/v1/admin/cases/{id}/decision")
    public Event decide(@AuthenticationPrincipal PlugPrincipal owner, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key,
            @RequestHeader(name = "X-Rating-Approval", required = false) String proof, @RequestBody Decision decision) {
        approval.owner(owner);
        validate(decision.reason(), key);
        var action = new Action(id, decision);
        var prior = requests.replay(owner, "rating_decision", key, action, Event.class);
        if (prior != null) return prior;
        String before = check(id, decision);
        Instant now = clock.clock().instant();
        approval.consume(owner, action.toString(), proof, now);
        String after = "uphold".equals(decision.outcome()) ? "published" : "overturned";
        var event = new Event("evt_" + UUID.randomUUID(), owner.userId(), "owner", "case_decision", id,
                MDC.get("request_id"), decision.reason(), before, after, now);
        jdbc.update("UPDATE job_ratings SET status=?,revision=revision+1 WHERE case_id=?", after, id);
        jdbc.update("INSERT INTO rating_decisions VALUES(?,?,?,?,?,?,?,?)", event.eventId(), id, decision.revision(),
                owner.userId(), decision.reason(), before, after, Timestamp.from(now));
        ledger.refreshCase(id, "rating_" + after);
        audit(owner, "rating.decision", id, before + ":" + after);
        requests.remember(owner, "rating_decision", key, action, event);
        return event;
    }
}
