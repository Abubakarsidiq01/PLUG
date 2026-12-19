package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import java.util.Map;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.boot.logging.LogLevel;
import org.springframework.boot.logging.LoggingSystem;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.test.context.ActiveProfiles;

/// P3.S3 Twilio inbound webhook (contract 0.7.7 twilioInbound, grammar.v1 steps 1 to 5). The signature
/// is the only authentication and is checked first; a MessageSid is claimed once; STOP, PAUSE and START
/// change consent at once; PLUG queues a reply only where cases.v1 says reply_by is plug.
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real",
        "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006",
        "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@ExtendWith(OutputCaptureExtension.class)
class TwilioWebhookTest extends TwilioWebhookBase {

    // ---- 1. signature --------------------------------------------------------------------

    @Test void aMissingOrWrongSignatureIs403ForbiddenAndNothingIsStoredOrChanged() throws Exception {
        Sup s = seed("granted");
        int logs = logRows();
        String sid = newSid();
        Map<String, String> form = inboundForm(sid, s.phone(), "STOP");
        forbidden(post(INBOUND, form, null, null));
        forbidden(post(INBOUND, form, sign("some-other-token", BASE + INBOUND, form), null));
        forbidden(post(INBOUND, form, "not-base64-at-all", null));
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(suppression(s.phone())).isEmpty();
        assertThat(claims(sid)).isZero();
        assertThat(logRows()).isEqualTo(logs);
    }

    @Test void aSignatureOverTheHostHeaderInsteadOfTheConfiguredUrlIs403ButTheConfiguredUrlWorksWhateverTheHostHeaderSays() throws Exception {
        Sup s = seed("granted");
        Map<String, String> form = inboundForm(newSid(), s.phone(), "STOP");
        forbidden(post(INBOUND, form, sign(TOKEN, "https://attacker.example" + INBOUND, form), "attacker.example"));
        assertThat(consent(s)).isEqualTo("granted");
        emptyTwiml(post(INBOUND, form, validSignature(INBOUND, form), "attacker.example"));
        assertThat(consent(s)).isEqualTo("revoked");
    }

    @Test void aSignatureOverAChangedFormValueIs403() throws Exception {
        Sup s = seed("granted");
        Map<String, String> form = inboundForm(newSid(), s.phone(), "HELP");
        String signature = validSignature(INBOUND, form);
        form.put("Body", "STOP");
        forbidden(post(INBOUND, form, signature, null));
        assertThat(consent(s)).isEqualTo("granted");
    }

    // ---- 2. STOP -------------------------------------------------------------------------

    @Test void stopFromAGrantedSupplierRevokesConsentSuppressesTheNumberAndTheQueuedTextsAndAnswersEmptyTwiml() throws Exception {
        Sup s = seed("granted");
        queueRow(s, "optin_confirm", "queued", null);
        queueRow(s, "help", "queued", null);
        emptyTwiml(inbound(s.phone(), "STOP"));
        assertThat(consent(s)).isEqualTo("revoked");
        assertThat(lastEvent(s)).containsEntry("state", "revoked").containsEntry("source", "sms_keyword").containsEntry("version", VERSION);
        var rows = suppression(s.phone());
        assertThat(rows).hasSize(1);
        assertThat(rows.getFirst()).containsEntry("supplier_id", s.id()).containsEntry("state", "revoked")
                .containsEntry("source", "sms_keyword").containsEntry("phone_last2", s.phone().substring(s.phone().length() - 2));
        assertThat(outbox(s, "optin_confirm", "suppressed")).isEqualTo(1);
        assertThat(outbox(s, "help", "suppressed")).isEqualTo(1);
        assertThat(outbox(s, "optin_confirm", "queued") + outbox(s, "help", "queued")).isZero();
        assertThat(lastParse()).isEqualTo("stop");
    }

