package app.plug.request;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import java.sql.Timestamp;
import java.util.Set;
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
import org.springframework.web.bind.annotation.RestController;

/// A reservation's enrollment survives later flag changes. An unanswered appointment stays
/// unverified. Only the current participant's answer is exposed, never the other party's report.
@RestController
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
public class BookingOutcomeController {
    private static final Set<String> RESPONSES = Set.of("completed", "working", "no_show", "problem");
    private final RequestService requests;
    private final JdbcTemplate jdbc;
    private final RequestClock clock;

    public BookingOutcomeController(RequestService requests, JdbcTemplate jdbc, RequestClock clock) {
        this.requests = requests;
        this.jdbc = jdbc;
        this.clock = clock;
    }

    record Outcome(String state, String response, boolean bothRequired) {}

    @GetMapping("/v1/requests/{id}/outcome")
    @Transactional
    public ResponseEntity<Outcome> read(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id) {
        return outcome(caller, id, null);
    }

    @PostMapping("/v1/requests/{id}/outcome")
    @Transactional
    public ResponseEntity<Outcome> submit(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestBody(required = false) JsonNode body) {
        if (body == null || !body.isObject() || body.size() != 1 || !body.path("response").isTextual()
                || !RESPONSES.contains(body.path("response").asText())) {
            throw ApiException.validation("response", "invalid", "Choose a service outcome.");
        }
        return outcome(caller, id, body.path("response").asText());
    }

    private ResponseEntity<Outcome> outcome(PlugPrincipal caller, String id, String response) {
        requests.requireCaller(caller);
        requests.limit(requests.limiter, "outcomes:" + caller.userId(), 60);
        requests.lockAccount(caller);
        if (response != null) requests.requireConsent(caller);
        var rows = jdbc.queryForList("""
                SELECT r.user_id, r.status, v.id, v.provider_id, o.available_at, o.source,
                       v.customer_outcome, v.provider_outcome, m.match_id,
                       """ + RequestService.ANSWERS_DUE + """
                        AS answers_due
                FROM requests r JOIN request_reservations v ON v.request_id=r.id
                JOIN request_offers o ON o.id=v.offer_id AND o.request_id=r.id
                LEFT JOIN request_matches m ON m.request_id=r.id AND v.provider_id IN (m.provider_id, m.supplier_id)
                WHERE r.id=? AND r.status IN ('confirmed','completed') AND v.status='confirmed'
                  AND v.outcome_required AND o.source IN ('portal','sms')
                  AND (r.user_id=? OR (o.source='portal' AND v.provider_id=?))
                FOR UPDATE OF r, v
                """, id, caller.userId(), caller.userId());
        if (rows.isEmpty()) throw ApiException.notFound("Booking outcome unavailable.");
        var row = rows.getFirst();
        boolean customer = caller.userId().equals(row.get("user_id"));
        boolean both = "portal".equals(row.get("source"));
        boolean completed = "completed".equals(row.get("status"));
        String mine = (String) row.get(customer ? "customer_outcome" : "provider_outcome");
        String other = (String) row.get(customer ? "provider_outcome" : "customer_outcome");
        var now = clock.clock().instant();
        boolean beforeStart = now.isBefore(((Timestamp) row.get("available_at")).toInstant());
        if (response != null && !response.equals(mine)) {
            // A booking the worker closed still takes a first answer, so one that raced the worker is never lost.
            if (beforeStart || (completed && response.equals("working")) || (mine != null && !mine.equals("working"))) {
                throw requests.stateConflict("response", "outcome_closed", "Refresh the booking before responding.");
            }
            jdbc.update(customer
                    ? "UPDATE request_reservations SET customer_outcome=?,customer_outcome_at=? WHERE id=?"
                    : "UPDATE request_reservations SET provider_outcome=?,provider_outcome_at=? WHERE id=?",
                    response, Timestamp.from(now), row.get("id"));
            mine = response;
            if (response.equals("completed") && !completed && ("completed".equals(other)
                    || (!both && !now.isAfter(((Timestamp) row.get("answers_due")).toInstant())))) {
                requests.completeJob(id, (String) row.get("provider_id"));
                completed = true;
            } else if (customer && concern(response)) {
                String providerId = (String) row.get("provider_id");
                String matchId = (String) row.get("match_id");
                if (matchId != null) {
                    String caseId = "case_" + java.util.UUID.randomUUID();
                    jdbc.update("""
                            INSERT INTO safety_reports(id,reporter,subject,reference_id,category,detail,submitted_at,
                                                       subject_user)
                            VALUES(?,?,'interaction',?,'other',?,?,?)
                            """, caseId, caller.userId(), matchId,
                            "no_show".equals(response) ? "Customer reported provider no-show." : "Customer reported booking problem.",
                            Timestamp.from(now), both ? providerId : null);
                }
            }
        }
        String state = completed ? "completed" : beforeStart ? "scheduled"
                : concern(mine) || concern(other) ? "disputed"
                : "working".equals(mine) || "working".equals(other) ? "working" : "awaiting";
        return ResponseEntity.ok().cacheControl(CacheControl.noStore()).body(new Outcome(state, mine, both));
    }

    private static boolean concern(String value) {
        return "no_show".equals(value) || "problem".equals(value);
    }
}
