package app.plug.request;

import app.plug.request.RequestClock;

import app.plug.supply.sms.OutboundSmsWorker;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import java.sql.Timestamp;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.logging.LogLevel;
import org.springframework.boot.logging.LoggingSystem;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S5 inbound SMS offer, decline, confirm, release, hints and late replies against signed Twilio webhooks.
@Tag("database")
@SpringBootTest(properties = {
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false", "plug.provider-inbox.enabled=true",
        "plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real", "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006", "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example",
        "plug.supplier-messaging.terms-url=plug.test/sms", "plug.supplier-messaging.support-contact=help@plug.test"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(SmsInboundOfferTest.ClockConfig.class)
@ExtendWith(OutputCaptureExtension.class)
class SmsInboundOfferTest extends TwilioWebhookBase {
    private static final ZoneId CHICAGO = ZoneId.of("America/Chicago");
    static final ReservationTest.MutableClock CLOCK = new ReservationTest.MutableClock();

    @TestConfiguration static class ClockConfig {
        @Bean @Primary RequestClock testRequestClock() { return new RequestClock(CLOCK); }
    }

    @Autowired OutboundSmsWorker outbound;
    @Autowired PlatformTransactionManager transactions;
    private final List<String> users = new ArrayList<>();
    private final List<String> requests = new ArrayList<>();
    private final List<String> places = new ArrayList<>();
    private Instant now;
    private Instant slotInstant;
    private String slotInput;
    private Instant neededBy;

    @BeforeEach void resetClockAndParkOtherQueuedRows() {
        now = Instant.now();
        CLOCK.now = now;
        ZonedDateTime slot = now.atZone(CHICAGO).plusHours(1).truncatedTo(ChronoUnit.MINUTES);
        slotInstant = slot.toInstant();
        slotInput = DateTimeFormatter.ofPattern("h:mma", Locale.US).format(slot).toLowerCase(Locale.US);
        neededBy = now.plus(Duration.ofHours(4));
        jdbc.update("UPDATE sms_outbox SET next_attempt_at=now() + interval '100 years' WHERE status='queued'");
    }

    @AfterEach void cleanRequestsAndUsers() {
        for (String req : requests) jdbc.update("DELETE FROM requests WHERE id=?", req);
        for (String user : users) {
            jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
            jdbc.update("DELETE FROM users WHERE id=?", user);
        }
        for (String plc : places) {
            jdbc.update("UPDATE suppliers SET place_id=NULL WHERE place_id=?", plc);
            jdbc.update("DELETE FROM places WHERE id=?", plc);
        }
    }

    Sup verifiedSupplier() throws Exception {
        Sup s = seed("granted");
        String plc = "plc_" + UUID.randomUUID();
        places.add(plc);
        jdbc.update("INSERT INTO places(id,name,address,category,location,is_seed) VALUES(?,?,?,'barber',"
                + "ST_SetSRID(ST_MakePoint(-101.0,44.0),4326)::geography,FALSE)", plc, "Shop " + s.id().substring(4, 10), "100 Main St");
        jdbc.update("UPDATE suppliers SET verification_status='verified', place_id=?, skill_tags=ARRAY['barber'],"
                + " service_radius_m=10000, time_zone='America/Chicago' WHERE id=?", plc, s.id());
        return s;
    }

    JsonNode asker() throws Exception {
        JsonNode session = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/auth/guest")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"consent_version\":\"2026-12-29\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        users.add(session.at("/account/user_id").asText());
        jdbc.update("UPDATE users SET account_type='phone' WHERE id=?", session.at("/account/user_id").asText());
        session = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/auth/refresh")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"refresh_token\":\"" + session.path("refresh_token").asText() + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        return session;
    }

    String createRequestWithSmsMatch(JsonNode asker, Sup s, Integer budgetCents, Instant windowEnd) {
        String reqId = "req_" + UUID.randomUUID();
        requests.add(reqId);
        jdbc.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at)"
                + " VALUES(?,?,?,'awaiting_responses',?,?,?)",
                reqId, asker.at("/account/user_id").asText(), "Barber haircut",
                Timestamp.from(now), Timestamp.from(now), Timestamp.from(now.plus(Duration.ofHours(6))));
        jdbc.update("INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,"
                + "budget_cents,currency,needed_by,max_distance_m,latitude,longitude,precision)"
                + " VALUES(?,'barber','Barber',ARRAY['barber'],FALSE,?,'USD',?,5000,44.004,-101.0,'coarse')",
                reqId, budgetCents, windowEnd == null ? null : Timestamp.from(windowEnd));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,supplier_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'sms',?,445,50.00,?,1)",
                "mat_" + UUID.randomUUID(), reqId, s.id(), Timestamp.from(now));
        return reqId;
    }

    int parseCount(Sup s, String parseResult) {
        return jdbc.queryForObject("SELECT count(*) FROM sms_inbound_log WHERE supplier_id=? AND parse_result=?",
                Integer.class, s.id(), parseResult);
    }

    JsonNode listOffers(JsonNode asker, String reqId) throws Exception {
        var res = mvc.perform(MockMvcRequestBuilders.get("/v1/requests/" + reqId + "/offers")
                        .header("Authorization", "Bearer " + asker.get("access_token").asText()))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        JsonNode json = mapper.readTree(res);
        ContractSchemas.validate("OfferList", json);
        return json;
    }

    JsonNode selectOffer(JsonNode asker, String reqId, String offerId) throws Exception {
        var res = mvc.perform(MockMvcRequestBuilders.post("/v1/requests/" + reqId + "/select")
                        .header("Authorization", "Bearer " + asker.get("access_token").asText())
                        .header("Idempotency-Key", "sel-" + UUID.randomUUID())
                        .contentType(MediaType.APPLICATION_JSON).content("{\"offer_id\":\"" + offerId + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        JsonNode json = mapper.readTree(res);
        ContractSchemas.validate("RequestResource", json);
        return json;
    }

    @Test void smsOfferCreatesValidatedSmsOfferAndDuplicateWebhookProducesOnlyOne() throws Exception {
        Sup s = verifiedSupplier();
        JsonNode a = asker();
        String reqId = createRequestWithSmsMatch(a, s, 4500, neededBy);
        var form = inboundForm(newSid(), s.phone(), "YES 30 " + slotInput);
        emptyTwiml(signed(INBOUND, form));
        // Duplicate delivery of the exact same MessageSid must not create a second offer.
        emptyTwiml(signed(INBOUND, form));

        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=?", Integer.class, reqId)).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, reqId)).isEqualTo("ranked");
        assertThat(outbox(s, "offer_received", "queued")).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM sms_inbound_log WHERE request_id=? AND parse_result='offer'", Integer.class, reqId))
                .isEqualTo(1);
        assertThat(parseCount(s, "duplicate")).isEqualTo(1);

        JsonNode offers = listOffers(a, reqId);
        assertThat(offers.get("offers")).hasSize(1);
        JsonNode offer = offers.get("offers").get(0);
        assertThat(offer.path("source").asText()).isEqualTo("sms");
        assertThat(offer.path("truth_label").asText()).isEqualTo("confirmed");
        assertThat(offer.path("price_cents").asInt()).isEqualTo(3000);
        assertThat(offer.path("distance_m").asInt()).isEqualTo(445);
        assertThat(offer.path("place").path("distance_m").asInt()).isEqualTo(445);
        assertThat(offer.has("note")).isFalse();
        assertThat(offer.path("provider_score").path("state").asText()).isEqualTo("new");
        assertThat(Instant.parse(offer.path("available_at").asText())).isEqualTo(slotInstant);
        assertThat(Instant.parse(offer.path("expires_at").asText())).isEqualTo(slotInstant.plus(Duration.ofMinutes(15)));
        // OutboundSmsWorker renders the queued offer_received reply cleanly under GSM-7.
        assertThat(outbound.sendDue()).isEqualTo(1);
        assertThat(outbox(s, "offer_received", "sent")).isEqualTo(1);
    }

    @Test void malformedAndOutOfBoundsRepliesSendOneHintNoOfferNoPenaltyAndStillAcceptValidOffer() throws Exception {
        Sup s = verifiedSupplier();
        JsonNode a = asker();
        String reqId = createRequestWithSmsMatch(a, s, 4500, neededBy);

        emptyTwiml(inbound(s.phone(), "YES"));
        assertThat(parseCount(s, "incomplete")).isEqualTo(1);
        assertThat(outbox(s, "offer_incomplete", "queued")).isEqualTo(1);
        emptyTwiml(inbound(s.phone(), "YES 30 NOW")); // starts within 10 minutes, so nobody could choose it
        assertThat(parseCount(s, "outside_window")).isEqualTo(1);
        emptyTwiml(inbound(s.phone(), "maybe later?")); // second failure -> silent (1 hint per context)
        assertThat(parseCount(s, "unparseable")).isEqualTo(1);
        assertThat(outboxAll(s)).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=?", Integer.class, reqId)).isZero();
        assertThat(jdbc.queryForObject("SELECT replied_at FROM request_matches WHERE request_id=? AND supplier_id=?",
                Timestamp.class, reqId, s.id())).isNull();

        // A supplier may counter the $45 budget after correcting an incomplete reply.
        emptyTwiml(inbound(s.phone(), "YES 12500.01 " + slotInput));
        assertThat(listOffers(a, reqId).at("/offers/0/price_cents").asInt()).isEqualTo(1250001);
        assertThat(parseCount(s, "offer")).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=?", Integer.class, reqId)).isEqualTo(1);
        assertThat(outbound.sendDue()).isEqualTo(2);
    }

    @Test void declineMarksRepliedWithoutOfferOrReply() throws Exception {
        Sup s = verifiedSupplier();
        JsonNode a = asker();
        String reqId = createRequestWithSmsMatch(a, s, 4500, neededBy);

        emptyTwiml(inbound(s.phone(), "No, busy today"));
        assertThat(parseCount(s, "decline")).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=?", Integer.class, reqId)).isZero();
        assertThat(jdbc.queryForObject("SELECT declined_at IS NOT NULL AND replied_at = declined_at FROM request_matches"
                + " WHERE request_id=? AND supplier_id=?", Boolean.class, reqId, s.id())).isTrue();
        assertThat(outboxAll(s)).isZero();
    }

    /// Queuing a text takes KEY SHARE on the supplier. Blocking it while waiting for a request can deadlock.
    @Test void inboundWaitingForRequestDoesNotBlockTextsToTheSupplier() throws Exception {
        Sup s = verifiedSupplier();
        String reqId = createRequestWithSmsMatch(asker(), s, 4500, neededBy);
        var form = inboundForm(newSid(), s.phone(), "No, busy today");
        try (var pool = java.util.concurrent.Executors.newSingleThreadExecutor()) {
            var call = new TransactionTemplate(transactions).execute(held -> {
                jdbc.queryForList("SELECT id FROM requests WHERE id=? FOR UPDATE", reqId);
                var sent = pool.submit(() -> {
                    emptyTwiml(signed(INBOUND, form));
                    return null;
                });
                org.awaitility.Awaitility.await().atMost(Duration.ofSeconds(10)).until(() -> jdbc.queryForObject(
                        "SELECT count(DISTINCT pid) FROM pg_locks WHERE NOT granted"
                        + " AND pid IN (SELECT pid FROM pg_stat_activity WHERE datname=current_database())", Integer.class) == 1);
                String lock = "SELECT id FROM suppliers WHERE id=? FOR ";
                assertThat(jdbc.queryForList(lock + "NO KEY UPDATE SKIP LOCKED", s.id())).as("a writer waits").isEmpty();
                assertThat(jdbc.queryForList(lock + "KEY SHARE SKIP LOCKED", s.id())).as("a foreign key check passes").hasSize(1);
                return sent;
            });
            assertThat(call).succeedsWithin(Duration.ofSeconds(10));
        }
        assertThat(parseCount(s, "decline")).isEqualTo(1);
    }

    @Test void reservationConfirmAndReleaseHandleBookingRefAndWrongRefHints() throws Exception {
        Sup s = verifiedSupplier();
        JsonNode a = asker();
        String reqId = createRequestWithSmsMatch(a, s, 4500, neededBy);
        int revBeforeOffer = jdbc.queryForObject("SELECT revision FROM requests WHERE id=?", Integer.class, reqId);
        emptyTwiml(inbound(s.phone(), "YES 30 " + slotInput));
        assertThat(jdbc.queryForObject("SELECT revision FROM requests WHERE id=?", Integer.class, reqId))
                .isEqualTo(revBeforeOffer + 1);
        String offerId = listOffers(a, reqId).get("offers").get(0).path("offer_id").asText();

        JsonNode selected = selectOffer(a, reqId, offerId);
        String ref = selected.at("/reservation/booking_ref").asText();
        assertThat(selected.at("/reservation/status").asText()).isEqualTo("pending");
        int revBeforeConfirm = jdbc.queryForObject("SELECT revision FROM requests WHERE id=?", Integer.class, reqId);

        // Wrong booking ref gets one unparseable hint and leaves reservation pending.
        emptyTwiml(inbound(s.phone(), "CONFIRM ZZZZ"));
        assertThat(parseCount(s, "unparseable")).isEqualTo(1);
        assertThat(outbox(s, "unparseable", "queued")).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, reqId)).isEqualTo("user_selected");

        // Correct confirmation books it and queues booked reply.
        emptyTwiml(inbound(s.phone(), "confirm " + ref.toLowerCase()));
        assertThat(parseCount(s, "confirm")).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, reqId)).isEqualTo("confirmed");
        assertThat(jdbc.queryForObject("SELECT revision FROM requests WHERE id=?", Integer.class, reqId))
                .isEqualTo(revBeforeConfirm + 1);
        assertThat(jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=?", String.class, reqId))
                .isEqualTo("confirmed");
        assertThat(outbox(s, "booked", "queued")).isEqualTo(1);
        assertThat(outbound.sendDue()).isEqualTo(4); // offer_received + reservation_request + unparseable + booked

        // Second request: supplier releases pending reservation -> request expires as not_confirmed.
        Sup s2 = verifiedSupplier();
        String req2 = createRequestWithSmsMatch(a, s2, 4500, neededBy);
        emptyTwiml(inbound(s2.phone(), "YES 30 " + slotInput));
        String offer2 = listOffers(a, req2).get("offers").get(0).path("offer_id").asText();
        String ref2 = selectOffer(a, req2, offer2).at("/reservation/booking_ref").asText();
        int revBeforeRelease = jdbc.queryForObject("SELECT revision FROM requests WHERE id=?", Integer.class, req2);

        emptyTwiml(inbound(s2.phone(), "RELEASE " + ref2));
        assertThat(parseCount(s2, "release")).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, req2)).isEqualTo("expired");
        assertThat(jdbc.queryForObject("SELECT revision FROM requests WHERE id=?", Integer.class, req2))
                .isEqualTo(revBeforeRelease + 1);
        assertThat(jdbc.queryForObject("SELECT no_result_reason FROM requests WHERE id=?", String.class, req2)).isEqualTo("not_confirmed");
        assertThat(outbox(s2, "released", "queued")).isEqualTo(1);
        assertThat(outbound.sendDue()).isEqualTo(3); // offer_received + reservation_request + released
    }

    @Test void smsConfirmRejectsPastStartAndOverlappingConfirmedBookings() throws Exception {
        Sup s = verifiedSupplier();
        JsonNode a = asker();
        String req1 = createRequestWithSmsMatch(a, s, 4500, neededBy);
        emptyTwiml(inbound(s.phone(), "YES 30 " + slotInput));
        String offer1 = listOffers(a, req1).get("offers").get(0).path("offer_id").asText();
        String ref1 = selectOffer(a, req1, offer1).at("/reservation/booking_ref").asText();
        emptyTwiml(inbound(s.phone(), "CONFIRM " + ref1));
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, req1)).isEqualTo("confirmed");

        // Overlapping request for the same supplier (30 minutes after the first confirmed slot).
        String req2 = createRequestWithSmsMatch(a, s, 4500, neededBy);
        ZonedDateTime overlapSlot = slotInstant.atZone(CHICAGO).plusMinutes(30);
        String overlapInput = DateTimeFormatter.ofPattern("h:mma", Locale.US).format(overlapSlot).toLowerCase(Locale.US);
        emptyTwiml(inbound(s.phone(), "YES 30 " + overlapInput));
        String offer2 = listOffers(a, req2).get("offers").get(0).path("offer_id").asText();
        String ref2 = selectOffer(a, req2, offer2).at("/reservation/booking_ref").asText();
        emptyTwiml(inbound(s.phone(), "CONFIRM " + ref2));
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, req2)).isEqualTo("user_selected");
        assertThat(jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=?", String.class, req2))
                .isEqualTo("pending");
        assertThat(outbox(s, "booked", "queued")).isEqualTo(1);

        // Past-start offer for a different supplier must not be confirmed.
        Sup s2 = verifiedSupplier();
        String req3 = createRequestWithSmsMatch(a, s2, 4500, neededBy);
        emptyTwiml(inbound(s2.phone(), "YES 30 " + slotInput));
        String offer3 = listOffers(a, req3).get("offers").get(0).path("offer_id").asText();
        // Select before the start, then simulate time passing while confirmation is pending.
        String ref3 = selectOffer(a, req3, offer3).at("/reservation/booking_ref").asText();
        // SmsWebhookService uses the system clock (SupplierConfiguration), so move available_at before Instant.now().
        Instant pastSlot = Instant.now().minus(Duration.ofMinutes(1));
        jdbc.update("UPDATE request_offers SET observed_at=?, available_at=?, expires_at=? WHERE id=?",
                Timestamp.from(pastSlot.minus(Duration.ofMinutes(5))), Timestamp.from(pastSlot),
                Timestamp.from(now.plus(Duration.ofMinutes(30))), offer3);
        emptyTwiml(inbound(s2.phone(), "CONFIRM " + ref3));
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, req3)).isEqualTo("user_selected");
        assertThat(jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=?", String.class, req3))
                .isEqualTo("pending");
        assertThat(outbox(s2, "booked", "queued")).isZero();
    }

    @Test void smsOffersSaveAndCheckTheDefaultLengthOfTheSkill() throws Exception {
        Sup s = verifiedSupplier();
        JsonNode a = asker();
        String later = DateTimeFormatter.ofPattern("h:mma", Locale.US)
                .format(slotInstant.atZone(CHICAGO).plusMinutes(90)).toLowerCase(Locale.US);
        String haircut = createRequestWithSmsMatch(a, s, 4500, neededBy);
        emptyTwiml(inbound(s.phone(), "YES 30 " + later));
        String haircutOffer = listOffers(a, haircut).at("/offers/0/offer_id").asText();
        emptyTwiml(inbound(s.phone(), "CONFIRM " + selectOffer(a, haircut, haircutOffer).at("/reservation/booking_ref").asText()));
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, haircut)).isEqualTo("confirmed");

        // A handyman job defaults to two hours, so one starting 90 minutes earlier runs into the haircut.
        String handyman = createRequestWithSmsMatch(a, s, 4500, neededBy);
        jdbc.update("UPDATE request_constraints SET skill_tags=ARRAY['handyman'] WHERE request_id=?", handyman);
        emptyTwiml(inbound(s.phone(), "YES 30 " + slotInput));
        assertThat(jdbc.queryForObject("SELECT estimated_duration_m FROM request_offers WHERE request_id=?", Integer.class, handyman))
                .isEqualTo(120);
        String handymanOffer = listOffers(a, handyman).at("/offers/0/offer_id").asText();
        emptyTwiml(inbound(s.phone(), "CONFIRM " + selectOffer(a, handyman, handymanOffer).at("/reservation/booking_ref").asText()));
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, handyman)).isEqualTo("user_selected");
    }

    @Test void stopClosesOpenContextAndLateReplyQueuesRequestClosedOnceWithoutPiiInLogs(CapturedOutput output) throws Exception {
        String logger = "app.plug";
        var logging = LoggingSystem.get(getClass().getClassLoader());
        var previous = logging.getLoggerConfiguration(logger).getConfiguredLevel();
        logging.setLogLevel(logger, LogLevel.DEBUG);
        try {
            Sup s = verifiedSupplier();
            JsonNode a = asker();
            String reqId = createRequestWithSmsMatch(a, s, 4500, neededBy);

            // STOP closes the open outreach match.
            emptyTwiml(inbound(s.phone(), "STOP"));
            assertThat(jdbc.queryForObject("SELECT context_closed_at IS NOT NULL FROM request_matches WHERE request_id=? AND supplier_id=?",
                    Boolean.class, reqId, s.id())).isTrue();

            // A reply after closing creates no offer and queues request_closed at most once.
            emptyTwiml(inbound(s.phone(), "YES 30 " + slotInput));
            assertThat(parseCount(s, "no_open_context")).isEqualTo(1);
            assertThat(jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=?", Integer.class, reqId)).isZero();
            assertThat(outbox(s, "request_closed", "queued")).isEqualTo(1);
            emptyTwiml(inbound(s.phone(), "YES 30 " + slotInput));
            assertThat(outbox(s, "request_closed", "queued")).isEqualTo(1);

            String logs = output.getAll();
            assertThat(logs).doesNotContain(s.phone()).doesNotContain(s.phone().substring(2)).doesNotContain("YES 30 " + slotInput);
        } finally {
            logging.setLogLevel(logger, previous);
        }
    }
}
