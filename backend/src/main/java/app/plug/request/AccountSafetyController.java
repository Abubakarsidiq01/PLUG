package app.plug.request;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import java.util.List;
import java.util.UUID;
import org.slf4j.MDC;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.ResponseStatus;
import org.springframework.web.bind.annotation.RestController;

@RestController
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.account-safety.enabled"}, havingValue = "true")
@Transactional
public class AccountSafetyController {
    private final JdbcTemplate db;
    private final RequestService requests;
    private final ObjectMapper mapper;

    AccountSafetyController(JdbcTemplate db, RequestService requests, ObjectMapper mapper) {
        this.db = db;
        this.requests = requests;
        this.mapper = mapper;
    }

    private void authorize(PlugPrincipal caller) {
        requests.lockAccount(caller);
        requests.requireConsent(caller);
        requests.limit(requests.limiter, "account:" + caller.userId(), 60);
    }

    // Normalize top-level field order so a retry from another JSON encoder hashes identically.
    private ObjectNode ordered(JsonNode body) {
        var result = mapper.createObjectNode();
        var fields = new java.util.TreeSet<String>();
        body.fieldNames().forEachRemaining(fields::add);
        fields.forEach(name -> result.set(name, body.get(name)));
        return result;
    }

    private void validate(JsonNode body, List<String> fields) {
        var revision = body.path("revision");
        if (!body.isObject() || body.size() != fields.size() + 1 || !revision.isIntegralNumber()
                || !revision.canConvertToInt() || revision.intValue() < 1
                || fields.stream().anyMatch(field -> !body.path(field).isBoolean()))
            throw ApiException.validation("body", "invalid", "Send the current revision and each choice.");
    }

    private ObjectNode next(ObjectNode current, JsonNode body) {
        int revision = current.get("revision").intValue();
        if (revision != body.get("revision").intValue())
            throw requests.stateConflict("revision", "stale_revision", "Reload your settings and try again.");
        return current.equals(body) ? current : ((ObjectNode) body).deepCopy().put("revision", revision + 1);
    }

    private void audit(PlugPrincipal caller, String action, String resource, String id, JsonNode before, JsonNode after) {
        db.update("""
                INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,request_id,previous_state,resulting_state)
                VALUES(?,?,?,?,?,?,?::jsonb,?::jsonb)
                """, caller.userId(), caller.hasScope(PlugPrincipal.SCOPE_MEMBER) ? "member" : "guest",
                action, resource, id, MDC.get("request_id"), before == null ? null : before.toString(), after.toString());
    }

    private ObjectNode settings(String user, String kind) {
        if (kind.equals("privacy") && db.queryForList("SELECT user_id FROM provider_profiles WHERE user_id=?", user).isEmpty())
            throw ApiException.forbidden("A provider profile is required.");
        var rows = db.queryForList("SELECT choices::text FROM account_settings WHERE user_id=? AND kind=?", String.class, user, kind);
        if (!rows.isEmpty()) {
            try { return (ObjectNode) mapper.readTree(rows.getFirst()); }
            catch (com.fasterxml.jackson.core.JsonProcessingException invalid) { throw new IllegalStateException("Invalid settings"); }
        }
        var initial = mapper.createObjectNode().put("revision", 1);
        return kind.equals("privacy") ? initial.put("profile_visible", true)
                : initial.put("request_updates", false).put("provider_matches", false).put("scout_tasks", false);
    }

    @GetMapping("/v1/me/{kind:notifications|privacy}")
    public ObjectNode read(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String kind) {
        authorize(caller);
        return settings(caller.userId(), kind);
    }

