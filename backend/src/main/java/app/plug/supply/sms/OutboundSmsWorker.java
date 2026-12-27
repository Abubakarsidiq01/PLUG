package app.plug.supply.sms;

import app.plug.foundation.ExternalCall;
import io.micrometer.observation.ObservationRegistry;
import org.springframework.beans.factory.annotation.Autowired;
import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ThreadLocalRandom;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S9 outbound SMS (manual 19.7). Each tick claims at most 10 due sms_outbox rows with FOR UPDATE
/// SKIP LOCKED and a lease in a short transaction, then sends each outside it.
///
/// Send-time check: a rejected supplier gets nothing. stop_confirm, pause_confirm and help go even to a
/// suppressed or paused number, at most once per template per number in 24 hours. optin_confirm goes only
/// while consent is pending_confirmation and the number is not suppressed. Every other text needs a
/// verified supplier, granted consent (a pause that has run out counts) and no active suppression row.
/// Anything else is marked suppressed.
///
/// At most once: the lease and the status guard keep a second worker off a row. Only a failure known to
/// have happened before Twilio took the text (connection refused, HTTP 429) is retried, with backoff
/// (250 ms base, jitter) up to 3 attempts, then dead-lettered. An unknown outcome (timeout or 5xx after
/// the request went out) is dead-lettered at once; a failure after Twilio accepted the text leaves the
/// lease, and the expired-lease sweep dead-letters the row. 5 transient or unknown failures in a row end
/// the tick early (circuit breaker); the rows not reached stay queued. A permanent failure is failed with
/// Twilio's code. Suppressed and failed rows are audited. Logs carry the row id and outcome only.
public class OutboundSmsWorker {
    @Autowired private ObservationRegistry observations = ObservationRegistry.NOOP;

    static final int BATCH = 10;
    static final int MAX_ATTEMPTS = 3;
    static final int BREAKER = 5;
    private static final long BASE_BACKOFF_MS = 250;
    private static final Duration LEASE = Duration.ofMinutes(5);
    private static final int BUSINESS_MAX = 30;
    private static final String UNKNOWN = "send outcome unknown";
    private static final Set<String> EXEMPT = Set.of("stop_confirm", "pause_confirm", "help");
    private static final Logger log = LoggerFactory.getLogger(OutboundSmsWorker.class);
    private final JdbcTemplate jdbc;
    private final TransactionTemplate transaction;
    private final Clock clock;
    private final ObjectMapper mapper;
    private final SupplierPhones phones;
    private final SmsGateway gateway;
    private final SmsTemplates templates;
    private final String statusCallback;
    private final boolean tickEnabled;

    public OutboundSmsWorker(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock, ObjectMapper mapper, SupplierPhones phones,
            SmsGateway gateway, SmsTemplates templates, String publicWebhookUrl, boolean tickEnabled) {
        this.tickEnabled = tickEnabled;
        this.jdbc = jdbc;
        this.transaction = new TransactionTemplate(manager);
        this.clock = clock;
        this.mapper = mapper;
        this.phones = phones;
        this.gateway = gateway;
        this.templates = templates;
        this.statusCallback = publicWebhookUrl.replaceAll("/+$", "") + TwilioWebhookController.STATUS;
    }

    @Scheduled(fixedDelayString = "${plug.supplier-messaging.sender-delay-ms:1000}",
            initialDelayString = "${plug.supplier-messaging.sender-delay-ms:1000}")
    public void tick() {
        // plug.supplier-messaging.sender-enabled=false (every test context) leaves sendDue() to explicit calls.
        if (!tickEnabled) return;
        try { sendDue(); }
        catch (RuntimeException failure) {
            // No SQL, number or body in operational logs.
            log.warn("sms_sender_failed exception_type={}", failure.getClass().getSimpleName());
        }
    }