    @Test void anExactStopKeywordQueuesNoStopConfirmBecauseTwilioReplies() throws Exception {
        for (String keyword : new String[] {"STOP", "stop", "Stop.", "UNSUBSCRIBE", "cancel", "END", "quit", "STOPALL", "optout", "revoke"}) {
            Sup s = seed("granted");
            emptyTwiml(inbound(s.phone(), keyword));
            assertThat(consent(s)).as(keyword).isEqualTo("revoked");
            assertThat(outboxAll(s)).as(keyword + " queued something").isZero();
        }
    }

    @Test void stopInsideASentenceRevokesAndQueuesOneStopConfirmBecausePlugMustReply() throws Exception {
        for (String text : new String[] {"please stop texting me", "opt out", "YES 30 2pm STOP"}) {
            Sup s = seed("granted");
            emptyTwiml(inbound(s.phone(), text));
            assertThat(consent(s)).as(text).isEqualTo("revoked");
            assertThat(outbox(s, "stop_confirm", "queued")).as(text).isEqualTo(1);
            assertThat(outboxAll(s)).as(text).isEqualTo(1);
        }
    }

    @Test void stopFromAnUnknownNumberAddsASuppressionRowWithNoSupplierAndQueuesNothing() throws Exception {
        String phone = track(newPhone());
        emptyTwiml(inbound(phone, "STOP"));
        var rows = suppression(phone);
        assertThat(rows).hasSize(1);
        assertThat(rows.getFirst().get("supplier_id")).isNull();
        assertThat(rows.getFirst()).containsEntry("state", "revoked").containsEntry("source", "sms_keyword");
        assertThat(lastParse()).isEqualTo("stop");
    }

    // ---- 3. START ------------------------------------------------------------------------

    @Test void startFromARevokedSupplierGrantsConsentAgainRemovesTheSuppressionAndQueuesNothing() throws Exception {
        Sup s = seed("granted");
        emptyTwiml(inbound(s.phone(), "STOP"));
        assertThat(suppression(s.phone())).hasSize(1);
        emptyTwiml(inbound(s.phone(), "START"));
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(lastEvent(s)).containsEntry("state", "granted").containsEntry("source", "sms_keyword").containsEntry("version", VERSION);
        assertThat(suppression(s.phone())).isEmpty();
        assertThat(outboxAll(s)).isZero();
        assertThat(lastParse()).isEqualTo("start");
        emptyTwiml(inbound(s.phone(), "unstop"));
        assertThat(consent(s)).isEqualTo("granted");
    }

    @Test void startFromAnUnknownNumberChangesNothing() throws Exception {
        String phone = track(newPhone());
        emptyTwiml(inbound(phone, "START"));
        assertThat(suppression(phone)).isEmpty();
        assertThat(lastParse()).isEqualTo("start");
    }

    // ---- 4. PAUSE ------------------------------------------------------------------------

    @Test void pauseFromAGrantedSupplierPausesForTwentyFourHoursSuppressesQueuedTextsAndQueuesOnePauseConfirm() throws Exception {
        Sup s = seed("granted");
        queueRow(s, "optin_confirm", "queued", null);
        emptyTwiml(inbound(s.phone(), "PAUSE"));
        assertThat(consent(s)).isEqualTo("paused");
        assertThat(lastEvent(s)).containsEntry("state", "paused").containsEntry("source", "sms_keyword");
        long minutes = jdbc.queryForObject("SELECT (extract(epoch FROM (paused_until - now())) / 60)::bigint FROM suppliers WHERE id=?", Long.class, s.id());
        assertThat(minutes).isBetween(24L * 60 - 2, 24L * 60);
        assertThat(outbox(s, "optin_confirm", "suppressed")).isEqualTo(1);
        assertThat(outbox(s, "pause_confirm", "queued")).isEqualTo(1);
        assertThat(suppression(s.phone()).getFirst()).containsEntry("state", "paused").containsEntry("source", "sms_keyword");
        assertThat(lastParse()).isEqualTo("pause");
    }