    @PutMapping("/v1/me/{kind:notifications|privacy}")
    public ObjectNode update(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String kind,
            @RequestHeader(name = "Idempotency-Key", required = false) String retry, @RequestBody JsonNode body) {
        authorize(caller);
        IdempotencyKey.require(retry, "A retry key is required.");
        boolean privacy = kind.equals("privacy");
        validate(body, privacy ? List.of("profile_visible") : List.of("request_updates", "provider_matches", "scout_tasks"));
        var current = settings(caller.userId(), kind);
        var replay = requests.replay(caller, kind, retry, ordered(body), ObjectNode.class);
        if (replay != null) return replay;
        var saved = next(current, body);
        if (!current.equals(saved)) {
            db.update("""
                    INSERT INTO account_settings(user_id,kind,revision,choices) VALUES(?,?,?,?::jsonb)
                    ON CONFLICT(user_id,kind) DO UPDATE SET revision=excluded.revision,choices=excluded.choices
                    """, caller.userId(), kind, saved.get("revision").intValue(), saved.toString());
            if (privacy && !saved.get("profile_visible").booleanValue()) {
                db.queryForList("SELECT user_id FROM provider_profiles WHERE user_id=? FOR UPDATE", caller.userId());
                db.update("UPDATE request_matches SET safety_closed=true WHERE provider_id=? AND replied_at IS NULL", caller.userId());
            }
            audit(caller, kind + ".updated", "account", caller.userId(), current, saved);
        }
        requests.remember(caller, kind, retry, ordered(body), saved);
        return saved;
    }

    private String counterpart(String user, String ref, String subject) {
        String query;
        if (subject.equals("review") && ref.startsWith("rat_")) query = """
                SELECT r.user_id FROM job_ratings j JOIN requests r ON r.id=j.request_id
                JOIN request_reservations v ON v.request_id=r.id AND v.status='confirmed'
                WHERE j.id=? AND v.provider_id=? AND j.status='published'
                """;
        else if (subject.equals("scout_task") && ref.startsWith("tsk_")) query = """
                SELECT c.requester FROM scout_tasks t JOIN live_checks c ON c.id=t.check_id WHERE t.id=? AND t.scout=?
                AND c.requester IS NOT NULL
                """;
        else if (List.of("interaction", "profile").contains(subject) && ref.startsWith("off_")) query = """
                SELECT o.provider_id FROM request_offers o JOIN requests r ON r.id=o.request_id
                WHERE o.id=? AND r.user_id=? AND o.provider_id IS NOT NULL
                """;
        else if (subject.equals("interaction") && ref.startsWith("mat_")) query = """
                SELECT r.user_id FROM request_matches m JOIN requests r ON r.id=m.request_id
                WHERE m.match_id=? AND m.provider_id=?
                """;
        else throw ApiException.notFound("Interaction not found.");
        return db.queryForList(query, String.class, ref, user).stream().filter(id -> !user.equals(id)).findFirst()
                .orElseThrow(() -> ApiException.notFound("Interaction not found."));
    }

    private ObjectNode block(String user, String other) {
        return db.queryForObject("""
                SELECT EXISTS(SELECT 1 FROM live_blocks WHERE blocker=? AND blocked=?),
                       COALESCE((SELECT revision FROM block_revisions WHERE actor=? AND counterpart=?),1)
                """, (rs,n) -> mapper.createObjectNode().put("blocked", rs.getBoolean(1)).put("revision", rs.getInt(2)),
                user, other, user, other);
    }

    @GetMapping("/v1/me/blocks/{ref}")
    public ObjectNode readBlock(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String ref) {
        authorize(caller);
        return block(caller.userId(), counterpart(caller.userId(), ref, "interaction"));
    }

