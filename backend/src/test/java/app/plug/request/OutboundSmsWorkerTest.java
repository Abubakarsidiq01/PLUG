package app.plug.request;

import app.plug.supply.sms.OutboundSmsWorker;
import app.plug.supply.sms.SmsGateway;

import static org.assertj.core.api.Assertions.assertThat;

import java.sql.Timestamp;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.logging.LogLevel;
import org.springframework.boot.logging.LoggingSystem;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;
import org.springframework.test.context.ActiveProfiles;

/// P3.S9 outbound worker (manual 19.7). Texts queued in sms_outbox are sent by a bounded worker: at most 10 a
/// tick, each row at most once even with two workers, STOP/PAUSE that lands first suppresses the text at send
/// time (except stop_confirm, pause_confirm, help), a transient failure retries with backoff and then
/// dead-letters, a permanent failure is failed with its Twilio error code, nothing sensitive is logged.
///
/// Assumed names (none exist yet):
///  - OutboundSmsWorker.sendDue(): public int, sends up to 10 due rows and returns how many it sent.
///    The @Scheduled tick is made idle here with plug.supplier-messaging.sender-delay-ms.
///  - SmsGateway.TransientFailure(String message) and SmsGateway.PermanentFailure(String errorCode), both
///    RuntimeExceptions nested in SmsGateway; PermanentFailure.getErrorCode().
///  - sms_outbox (V17): request_id, params jsonb, attempts int, next_attempt_at, lease_until, last_error, dead_lettered_at.
///    A row is due when status='queued' and next_attempt_at <= now(). request_id has no foreign key.
///  - the worker adds business (the supplier's business_name) to params; terms_url and support come from
///    plug.supplier-messaging.terms-url and support-contact.
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real", "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006", "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example",
        "plug.supplier-messaging.terms-url=plug.test/sms", "plug.supplier-messaging.support-contact=help@plug.test",
        "plug.supplier-messaging.sender-delay-ms=3600000"})
@ActiveProfiles("db")
@org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc
@ExtendWith(OutputCaptureExtension.class)
class OutboundSmsWorkerTest extends TwilioWebhookBase {
    static final String OUTREACH = "{\"distance\":\"1.2 mi\",\"service\":\"Zephyrwick cut\",\"window\":\"today by 6:30pm\","
            + "\"budget\":\"under $45\",\"minutes\":\"5\"}";

    @TestConfiguration
    static class FakeGatewayConfig {
        @Bean @Primary RecordingGateway recordingGateway() { return new RecordingGateway(); }
    }

    /// Records every send; a scripted failure is thrown by the next send that reaches it.
    static final class RecordingGateway implements SmsGateway {
        record Sent(String to, String body, String callback, String sid) {}
        final List<Sent> sent = Collections.synchronizedList(new ArrayList<>());
        final ConcurrentLinkedQueue<RuntimeException> script = new ConcurrentLinkedQueue<>();
        volatile long delayMs = 0;
        /// P3.S9: a sid the next send answers with (one the outbox cannot store makes recording fail).
        volatile String nextSid;

        @Override public String send(String to, String body, String statusCallbackUrl) {
            if (delayMs > 0) { try { Thread.sleep(delayMs); } catch (InterruptedException e) { Thread.currentThread().interrupt(); } }
            RuntimeException failure = script.poll();
            if (failure != null) throw failure;
            String sid = nextSid != null ? nextSid : "SM" + UUID.randomUUID().toString().replace("-", "");
            nextSid = null;
            sent.add(new Sent(to, body, statusCallbackUrl, sid));
            return sid;
        }
    }

    @Autowired OutboundSmsWorker worker;
    @Autowired RecordingGateway gateway;

    @BeforeEach void resetGateway() { gateway.sent.clear(); gateway.script.clear(); gateway.delayMs = 0; gateway.nextSid = null; }

    /// Other test classes (opt-in, staff create) leave queued rows that are due and older than this test's,
    /// so sendDue() would claim them first. Park them; this class's own rows are inserted afterwards.
    @BeforeEach void parkOtherClassesQueuedRows() {
        jdbc.update("UPDATE sms_outbox SET next_attempt_at=now() + interval '100 years' WHERE status='queued'");
    }