    @Test void pauseFromAPendingRevokedOrPausedSupplierOrAnUnknownNumberChangesNothingAndQueuesNothing() throws Exception {
        for (String state : new String[] {"pending_confirmation", "revoked", "paused"}) {
            Sup s = seed(state);
            int events = events(s);
            emptyTwiml(inbound(s.phone(), "PAUSE"));
            assertThat(consent(s)).as(state).isEqualTo(state);
            assertThat(events(s)).as(state).isEqualTo(events);
            assertThat(outboxAll(s)).as(state).isZero();
            assertThat(lastParse()).as(state).isEqualTo("pause");
        }
        String phone = track(newPhone());
        emptyTwiml(inbound(phone, "pause please"));
        assertThat(suppression(phone)).isEmpty();
        assertThat(lastParse()).isEqualTo("pause");
    }

    // ---- 5. HELP -------------------------------------------------------------------------

    @Test void bareHelpQueuesNothingBecauseTwilioRepliesButHelpMeQueuesOneHelpText() throws Exception {
        Sup s = seed("granted");
        emptyTwiml(inbound(s.phone(), "HELP"));
        emptyTwiml(inbound(s.phone(), "info"));
        assertThat(outboxAll(s)).isZero();
        assertThat(lastParse()).isEqualTo("help");
        emptyTwiml(inbound(s.phone(), "help me"));
        assertThat(outbox(s, "help", "queued")).isEqualTo(1);
        assertThat(consent(s)).isEqualTo("granted");
    }

    // ---- 6. everything else --------------------------------------------------------------

    @Test void anOfferShapedReplyIsRecordedAsNoOpenContextUntilP3S5AndChangesNothing() throws Exception {
        Sup s = seed("granted");
        int events = events(s);
        emptyTwiml(inbound(s.phone(), "YES 30 2:15pm"));
        assertThat(lastParse()).isEqualTo("no_open_context");
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(events(s)).isEqualTo(events);
        assertThat(outboxAll(s)).isZero();
    }

    @Test void anEmptyBodyIsRecordedAsUnparseableAndChangesNothing() throws Exception {
        Sup s = seed("granted");
        emptyTwiml(inbound(s.phone(), ""));
        assertThat(lastParse()).isEqualTo("unparseable");
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(outboxAll(s)).isZero();
    }

    @Test void everyRecordedParseResultIsADeclaredInboundParseResultValue() throws Exception {
        Sup s = seed("granted");
        for (String text : new String[] {"STOP", "START", "PAUSE", "HELP", "hello there", ""}) {
            emptyTwiml(inbound(s.phone(), text));
            assertThat(java.util.List.of("offer", "decline", "confirm", "release", "stop", "start", "pause", "help", "incomplete",
                    "over_budget", "outside_window", "unparseable", "no_open_context", "duplicate")).contains(lastParse());
        }
    }

    // ---- 7. replay -----------------------------------------------------------------------

