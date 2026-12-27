package app.plug.reputation;

import app.plug.request.IdempotencyKey;
import app.plug.request.RequestClock;
import app.plug.request.RequestService;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import java.sql.Timestamp;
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
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/v1/requests/{id}/rating")
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.ratings.enabled"}, havingValue = "true")
public class RatingController {
    private final RequestService requests;
    private final JdbcTemplate jdbc;
    private final RequestClock clock;
    private final ReputationLedger ledger;

    RatingController(RequestService requests, JdbcTemplate jdbc, RequestClock clock, ReputationLedger ledger) {
        this.ledger = ledger;
        this.requests = requests;
        this.jdbc = jdbc;
        this.clock = clock;
    }

    record Receipt(String ratingId, String status) {}
    record Submission(String requestId, int score, String review) {}

    private String eligible(PlugPrincipal caller, String id) {
        var rows = jdbc.queryForList("""
                SELECT r.status, v.provider_id FROM requests r
                LEFT JOIN request_reservations v ON v.request_id=r.id AND v.status='confirmed'
                WHERE r.id=? AND r.user_id=? FOR UPDATE OF r
                """, id, caller.userId());
        if (rows.isEmpty()) throw ApiException.notFound("Request not found.");
        var row = rows.getFirst();
        if (!"completed".equals(row.get("status")) || row.get("provider_id") == null
                || caller.userId().equals(row.get("provider_id"))) {
            throw ApiException.conflict("Only a completed provider booking can be rated.");
        }
        return (String) row.get("provider_id");
    }

    private Receipt receipt(String id) {
        return jdbc.query("SELECT id,status FROM job_ratings WHERE request_id=?",
                (rs, n) -> new Receipt(rs.getString(1), rs.getString(2)), id).stream().findFirst().orElse(null);
    }

    @GetMapping
    @Transactional
    public Receipt get(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id) {
        requests.requireCaller(caller);
        requests.requireConsent(caller);
        eligible(caller, id);
        var result = receipt(id);
        if (result == null) throw ApiException.notFound("No rating submitted.");
        return result;
    }

    @PostMapping
    @Transactional
    public Receipt submit(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(name = "Idempotency-Key", required = false) String key, @RequestBody JsonNode body) {
        IdempotencyKey.require(key, "A retry key is required.");
        var score = body.path("score");
        var review = body.get("review");
        if (!body.isObject() || body.size() != (review == null ? 1 : 2) || !score.isIntegralNumber()
                || !score.canConvertToInt() || score.intValue() < 0 || score.intValue() > 100)
            throw ApiException.validation("score", "invalid", "Choose a whole number from 0 to 100.");
        if (review != null && (!review.isTextual() || review.textValue().isBlank()
                || review.textValue().contains("\u0000") || review.textValue().codePointCount(0, review.textValue().length()) > 1000))
            throw ApiException.validation("review", "invalid", "Write up to 1,000 characters or omit the review.");
        requests.lockAccount(caller);
        requests.requireConsent(caller);
        String provider = eligible(caller, id);
        var input = new Submission(id, score.intValue(), review == null ? null : review.textValue());
        var replay = requests.replay(caller, "rate_job", key, input, Receipt.class);
        if (replay != null) return replay;
        if (receipt(id) != null) throw ApiException.conflict("This booking already has a rating.");
        var result = new Receipt("rat_" + UUID.randomUUID(), "submitted");
        var now = Timestamp.from(clock.clock().instant());
        String signal = ledger.screen(provider, caller.userId());
        jdbc.update("INSERT INTO job_ratings(id,request_id,score,review,submitted_at,risk_signal) VALUES(?,?,?,?,?,?)",
                result.ratingId(), id, input.score(), input.review(), now, signal);
        if (signal != null) requests.refreshReputation(provider, "rating_flagged");
        jdbc.update("INSERT INTO audit_events(occurred_at,actor_id,actor_role,action,resource,resource_id,request_id)"
                + " VALUES(?,?,'customer','rating.submitted','rating',?,?)",
                now, caller.userId(), result.ratingId(), MDC.get("request_id"));
        requests.remember(caller, "rate_job", key, input, result);
        return result;
    }
}