    /// A granted, verified supplier with an empty outbox.
    Sup supplier(String consent) throws Exception {
        Sup s = seed(consent);
        jdbc.update("UPDATE suppliers SET verification_status='verified' WHERE id=?", s.id());
        return s;
    }
    String queue(Sup s, String template, String paramsJson, String nextAttemptSql) {
        String id = "msg_" + UUID.randomUUID();
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,created_at,params,attempts,next_attempt_at) VALUES(?,?,?,'queued',now(),?::jsonb,0,"
                + nextAttemptSql + ")", id, s.id(), template, paramsJson);
        return id;
    }
    String queue(Sup s, String template) { return queue(s, template, "{}", "now() - interval '1 minute'"); }
    String status(String id) { return jdbc.queryForObject("SELECT status FROM sms_outbox WHERE id=?", String.class, id); }
    int attempts(String id) { return jdbc.queryForObject("SELECT attempts FROM sms_outbox WHERE id=?", Integer.class, id); }
    void makeDue(String id) { jdbc.update("UPDATE sms_outbox SET next_attempt_at=now() - interval '1 second', lease_until=NULL WHERE id=?", id); }
    void suppress(Sup s, String state) {
        jdbc.update("INSERT INTO sms_suppressions(phone_hash,supplier_id,state,source,since,paused_until,phone_last2) VALUES(?,?,?,?,now(),"
                + (state.equals("paused") ? "now() + interval '1 day'" : "NULL") + ",?)", phones().hash(s.phone()), s.id(), state,
                "sms_keyword", s.phone().substring(s.phone().length() - 2));
    }

    @Test void unrenderableHeadOfBacklogFailsOnceAndDoesNotBlockLaterBatches() throws Exception {
        Sup s = supplier("granted");
        String bad = queue(s, "outreach", "{}", "now() - interval '2 minutes'");
        List<String> valid = new ArrayList<>();
        for (int n = 0; n < 29; n++) valid.add(queue(s, "offer_incomplete"));

        assertThat(worker.sendDue()).isEqualTo(9);
        assertThat(status(bad)).isEqualTo("failed");
        assertThat(worker.sendDue()).isEqualTo(10);
        assertThat(worker.sendDue()).isEqualTo(10);
        assertThat(worker.sendDue()).isZero();
        assertThat(attempts(bad)).isOne();
        assertThat(gateway.sent).hasSize(valid.size());
        for (String id : valid) {
            assertThat(status(id)).isEqualTo("sent");
            assertThat(attempts(id)).isOne();
        }
    }

    @Test void aTickSendsAtMostTenDueRowsAndTheNextTickTheRest() throws Exception {
        Sup s = supplier("granted");
        List<String> ids = new ArrayList<>();
        for (int n = 0; n < 12; n++) ids.add(queue(s, "offer_incomplete"));
        assertThat(worker.sendDue()).isEqualTo(10);
        assertThat(ids.stream().filter(id -> status(id).equals("sent")).count()).isEqualTo(10);
        assertThat(ids.stream().filter(id -> status(id).equals("queued")).count()).isEqualTo(2);
        assertThat(gateway.sent).hasSize(10);
        assertThat(worker.sendDue()).isEqualTo(2);
        assertThat(ids.stream().allMatch(id -> status(id).equals("sent"))).isTrue();
        assertThat(worker.sendDue()).isZero();
        assertThat(gateway.sent).hasSize(12);
    }

    @Test void aSentRowRecordsTheProviderSidAndTheTextWentToTheSuppliersDecryptedNumber() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "outreach", OUTREACH, "now() - interval '1 minute'");
        assertThat(worker.sendDue()).isEqualTo(1);
        var sent = gateway.sent.getFirst();
        assertThat(status(id)).isEqualTo("sent");
        assertThat(jdbc.queryForObject("SELECT provider_sid FROM sms_outbox WHERE id=?", String.class, id)).isEqualTo(sent.sid());
        assertThat(sent.to()).isEqualTo(s.phone());
        assertThat(sent.body()).contains("Zephyrwick cut").contains("1.2 mi").hasSizeLessThanOrEqualTo(306).doesNotContain("{");
        assertThat(jdbc.queryForObject("SELECT lease_until IS NULL OR lease_until <= now() FROM sms_outbox WHERE id=?", Boolean.class, id)).isTrue();
        // outreach carries no {business}; optin_confirm does (sent only while consent is pending), and the worker fills it.
        Sup pending = seed("pending_confirmation");
        queue(pending, "optin_confirm");
        assertThat(worker.sendDue()).isEqualTo(1);
        assertThat(gateway.sent.get(1).body()).contains(jdbc.queryForObject("SELECT business_name FROM suppliers WHERE id=?", String.class, pending.id()));
    }

    @Test void theStatusCallbackHandedToTheGatewayIsThePublicWebhookUrlPlusTheStatusPath() throws Exception {
        Sup s = supplier("granted");
        queue(s, "offer_incomplete");
        worker.sendDue();
        assertThat(gateway.sent.getFirst().callback()).isEqualTo(BASE + "/v1/webhooks/twilio/status");
    }

    @Test void twoWorkersRunningAtOnceNeverSendOneRowTwice() throws Exception {
        Sup s = supplier("granted");
        List<String> ids = new ArrayList<>();
        for (int n = 0; n < 8; n++) ids.add(queue(s, "offer_incomplete"));
        gateway.delayMs = 40;
        var barrier = new CyclicBarrier(2);
        ExecutorService pool = Executors.newFixedThreadPool(2);
        try {
            List<Future<Integer>> runs = new ArrayList<>();
            for (int w = 0; w < 2; w++) runs.add(pool.submit(() -> { barrier.await(); return worker.sendDue(); }));
            int total = 0;
            for (Future<Integer> run : runs) total += run.get();
            assertThat(total).isEqualTo(8);
        } finally { pool.shutdownNow(); }
        assertThat(gateway.sent).hasSize(8);
        assertThat(gateway.sent.stream().map(RecordingGateway.Sent::sid).distinct().count()).isEqualTo(8);
        assertThat(jdbc.queryForObject("SELECT count(DISTINCT provider_sid) FROM sms_outbox WHERE supplier_id=? AND status='sent'", Integer.class, s.id())).isEqualTo(8);
        for (String id : ids) assertThat(status(id)).isEqualTo("sent");
    }

    @Test void aStopThatLandedAfterQueueingSuppressesAnOutreachTextAtSendTime() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "outreach", OUTREACH, "now() - interval '1 minute'");
        suppress(s, "revoked");
        jdbc.update("UPDATE suppliers SET consent_state='revoked' WHERE id=?", s.id());
        assertThat(worker.sendDue()).isZero();
        assertThat(status(id)).isEqualTo("suppressed");
        assertThat(gateway.sent).isEmpty();
    }

    @Test void aSuppressionRowAloneSuppressesEvenWhenTheSupplierRowStillSaysGranted() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_received", "{\"price\":\"$30\",\"time\":\"2:15pm\"}", "now() - interval '1 minute'");
        suppress(s, "revoked");
        worker.sendDue();
        assertThat(status(id)).isEqualTo("suppressed");
        assertThat(gateway.sent).isEmpty();
    }

    @Test void aPauseThatLandedAfterQueueingAndAnUnverifiedOrRevokedSupplierSuppressTheText() throws Exception {
        Sup paused = supplier("granted");
        String a = queue(paused, "outreach", OUTREACH, "now() - interval '1 minute'");
        jdbc.update("UPDATE suppliers SET consent_state='paused', paused_until=now() + interval '1 day' WHERE id=?", paused.id());
        Sup revoked = supplier("revoked");
        String b = queue(revoked, "outreach", OUTREACH, "now() - interval '1 minute'");
        Sup suspended = supplier("granted");
        String c = queue(suspended, "outreach", OUTREACH, "now() - interval '1 minute'");
        jdbc.update("UPDATE suppliers SET verification_status='suspended' WHERE id=?", suspended.id());
        worker.sendDue();
        assertThat(List.of(status(a), status(b), status(c))).containsOnly("suppressed");
        assertThat(gateway.sent).isEmpty();
    }

    @Test void stopConfirmPauseConfirmAndHelpStillGoToAJustSuppressedNumberButOutreachDoesNot() throws Exception {
        Sup s = supplier("granted");
        String stop = queue(s, "stop_confirm");
        String pause = queue(s, "pause_confirm", "{\"until\":\"Fri 2:15pm\"}", "now() - interval '1 minute'");
        String help = queue(s, "help", "{\"pause\":\"24h\"}", "now() - interval '1 minute'");
        String outreach = queue(s, "outreach", OUTREACH, "now() - interval '1 minute'");
        suppress(s, "revoked");
        jdbc.update("UPDATE suppliers SET consent_state='revoked' WHERE id=?", s.id());
        assertThat(worker.sendDue()).isEqualTo(3);
        assertThat(List.of(status(stop), status(pause), status(help))).containsOnly("sent");
        assertThat(status(outreach)).isEqualTo("suppressed");
        assertThat(gateway.sent).hasSize(3);
    }

    @Test void aTransientFailureRetriesWithBackoffAndAfterThreeAttemptsTheRowIsDeadLettered() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_incomplete");
        for (int n = 0; n < 3; n++) gateway.script.add(new SmsGateway.TransientFailure("503 from provider"));

        Instant before = Instant.now();
        assertThat(worker.sendDue()).isZero();
        assertThat(attempts(id)).isEqualTo(1);
        assertThat(status(id)).isEqualTo("queued");
        assertThat(jdbc.queryForObject("SELECT next_attempt_at FROM sms_outbox WHERE id=?", Timestamp.class, id).toInstant()).isAfter(before);
        assertThat(worker.sendDue()).as("not due again yet").isZero();
        assertThat(attempts(id)).isEqualTo(1);

        makeDue(id);
        worker.sendDue();
        assertThat(attempts(id)).isEqualTo(2);
        assertThat(status(id)).isEqualTo("queued");

        makeDue(id);
        worker.sendDue();
        assertThat(attempts(id)).isEqualTo(3);
        assertThat(status(id)).isEqualTo("dead_lettered");
        assertThat(jdbc.queryForObject("SELECT dead_lettered_at IS NOT NULL FROM sms_outbox WHERE id=?", Boolean.class, id)).isTrue();
        assertThat(jdbc.queryForObject("SELECT last_error FROM sms_outbox WHERE id=?", String.class, id)).isNotBlank().doesNotContain(s.phone());
        makeDue(id);
        assertThat(worker.sendDue()).as("a dead letter is never retried").isZero();
        assertThat(gateway.sent).isEmpty();
    }

    @Test void aTransientFailureFollowedBySuccessSendsTheRowOnceOnTheRetry() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_incomplete");
        gateway.script.add(new SmsGateway.TransientFailure("timeout"));
        worker.sendDue();
        makeDue(id);
        assertThat(worker.sendDue()).isEqualTo(1);
        assertThat(status(id)).isEqualTo("sent");
        assertThat(gateway.sent).hasSize(1);
    }

    @Test void aPermanentFailureIsRecordedAsFailedWithItsErrorCodeAndNeverRetried() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_incomplete");
        gateway.script.add(new SmsGateway.PermanentFailure("21211"));
        assertThat(worker.sendDue()).isZero();
        assertThat(status(id)).isEqualTo("failed");
        assertThat(jdbc.queryForObject("SELECT error_code FROM sms_outbox WHERE id=?", String.class, id)).isEqualTo("21211");
        assertThat(jdbc.queryForObject("SELECT dead_lettered_at IS NULL FROM sms_outbox WHERE id=?", Boolean.class, id)).isTrue();
        makeDue(id);
        assertThat(worker.sendDue()).isZero();
        assertThat(gateway.sent).isEmpty();
    }

    @Test void aRowThatIsNotDueYetIsSkippedUntilItsTime() throws Exception {
        Sup s = supplier("granted");
        String later = queue(s, "offer_incomplete", "{}", "now() + interval '1 hour'");
        assertThat(worker.sendDue()).isZero();
        assertThat(status(later)).isEqualTo("queued");
        makeDue(later);
        assertThat(worker.sendDue()).isEqualTo(1);
        assertThat(status(later)).isEqualTo("sent");
    }

    // ---- P3.S9 review fixes ---------------------------------------------------------------

    String lastError(String id) { return jdbc.queryForObject("SELECT last_error FROM sms_outbox WHERE id=?", String.class, id); }
    void expireLease(String id) { jdbc.update("UPDATE sms_outbox SET lease_until=now() - interval '1 second' WHERE id=?", id); }

    @Test void aFailureAfterTwilioTookTheTextIsNeverRetriedAndTheExpiredLeaseDeadLettersIt() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_incomplete");
        gateway.nextSid = "not-a-twilio-sid"; // the outbox CHECK refuses it, so recording the send fails
        assertThat(worker.sendDue()).isZero();
        assertThat(gateway.sent).hasSize(1);
        assertThat(status(id)).isEqualTo("queued");
        assertThat(jdbc.queryForObject("SELECT lease_until > now() FROM sms_outbox WHERE id=?", Boolean.class, id)).as("lease kept").isTrue();
        assertThat(worker.sendDue()).as("leased, so not retried").isZero();
        expireLease(id);
        assertThat(worker.sendDue()).isZero();
        assertThat(status(id)).isEqualTo("dead_lettered");
        assertThat(lastError(id)).isEqualTo("send outcome unknown");
        assertThat(gateway.sent).hasSize(1);
    }

    @Test void anUnknownOutcomeIsDeadLetteredAtOnceAndNeverRetried() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_incomplete");
        gateway.script.add(new SmsGateway.UnknownOutcome("read timeout"));
        assertThat(worker.sendDue()).isZero();
        assertThat(status(id)).isEqualTo("dead_lettered");
        assertThat(lastError(id)).isEqualTo("send outcome unknown");
        assertThat(attempts(id)).isEqualTo(1);
        makeDue(id);
        assertThat(worker.sendDue()).isZero();
        assertThat(gateway.sent).isEmpty();
    }

    @Test void aRejectedSupplierGetsNothingNotEvenAStopConfirm() throws Exception {
        Sup s = supplier("granted");
        jdbc.update("UPDATE suppliers SET verification_status='rejected' WHERE id=?", s.id());
        String stop = queue(s, "stop_confirm");
        String outreach = queue(s, "outreach", OUTREACH, "now() - interval '1 minute'");
        assertThat(worker.sendDue()).isZero();
        assertThat(List.of(status(stop), status(outreach))).containsOnly("suppressed");
        assertThat(gateway.sent).isEmpty();
    }

    @Test void optinConfirmGoesOnlyWhileConsentIsPendingAndTheNumberIsNotSuppressed() throws Exception {
        Sup pending = seed("pending_confirmation");
        Sup granted = supplier("granted");
        Sup stopped = seed("pending_confirmation");
        suppress(stopped, "revoked");
        String a = queue(pending, "optin_confirm"), b = queue(granted, "optin_confirm"), c = queue(stopped, "optin_confirm");
        assertThat(worker.sendDue()).isEqualTo(1);
        assertThat(status(a)).isEqualTo("sent");
        assertThat(List.of(status(b), status(c))).containsOnly("suppressed");
    }

    @Test void otherTextsNeedAVerifiedSupplierWithGrantedConsentAndAPauseThatRanOutCountsAsGranted() throws Exception {
        Sup unverified = seed("granted");
        String a = queue(unverified, "outreach", OUTREACH, "now() - interval '1 minute'");
        Sup pending = supplier("pending_confirmation");
        String b = queue(pending, "outreach", OUTREACH, "now() - interval '1 minute'");
        Sup elapsed = supplier("granted");
        jdbc.update("UPDATE suppliers SET consent_state='paused', paused_until=now() - interval '1 minute' WHERE id=?", elapsed.id());
        String c = queue(elapsed, "outreach", OUTREACH, "now() - interval '1 minute'");
        assertThat(worker.sendDue()).isEqualTo(1);
        assertThat(List.of(status(a), status(b))).containsOnly("suppressed");
        assertThat(status(c)).isEqualTo("sent");
    }

    @Test void anExemptTextGoesAtMostOncePerTemplatePerNumberIn24Hours() throws Exception {
        Sup s = supplier("granted");
        suppress(s, "revoked");
        String first = queue(s, "help", "{\"pause\":\"24h\"}", "now() - interval '2 minute'");
        String second = queue(s, "help", "{\"pause\":\"24h\"}", "now() - interval '1 minute'");
        String stop = queue(s, "stop_confirm");
        assertThat(worker.sendDue()).isEqualTo(2);
        assertThat(List.of(status(first), status(stop))).containsOnly("sent");
        assertThat(status(second)).isEqualTo("suppressed");
    }

    @Test void aDeadLetteredExemptTextAlsoCountsTowardsTheOncePer24HoursLimit() throws Exception {
        Sup s = supplier("granted");
        String first = queue(s, "help", "{\"pause\":\"24h\"}", "now() - interval '2 minute'");
        gateway.script.add(new SmsGateway.UnknownOutcome("read timeout"));
        worker.sendDue();
        assertThat(status(first)).isEqualTo("dead_lettered");
        String second = queue(s, "help", "{\"pause\":\"24h\"}", "now() - interval '1 minute'");
        assertThat(worker.sendDue()).isZero();
        assertThat(status(second)).isEqualTo("suppressed");
        assertThat(gateway.sent).isEmpty();
    }

    @Test void anUnexpectedGatewayErrorIsAnUnknownOutcomeNeverARetry() throws Exception {
        Sup s = supplier("granted");
        String id = queue(s, "offer_incomplete");
        gateway.script.add(new IllegalStateException("unexpected"));
        assertThat(worker.sendDue()).isZero();
        assertThat(status(id)).isEqualTo("dead_lettered");
        assertThat(lastError(id)).isEqualTo("send outcome unknown");
    }

    @Test void suppressedAndFailedSendsAreAuditedByRowIdAndOutcomeOnly() throws Exception {
        Sup s = supplier("granted");
        jdbc.update("UPDATE suppliers SET verification_status='suspended' WHERE id=?", s.id());
        String suppressed = queue(s, "outreach", OUTREACH, "now() - interval '1 minute'");
        Sup t = supplier("granted");
        String failed = queue(t, "offer_incomplete");
        gateway.script.add(new SmsGateway.PermanentFailure("21211"));
        worker.sendDue();
        for (var row : List.of(List.of(suppressed, "suppressed"), List.of(failed, "failed"))) {
            var audit = jdbc.queryForMap("SELECT actor_id, resource, reason FROM audit_events WHERE resource_id=?", row.get(0));
            assertThat(audit.get("actor_id")).isEqualTo("system");
            assertThat(audit.get("resource")).isEqualTo("sms_message");
            assertThat(audit.get("reason")).isEqualTo(row.get(1));
        }
    }

    @Test void fiveTransientFailuresInARowEndTheTickAndTheRowsNotReachedStayQueuedUntouched() throws Exception {
        Sup s = supplier("granted");
        List<String> ids = new ArrayList<>();
        for (int n = 0; n < 7; n++) ids.add(queue(s, "offer_incomplete", "{}", "now() - interval '" + (10 - n) + " minute'"));
        for (int n = 0; n < 5; n++) gateway.script.add(new SmsGateway.TransientFailure("connect refused"));
        assertThat(worker.sendDue()).isZero();
        for (String id : ids.subList(0, 5)) assertThat(attempts(id)).isEqualTo(1);
        for (String id : ids.subList(5, 7)) {
            assertThat(attempts(id)).isZero();
            assertThat(status(id)).isEqualTo("queued");
            assertThat(jdbc.queryForObject("SELECT lease_until IS NULL FROM sms_outbox WHERE id=?", Boolean.class, id)).isTrue();
        }
        assertThat(gateway.sent).isEmpty();
        assertThat(worker.sendDue()).as("the two not reached go on the next tick").isEqualTo(2);
    }

    @Test void aSceneOfSendsRetriesAndFailuresLeavesNoPhoneBusinessNameOrBodyInTheLog(CapturedOutput output) throws Exception {
        String logger = "app.plug";
        var logging = LoggingSystem.get(getClass().getClassLoader());
        var previous = logging.getLoggerConfiguration(logger).getConfiguredLevel();
        logging.setLogLevel(logger, LogLevel.DEBUG);
        try {
            Sup s = supplier("granted");
            String business = jdbc.queryForObject("SELECT business_name FROM suppliers WHERE id=?", String.class, s.id());
            queue(s, "outreach", OUTREACH, "now() - interval '1 minute'");
            queue(s, "offer_incomplete");
            queue(s, "offer_incomplete");
            gateway.script.add(new SmsGateway.TransientFailure("timeout to " + s.phone()));
            gateway.script.add(new SmsGateway.PermanentFailure("21211"));
            worker.sendDue();
            worker.sendDue();
            String logged = output.getAll();
            for (String secret : List.of(s.phone(), s.phone().substring(1), s.phone().substring(2), business, "Zephyrwick",
                    "Reply YES", "Reply START to agree", "We'll text you")) {
                assertThat(logged).as("a sensitive value reached the log").doesNotContain(secret);
            }
            for (var sent : gateway.sent) assertThat(logged).doesNotContain(sent.body());
        } finally {
            logging.setLogLevel(logger, previous);
        }
    }
}