    @Test void theSameMessageSidTwiceChangesNothingTheSecondTimeAndIsLoggedAsDuplicate() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        emptyTwiml(signed(INBOUND, inboundForm(sid, s.phone(), "STOP")));
        assertThat(claims(sid)).isEqualTo(1);
        int logs = logRows(), events = events(s);
        // Same sid, different words: a replay must not be applied as the new text.
        emptyTwiml(signed(INBOUND, inboundForm(sid, s.phone(), "START")));
        assertThat(consent(s)).isEqualTo("revoked");
        assertThat(events(s)).isEqualTo(events);
        assertThat(suppression(s.phone())).hasSize(1);
        assertThat(claims(sid)).isEqualTo(1);
        assertThat(logRows()).isEqualTo(logs + 1);
        assertThat(lastParse()).isEqualTo("duplicate");
    }

    @Test void aReplayedStopQueuesNoSecondStopConfirm() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        emptyTwiml(signed(INBOUND, inboundForm(sid, s.phone(), "please stop texting me")));
        emptyTwiml(signed(INBOUND, inboundForm(sid, s.phone(), "please stop texting me")));
        assertThat(outbox(s, "stop_confirm", "queued")).isEqualTo(1);
    }

    @Test void twoConcurrentDeliveriesOfOneMessageSidMakeExactlyOneStateChange() throws Exception {
        Sup s = seed("granted");
        int events = events(s), logs = logRows();
        String sid = newSid();
        var form = inboundForm(sid, s.phone(), "please stop texting me");
        var start = new java.util.concurrent.CountDownLatch(1);
        var pool = java.util.concurrent.Executors.newFixedThreadPool(2);
        try {
            var calls = new java.util.ArrayList<java.util.concurrent.Future<?>>();
            for (int n = 0; n < 2; n++) calls.add(pool.submit(() -> { start.await(); emptyTwiml(signed(INBOUND, form)); return null; }));
            start.countDown();
            for (var call : calls) call.get();
        } finally {
            pool.shutdown();
        }
        assertThat(consent(s)).isEqualTo("revoked");
        assertThat(events(s)).isEqualTo(events + 1);
        assertThat(outbox(s, "stop_confirm", "queued")).isEqualTo(1);
        assertThat(claims(sid)).isEqualTo(1);
        assertThat(logRows()).isEqualTo(logs + 2);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM sms_inbound_log WHERE parse_result='duplicate' AND created_at >= now() - interval '1 minute'",
                Integer.class)).isPositive();
    }

    // Launch only against a new isolated PostGIS instance. Delivery stays on the simulator.
    @Test
    @org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable(named = "PLUG_LOCAL_WEBHOOK_DRILL", matches = "YES")
    void oneMinuteOfConcurrentRetriesClaimsEveryMessageOnce() throws Exception {
        int concurrency = 100;
        long started = System.nanoTime();
        int rounds = 0;
        try (var pool = java.util.concurrent.Executors.newFixedThreadPool(concurrency)) {
            do {
                long tick = System.nanoTime();
                var supplier = seed("granted");
                int before = events(supplier);
                String sid = newSid();
                boolean carrierReplies = rounds % 2 == 0;
                var form = inboundForm(sid, supplier.phone(), carrierReplies ? "STOP" : "please stop texting me");
                var barrier = new java.util.concurrent.CountDownLatch(1);
                var calls = new java.util.ArrayList<java.util.concurrent.Future<?>>();
                for (int n = 0; n < concurrency; n++) {
                    calls.add(pool.submit(() -> {
                        barrier.await();
                        emptyTwiml(signed(INBOUND, form));
                        return null;
                    }));
                }
                barrier.countDown();
                for (var call : calls) call.get(15, java.util.concurrent.TimeUnit.SECONDS);
                assertThat(claims(sid)).isOne();
                assertThat(consent(supplier)).isEqualTo("revoked");
                assertThat(events(supplier)).isEqualTo(before + 1);
                assertThat(outbox(supplier, "stop_confirm", "queued")).isEqualTo(carrierReplies ? 0 : 1);
                rounds++;
                long remaining = 1_000_000_000L - (System.nanoTime() - tick);
                if (remaining > 0) java.util.concurrent.TimeUnit.NANOSECONDS.sleep(remaining);
            } while (System.nanoTime() - started < 60_000_000_000L);
        }
        assertThat(logRows()).isEqualTo(rounds * concurrency);
        System.out.printf("Webhook drill: %d deliveries, %d transitions, %d duplicates%n",
                rounds * concurrency, rounds, rounds * (concurrency - 1));
    }

    @Test void aClaimOlderThanSevenDaysIsSweptAndThatMessageSidIsProcessedAgain() throws Exception {
        Sup s = seed("granted");
        String old = newSid(), reused = newSid();
        jdbc.update("INSERT INTO sms_message_claims(message_sid,claimed_at) VALUES(?, now() - interval '8 days'), (?, now() - interval '8 days')", old, reused);
        emptyTwiml(signed(INBOUND, inboundForm(reused, s.phone(), "STOP")));
        assertThat(claims(old)).isZero();
        assertThat(claims(reused)).isEqualTo(1);
        assertThat(consent(s)).isEqualTo("revoked");
        assertThat(lastParse()).isEqualTo("stop");
    }

    @Test void aPauseThatHasRunOutIsGrantedAgainWithAPauseElapsedEventBeforeTheNewPauseIsRead() throws Exception {
        Sup s = seed("paused");
        jdbc.update("UPDATE suppliers SET paused_until=now() - interval '1 hour' WHERE id=?", s.id());
        emptyTwiml(inbound(s.phone(), "PAUSE"));
        assertThat(consent(s)).isEqualTo("paused");
        var trail = jdbc.queryForList("SELECT state, source FROM supplier_consent_events WHERE supplier_id=? ORDER BY id DESC LIMIT 2", s.id());
        assertThat(trail.get(0)).containsEntry("state", "paused").containsEntry("source", "sms_keyword");
        assertThat(trail.get(1)).containsEntry("state", "granted").containsEntry("source", "pause_elapsed");
        assertThat(outbox(s, "pause_confirm", "queued")).isEqualTo(1);
    }

    // ---- 8. signed but not for PLUG, or not a valid form ---------------------------------

    @Test void aWrongAccountSidOrAToThatIsNotPlugsNumberIs200IgnoredAndChangesNothing() throws Exception {
        Sup s = seed("granted");
        Map<String, String> wrongAccount = inboundForm(newSid(), s.phone(), "STOP");
        wrongAccount.put("AccountSid", "AC" + "2".repeat(32));
        emptyTwiml(signed(INBOUND, wrongAccount));
        Map<String, String> wrongTo = inboundForm(newSid(), s.phone(), "STOP");
        wrongTo.put("To", "+15005550099");
        emptyTwiml(signed(INBOUND, wrongTo));
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(suppression(s.phone())).isEmpty();
        assertThat(claims(wrongAccount.get("MessageSid")) + claims(wrongTo.get("MessageSid"))).isZero();
    }

    @Test void aSignedFormThatFailsTheContractIs200IgnoredAndStoresNothing() throws Exception {
        Sup s = seed("granted");
        int logs = logRows();
        Map<String, String> badSid = inboundForm("not-a-sid", s.phone(), "STOP");
        emptyTwiml(signed(INBOUND, badSid));
        Map<String, String> missing = inboundForm(newSid(), s.phone(), "STOP");
        missing.remove("From");
        emptyTwiml(signed(INBOUND, missing));
        Map<String, String> tooLong = inboundForm(newSid(), s.phone(), "x".repeat(1601));
        emptyTwiml(signed(INBOUND, tooLong));
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(suppression(s.phone())).isEmpty();
        assertThat(logRows()).isEqualTo(logs);
    }

    @Test void aSignedBodyOver16KiBIs413ValidationFailedAndChangesNothing() throws Exception {
        Sup s = seed("granted");
        Map<String, String> form = inboundForm(newSid(), s.phone(), "a".repeat(17 * 1024));
        var result = signed(INBOUND, form).andExpect(status().isPayloadTooLarge());
        JsonNode body = mapper.readTree(result.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("Error", body);
        assertThat(body.at("/error/code").asText()).isEqualTo("validation_failed");
        assertThat(consent(s)).isEqualTo("granted");
    }

    // ---- 9. the log ----------------------------------------------------------------------

    @Test void aWholeWebhookSceneLeavesNoBodyTextAndNoPhoneNumberInTheLogAtDebug(CapturedOutput output) throws Exception {
        String logger = "org.springframework.web";
        var logging = LoggingSystem.get(getClass().getClassLoader());
        var previous = logging.getLoggerConfiguration(logger).getConfiguredLevel();
        logging.setLogLevel(logger, LogLevel.DEBUG);
        try {
            Sup s = seed("granted");
            String marker = "Zephyrwick ledger crimson";
            emptyTwiml(inbound(s.phone(), marker + " please stop texting me"));
            forbidden(post(INBOUND, inboundForm(newSid(), s.phone(), marker), null, null));
            emptyTwiml(inbound(s.phone(), marker));
            String logged = output.getAll();
            for (String secret : new String[] {marker, "Zephyrwick", s.phone(), s.phone().substring(1), s.phone().substring(2),
                    FROM_NUMBER, FROM_NUMBER.substring(1), TOKEN}) {
                assertThat(logged).as("a sensitive value reached the log").doesNotContain(secret);
            }
        } finally {
            logging.setLogLevel(logger, previous);
        }
    }
}
