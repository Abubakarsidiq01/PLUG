package app.plug.admin;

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
import org.springframework.web.bind.annotation.RestController;

@RestController
// Not behind plug.account-safety: booking outcomes file reports too, and an undecided report keeps both accounts forever.
@ConditionalOnProperty(name = "plug.requests-v2.enabled", havingValue = "true")
@Transactional
public class ReportModerationController {
    private final RequestService requests;
    private final RatingApproval approval;
    private final JdbcTemplate db;
    private final RequestClock time;

    ReportModerationController(RequestService requests, RatingApproval approval, JdbcTemplate db, RequestClock time) {
        this.requests = requests;
        this.approval = approval;
        this.db = db;
        this.time = time;
    }

    record Report(String caseId, String subject, String reportedUserId, String category, String detail, Instant submittedAt,
                  int revision, String status) {}
    record Decision(String outcome, String reason, int revision) {}
    record Action(String caseId, Decision decision) {
        String binding() {
            return "report:" + caseId + ":" + decision.revision() + ":" + decision.outcome() + ":" + decision.reason();
        }
    }
    record Challenge(Instant expiresAt) {}
    record Event(String eventId, String actorId, String role, String action, String resourceId, String requestId,
                 String reason, String before, String after, Instant recordedAt) {}

    @GetMapping("/v1/admin/reports")
    public List<Report> queue(@AuthenticationPrincipal PlugPrincipal owner) {
        approval.owner(owner);
        audit(owner, "report.queue_read", "queue");
        return db.query("""
                SELECT id,subject,subject_user,category,detail,submitted_at,revision,status FROM safety_reports
                WHERE status IN ('received','reviewing') ORDER BY submitted_at,id LIMIT 50
                """, (rs, n) -> new Report(rs.getString("id"), rs.getString("subject"), rs.getString("subject_user"),
                rs.getString("category"),
                rs.getString("detail"), rs.getTimestamp("submitted_at").toInstant(), rs.getInt("revision"),
                rs.getString("status")));
    }

    private void audit(PlugPrincipal owner, String operation, String id) {
        db.update("""
                INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,request_id)
                VALUES(?,'owner',?,'safety_report',?,?)
                """, owner.userId(), operation, id, MDC.get("request_id"));
    }

    private Action validate(PlugPrincipal owner, String id, String key, Decision decision) {
        approval.owner(owner);
        if (!id.matches("case_[A-Za-z0-9-]{1,60}")) throw ApiException.notFound("Case not found.");
        IdempotencyKey.require(key, "Supply a retry key.");
        if (!"substantiated".equals(decision.outcome()) && !"dismissed".equals(decision.outcome()))
            throw ApiException.validation("outcome", "invalid", "Choose a report outcome.");
        if (decision.revision() < 1)
            throw ApiException.validation("revision", "invalid", "Supply the report revision.");
        String reason = decision.reason();
        if (reason == null || reason.isBlank() || reason.indexOf(0) >= 0 || reason.codePointCount(0, reason.length()) > 500)
            throw ApiException.validation("reason", "invalid", "Give a reason in up to 500 characters.");
        return new Action(id, decision);
    }

    private String lockPending(Action action) {
        var rows = db.queryForList("SELECT status,revision FROM safety_reports WHERE id=? FOR UPDATE", action.caseId());
        if (rows.isEmpty()) throw ApiException.notFound("Case not found.");
        var row = rows.getFirst();
        String status = (String) row.get("status");
        if (!row.get("revision").equals(action.decision().revision()) || !List.of("received", "reviewing").contains(status))
            throw ApiException.conflict("Refresh this case before deciding.");
        return status;
    }

    @PostMapping("/v1/admin/reports/{id}/challenge")
    public Challenge challenge(@AuthenticationPrincipal PlugPrincipal owner, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @RequestBody Decision decision) {
        var action = validate(owner, id, key, decision);
        String operation = "report_challenge:" + owner.sessionId();
        var prior = requests.replay(owner, operation, key, action, Challenge.class);
        if (prior != null) return prior;
        lockPending(action);
        Instant now = time.clock().instant();
        approval.issueReport(owner, action.binding(), "Report " + id + " outcome: " + decision.outcome(), now);
        audit(owner, "report.challenge", id);
        var result = new Challenge(now.plusSeconds(300));
        requests.remember(owner, operation, key, action, result);
        return result;
    }

    @PostMapping("/v1/admin/reports/{id}/decision")
    public Event decide(@AuthenticationPrincipal PlugPrincipal owner, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key,
            @RequestHeader(name = "X-Report-Approval", required = false) String proof, @RequestBody Decision decision) {
        var action = validate(owner, id, key, decision);
        if (proof == null || !proof.matches("report_[A-Za-z0-9_-]{43,120}"))
            throw ApiException.forbidden("A report approval is required.");
        String operation = "report_decision:" + owner.sessionId();
        var prior = requests.replay(owner, operation, key, action, Event.class);
        if (prior != null) return prior;
        String before = lockPending(action);
        Instant now = time.clock().instant();
        approval.consume(owner, action.binding(), proof, now);
        var event = new Event("evt_" + UUID.randomUUID(), owner.userId(), "owner", "report_resolved", id,
                MDC.get("request_id"), decision.reason(), before, decision.outcome(), now);
        db.update("UPDATE safety_reports SET status=?,revision=revision+1 WHERE id=?", event.after(), id);
        db.update("""
                INSERT INTO audit_events(event_id,actor_id,actor_role,action,resource,resource_id,request_id,
                                         reason,previous_state,resulting_state,occurred_at)
                VALUES(?,?,'owner',?,'safety_report',?,?,?,jsonb_build_object('status',?::text),
                       jsonb_build_object('status',?::text),?)
                """, event.eventId(), owner.userId(), event.action(), id, event.requestId(), event.reason(),
                before, event.after(), Timestamp.from(now));
        requests.remember(owner, operation, key, action, event);
        return event;
    }
}