    /// Sends up to 10 due rows and returns how many were sent.
    public int sendDue() {
        List<Map<String, Object>> claimed = transaction.execute(ignored -> {
            Timestamp now = Timestamp.from(clock.instant());
            // A lease that ran out means a send whose outcome is unknown: dead-letter it rather than risk a second text.
            jdbc.update("""
                    UPDATE sms_outbox SET status='dead_lettered', dead_lettered_at=?, last_error=?, lease_until=NULL, updated_at=?
                    WHERE id IN (SELECT id FROM sms_outbox WHERE status='queued' AND lease_until <= ? LIMIT 10 FOR UPDATE SKIP LOCKED)
                    """, now, UNKNOWN, now, now);
            // UPDATE ... RETURNING comes back in no particular order, so the claimed rows are sorted again:
            // oldest due first, then created_at, then id.
            return jdbc.queryForList("""
                    WITH due AS (
                      SELECT id FROM sms_outbox
                       WHERE status='queued' AND lease_until IS NULL AND next_attempt_at <= ?
                       ORDER BY next_attempt_at, created_at, id
                       LIMIT ?
                       FOR UPDATE SKIP LOCKED
                    ), claimed AS (
                      UPDATE sms_outbox o SET lease_until=?, attempts=attempts+1
                        FROM due
                       WHERE o.id = due.id
                      RETURNING o.id, o.supplier_id, o.template, o.params::text AS params, o.attempts, o.next_attempt_at, o.created_at)
                    SELECT * FROM claimed ORDER BY next_attempt_at, created_at, id
                    """, now, BATCH, Timestamp.from(now.toInstant().plus(LEASE)));
        });
        int sent = 0;
        int failuresInARow = 0;
        for (int i = 0; i < claimed.size(); i++) {
            var row = claimed.get(i);
            if (failuresInARow >= BREAKER) {
                // Not attempted: give the row back untouched.
                jdbc.update("UPDATE sms_outbox SET lease_until=NULL, attempts=attempts-1 WHERE id=? AND status='queued' AND lease_until IS NOT NULL",
                        row.get("id"));
                continue;
            }
            String outcome;
            try { outcome = send(row); }
            catch (RuntimeException unrecorded) {
                // Twilio took the text but the result could not be stored: the lease stays, so the sweep dead-letters it.
                outcome = "unrecorded";
            }
            if (outcome.equals("sent")) sent++;
            failuresInARow = Set.of("retry", "unknown", "dead_lettered").contains(outcome) ? failuresInARow + 1 : 0;
            log.info("sms_send message_id={} outcome={}", row.get("id"), outcome);
        }
        if (failuresInARow >= BREAKER) log.warn("sms_sender_breaker_open consecutive_failures={}", failuresInARow);
        return sent;
    }

    private String send(Map<String, Object> row) {
        String id = (String) row.get("id");
        String template = (String) row.get("template");
        int attempts = ((Number) row.get("attempts")).intValue();
        Timestamp now = Timestamp.from(clock.instant());
        String to;
        String body;
        try {
            var supplier = jdbc.queryForMap("""
                    SELECT s.business_name, s.phone_hash, s.phone_ciphertext,
                           COALESCE(s.verification_status, '') AS verification, COALESCE(s.consent_state, '') AS consent,
                           COALESCE(s.consent_state='granted' OR (s.consent_state='paused' AND s.paused_until <= ?), FALSE) AS consented,
                           EXISTS (SELECT 1 FROM sms_suppressions x WHERE x.phone_hash=s.phone_hash
                                   AND (x.state='revoked' OR COALESCE(x.paused_until > ?, FALSE))) AS suppressed,
                           (SELECT count(*) FROM sms_outbox o JOIN suppliers p ON p.id=o.supplier_id
                             WHERE p.phone_hash=s.phone_hash AND o.template=? AND o.id<>?
                               AND (o.provider_sid IS NOT NULL OR o.status='dead_lettered') AND o.created_at > ?) AS recent
                    FROM suppliers s WHERE s.id=?
                    """, now, now, template, id, Timestamp.from(now.toInstant().minus(Duration.ofHours(24))), row.get("supplier_id"));
            if (!allowed(template, supplier)) {
                finish(id, "suppressed", null, null, now);
                return "suppressed";
            }
            Map<String, String> params;
            try {
                params = new HashMap<>(mapper.readValue((String) row.get("params"), new TypeReference<Map<String, String>>() {}));
                params.put("business", business((String) supplier.get("business_name")));
                body = templates.render(template, params);
            } catch (IllegalArgumentException | com.fasterxml.jackson.core.JsonProcessingException unrenderable) {
                finish(id, "failed", null, "template could not be rendered", now);
                return "failed";
            }
            String phoneHash = (String) supplier.get("phone_hash");
            to = phones.decrypt((byte[]) supplier.get("phone_ciphertext"), phoneHash);
        } catch (RuntimeException beforeSending) {
            // Nothing went out: safe to retry.
            return retry(id, attempts, now);
        }
        String sid;
        try (var call = ExternalCall.start(observations, ExternalCall.Operation.SMS)) {
            sid = gateway.send(to, body, statusCallback);
            call.success();
        } catch (SmsGateway.PermanentFailure refused) {
            String code = refused.getErrorCode();
            finish(id, "failed", code != null && code.matches("[0-9]{1,10}") ? code : null, "provider refused the text", now);
            return "failed";
        } catch (SmsGateway.TransientFailure notSent) {
            // Twilio never took the text. The exception text may hold a value, so it is never stored.
            return retry(id, attempts, now);
        } catch (RuntimeException unknown) {
            // UnknownOutcome or anything unexpected: the text may have gone, so it is never resent.
            jdbc.update("UPDATE sms_outbox SET status='dead_lettered', dead_lettered_at=?, last_error=?, lease_until=NULL, updated_at=?"
                    + " WHERE id=? AND status='queued'", now, UNKNOWN, now, id);
            return "unknown";
        }
        // Outside the retry handling: a failure here propagates and leaves the lease (see sendDue).
        jdbc.update("UPDATE sms_outbox SET status='sent', provider_sid=?, lease_until=NULL, last_error=NULL, updated_at=? WHERE id=?"
                + " AND status IN ('queued','suppressed')", sid, Timestamp.from(clock.instant()), id);
        return "sent";
    }