    @PutMapping("/v1/me/blocks/{ref}")
    public ObjectNode updateBlock(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String ref,
            @RequestHeader(name = "Idempotency-Key", required = false) String retry, @RequestBody JsonNode body) {
        IdempotencyKey.require(retry, "A retry key is required.");
        validate(body, List.of("blocked"));
        String user = caller.userId();
        requests.requireCaller(caller);
        requests.requireConsent(caller);
        String other = counterpart(user, ref, "interaction");
        // Both directions acquire the pair in the same order, before matching or offer changes.
        db.queryForList("SELECT id FROM users WHERE id IN (?,?) ORDER BY id FOR NO KEY UPDATE", user, other);
        authorize(caller);
        var input = List.of(ref, ordered(body));
        var replay = requests.replay(caller, "block", retry, input, ObjectNode.class);
        if (replay != null) return replay;
        var current = block(user, other);
        var saved = next(current, body);
        if (!current.equals(saved)) {
            if (saved.get("blocked").booleanValue()) {
                db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", user, other);
                requests.closeInteractions(user, other);
            } else db.update("DELETE FROM live_blocks WHERE blocker=? AND blocked=?", user, other);
            db.update("""
                    INSERT INTO block_revisions VALUES(?,?,?) ON CONFLICT(actor,counterpart)
                    DO UPDATE SET revision=excluded.revision
                    """, user, other, saved.get("revision").intValue());
            audit(caller, "block.updated", "interaction", ref, current, saved);
        }
        requests.remember(caller, "block", retry, input, saved);
        return saved;
    }

    record PrivateReport(JsonNode body) {
        @com.fasterxml.jackson.annotation.JsonCreator(mode = com.fasterxml.jackson.annotation.JsonCreator.Mode.DELEGATING)
        PrivateReport {}
        @Override public String toString() { return "SafetyReport[redacted]"; }
    }

    @PostMapping("/v1/reports")
    @ResponseStatus(HttpStatus.CREATED)
    public ObjectNode report(@AuthenticationPrincipal PlugPrincipal caller,
            @RequestHeader(name = "Idempotency-Key", required = false) String retry, @RequestBody PrivateReport input) {
        authorize(caller);
        IdempotencyKey.require(retry, "A retry key is required.");
        JsonNode body = ordered(input.body());
        String ref = body.path("reference_id").asText("");
        String subject = body.path("subject").asText("");
        String category = body.path("category").asText("");
        String detail = body.path("detail").textValue();
        if (!body.isObject() || body.size() != (detail == null ? 3 : 4)
                || !List.of("interaction","profile","review","scout_task").contains(subject)
                || !ref.matches("(off|mat|rat|tsk)_[A-Za-z0-9-]{1,60}")
                || !List.of("unsafe","harassment","fraud","privacy","other").contains(category)
                || detail != null && (detail.isBlank() || detail.indexOf(0) >= 0 || detail.codePointCount(0,detail.length()) > 500))
            throw ApiException.validation("body", "invalid", "Check the report category, reference and details.");
        // The eraser reads reports after locking these rows, so a report is seen by it or comes after a complete erase.
        db.queryForList("""
                SELECT r.id FROM requests r WHERE r.id IN (SELECT request_id FROM request_offers WHERE id=?
                    UNION ALL SELECT request_id FROM request_matches WHERE match_id=?
                    UNION ALL SELECT request_id FROM job_ratings WHERE id=?) FOR KEY SHARE
                """, ref, ref, ref);
        db.queryForList("SELECT id FROM live_checks WHERE id IN (SELECT check_id FROM scout_tasks WHERE id=?) FOR KEY SHARE", ref);
        String about = counterpart(caller.userId(), ref, subject);
        var replay = requests.replay(caller, "safety_report", retry, body, ObjectNode.class);
        if (replay != null) return replay;
        requests.limit(requests.limiter, "reports:" + caller.userId(), 10);
        String id = "case_" + UUID.randomUUID();
        db.update("INSERT INTO safety_reports(id,reporter,subject,reference_id,category,detail,subject_user)"
                + " VALUES(?,?,?,?,?,?,?)", id, caller.userId(), subject, ref, category, detail, about);
        var receipt = mapper.createObjectNode().put("case_id", id).put("status", "received");
        audit(caller, "report.received", "safety_report", id, null, receipt);
        requests.remember(caller, "safety_report", retry, body, receipt);
        return receipt;
    }
}