    private static boolean allowed(String template, Map<String, Object> s) {
        if (s.get("verification").equals("rejected")) return false;
        if (EXEMPT.contains(template)) return ((Number) s.get("recent")).intValue() == 0;
        boolean suppressed = Boolean.TRUE.equals(s.get("suppressed"));
        if (template.equals("optin_confirm")) return s.get("consent").equals("pending_confirmation") && !suppressed;
        return s.get("verification").equals("verified") && Boolean.TRUE.equals(s.get("consented")) && !suppressed;
    }

    private String retry(String id, int attempts, Timestamp now) {
        if (attempts >= MAX_ATTEMPTS) {
            jdbc.update("UPDATE sms_outbox SET status='dead_lettered', dead_lettered_at=?, last_error='retries exhausted after a transient failure',"
                    + " lease_until=NULL, updated_at=? WHERE id=? AND status='queued'", now, now, id);
            return "dead_lettered";
        }
        long delay = BASE_BACKOFF_MS * (1L << (attempts - 1));
        Instant next = clock.instant().plusMillis(delay + ThreadLocalRandom.current().nextLong(delay / 2 + 1));
        jdbc.update("UPDATE sms_outbox SET next_attempt_at=?, last_error='transient failure, will retry', lease_until=NULL, updated_at=?"
                + " WHERE id=? AND status='queued'", Timestamp.from(next), now, id);
        return "retry";
    }

    /// Suppressed and failed rows are audited by row id and outcome only: never a number or a body.
    private void finish(String id, String status, String errorCode, String error, Timestamp now) {
        if (jdbc.update("UPDATE sms_outbox SET status=?, error_code=?, last_error=?, lease_until=NULL, updated_at=? WHERE id=? AND status='queued'",
                status, errorCode, error, now, id) == 1) {
            jdbc.update("INSERT INTO audit_events(occurred_at,actor_id,actor_role,action,resource,resource_id,reason,request_id)"
                    + " VALUES(?,'system','system','sms.send','sms_message',?,?,NULL)", now, id, status);
        }
    }

    /// templates.v1 business: the name cut at a word and never more than 30 characters.
    static String business(String name) {
        if (name.length() <= BUSINESS_MAX) return name;
        int cut = name.lastIndexOf(' ', BUSINESS_MAX);
        return (cut > 0 ? name.substring(0, cut) : name.substring(0, BUSINESS_MAX)).strip();
    }

    @Override public String toString() { return "OutboundSmsWorker"; }
}
