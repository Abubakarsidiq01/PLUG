package app.plug.request;

import app.plug.security.PlugPrincipal;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// Verified booking outcomes (V36): enrolled bookings never auto-complete after 3 hours,
/// require both parties on portal offers, expose only the caller's own response, and keep
/// disputed or unanswered bookings from inflating completed reputation counts.
@Tag("database")
@SpringBootTest(properties = {
        "plug.verified-outcomes.enabled=true",
        "plug.requests-v2.enabled=true",
        "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(BookingOutcomeTest.TimeConfiguration.class)
class BookingOutcomeTest {
    private static final Instant START = Instant.parse("2026-10-01T20:00:00Z");
    private static final MutableClock CLOCK = new MutableClock();

    static final class MutableClock extends Clock {
        volatile Instant now = START;
        @Override public ZoneId getZone() { return ZoneOffset.UTC; }
        @Override public Clock withZone(ZoneId zone) { return this; }
        @Override public Instant instant() { return now; }
    }

    @TestConfiguration static class TimeConfiguration {
        @Bean @Primary RequestClock mutableOutcomeClock() { return new RequestClock(CLOCK); }
    }

    @Autowired MockMvc mvc;
    /// Outcomes file reports, so the staff route that decides them must exist without plug.account-safety.
    @Autowired app.plug.admin.ReportModerationController reportReview;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired RequestService service;
    @Autowired PlatformTransactionManager transactions;
    private final List<String> users = new ArrayList<>();

    @BeforeEach void reset() {
        CLOCK.now = START;
        // Every call here comes from one address, so the tests would share its per-minute limit.
        jdbc.update("DELETE FROM rate_windows");
    }

    @AfterEach void cleanup() {
        new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            for (String user : users) {
                jdbc.update("DELETE FROM safety_reports WHERE reporter=?", user);
                jdbc.update("DELETE FROM request_reservations WHERE provider_id=?", user);
                jdbc.update("DELETE FROM request_offers WHERE provider_id=?", user);
                jdbc.update("DELETE FROM request_matches WHERE provider_id=?", user);
                jdbc.update("DELETE FROM provider_scores WHERE user_id=?", user);
                jdbc.update("DELETE FROM score_history WHERE provider_id=?", user);
                jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
                jdbc.update("DELETE FROM requests WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_availability WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_skills WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
                jdbc.update("DELETE FROM sessions WHERE user_id=?", user);
                jdbc.update("DELETE FROM consents WHERE user_id=?", user);
                jdbc.update("DELETE FROM users WHERE id=?", user);
            }
        });
        users.clear();
    }

    private record Caller(String id, String token) {}

    private Caller guest() throws Exception {
        var res = mvc.perform(post("/v1/auth/guest").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"consent_version\":\"2026-12-29\"}"))
                .andExpect(status().isCreated()).andReturn();
        JsonNode json = mapper.readTree(res.getResponse().getContentAsString());
        String id = json.path("account").path("user_id").asText();
        users.add(id);
        jdbc.update("UPDATE users SET account_type='phone' WHERE id=?", id);
        var ref = mvc.perform(post("/v1/auth/refresh").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"refresh_token\":\"" + json.path("refresh_token").asText() + "\"}"))
                .andExpect(status().isOk()).andReturn();
        json = mapper.readTree(ref.getResponse().getContentAsString());
        return new Caller(id, json.path("access_token").asText());
    }

    private record Booked(String requestId, String offerId, String matchId) {}

    private Booked confirmedPortalBooking(Caller customer, Caller provider) {
        jdbc.update("INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,accepting,created_at,updated_at)"
                + " VALUES(?,8000,ST_SetSRID(ST_MakePoint(-92.714,32.528),4326)::geography,'coarse','UTC',true,?,?)",
                provider.id(), Timestamp.from(START), Timestamp.from(START));
        String reqId = "req_" + UUID.randomUUID();
        String offerId = "off_" + UUID.randomUUID();
        String matchId = "mat_" + UUID.randomUUID();
        Instant slot = START.plus(Duration.ofHours(1));
        jdbc.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at)"
                + " VALUES(?,?,'Haircut','ranked',?,?,?)", reqId, customer.id(),
                Timestamp.from(START), Timestamp.from(START), Timestamp.from(START.plus(Duration.ofHours(6))));
        jdbc.update("INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,"
                + "budget_cents,currency,needed_by,max_distance_m,latitude,longitude,precision)"
                + " VALUES(?,'barber','Haircut',ARRAY['haircut'],false,3500,'USD',?,5000,32.528,-92.714,'coarse')",
                reqId, Timestamp.from(START.plus(Duration.ofHours(4))));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,wave,notified_at,replied_at)"
                + " VALUES(?,?,'app',?,500,0.9,1,?,?)", matchId, reqId, provider.id(),
                Timestamp.from(START), Timestamp.from(START));
        jdbc.update("INSERT INTO request_offers(id,request_id,provider_id,service_name,price_cents,currency,"
                + "available_at,expires_at,observed_at,truth_label,source,distance_m)"
                + " VALUES(?,?,?,'Haircut',3000,'USD',?,?,?,'confirmed','portal',500)", offerId, reqId, provider.id(),
                Timestamp.from(slot), Timestamp.from(slot.plus(Duration.ofMinutes(15))), Timestamp.from(START));
        service.select(principal(customer), reqId, "sel-" + UUID.randomUUID(), new RequestPayloads.Selection(offerId));
        service.decide(provider.id(), matchId, "confirm");
        return new Booked(reqId, offerId, matchId);
    }

    private app.plug.security.PlugPrincipal principal(Caller c) {
        return new app.plug.security.PlugPrincipal(c.id(), "ses_" + UUID.randomUUID(),
                java.util.Set.of(app.plug.security.PlugPrincipal.SCOPE_GUEST), false);
    }

    private JsonNode readOutcome(Caller caller, String reqId) throws Exception {
        var res = mvc.perform(get("/v1/requests/" + reqId + "/outcome")
                        .header("Authorization", "Bearer " + caller.token()))
                .andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store"))
                .andReturn();
        return mapper.readTree(res.getResponse().getContentAsString());
    }

    private JsonNode submitOutcome(Caller caller, String reqId, String response) throws Exception {
        var res = mvc.perform(post("/v1/requests/" + reqId + "/outcome")
                        .header("Authorization", "Bearer " + caller.token())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"response\":\"" + response + "\"}"))
                .andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store"))
                .andReturn();
        return mapper.readTree(res.getResponse().getContentAsString());
    }

    @Test
    void enrolledBookingDoesNotAutoCompleteAndRequiresBothPartiesOnPortal() throws Exception {
        Caller customer = guest();
        Caller provider = guest();
        Caller stranger = guest();
        Booked booked = confirmedPortalBooking(customer, provider);

        // Before the scheduled start, outcome is scheduled and cannot be submitted.
        assertThat(readOutcome(customer, booked.requestId()).path("state").asText()).isEqualTo("scheduled");
        mvc.perform(post("/v1/requests/" + booked.requestId() + "/outcome")
                        .header("Authorization", "Bearer " + customer.token())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"response\":\"completed\"}"))
                .andExpect(status().isConflict());

        // Advance well past 3 hours after slot; worker and GET /v1/bookings keep it active.
        CLOCK.now = START.plus(Duration.ofHours(5));
        service.workOnce();
        String statusAfterWorker = jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, booked.requestId());
        assertThat(statusAfterWorker).isEqualTo("confirmed");
        Integer completedJobs = jdbc.queryForObject("SELECT coalesce(max(completed_jobs),0) FROM provider_scores WHERE user_id=?",
                Integer.class, provider.id());
        assertThat(completedJobs).isZero();

        var active = mapper.readTree(mvc.perform(get("/v1/bookings").header("Authorization", "Bearer " + customer.token()))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        assertThat(active.path("items")).hasSize(1);

        // Stranger is denied with 404.
        mvc.perform(get("/v1/requests/" + booked.requestId() + "/outcome")
                        .header("Authorization", "Bearer " + stranger.token()))
                .andExpect(status().isNotFound());

        // Provider reports still working -> customer sees working state without raw response leak.
        JsonNode providerWorking = submitOutcome(provider, booked.requestId(), "working");
        assertThat(providerWorking.path("state").asText()).isEqualTo("working");
        assertThat(providerWorking.path("response").asText()).isEqualTo("working");
        JsonNode customerSeesWorking = readOutcome(customer, booked.requestId());
        assertThat(customerSeesWorking.path("state").asText()).isEqualTo("working");
        assertThat(customerSeesWorking.path("response").isMissingNode() || customerSeesWorking.path("response").isNull()).isTrue();
        assertThat(customerSeesWorking.path("both_required").asBoolean()).isTrue();

        // Only customer confirming completed keeps request confirmed until provider also agrees.
        JsonNode customerDone = submitOutcome(customer, booked.requestId(), "completed");
        assertThat(customerDone.path("state").asText()).isEqualTo("working");
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, booked.requestId()))
                .isEqualTo("confirmed");

        // Provider confirms completed -> transitions to completed and updates score once.
        JsonNode bothDone = submitOutcome(provider, booked.requestId(), "completed");
        assertThat(bothDone.path("state").asText()).isEqualTo("completed");
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, booked.requestId()))
                .isEqualTo("completed");
        assertThat(jdbc.queryForObject("SELECT completed_jobs FROM provider_scores WHERE user_id=?",
                Integer.class, provider.id())).isEqualTo(1);
    }

    @Test
    void concernMovesOutcomeToDisputedWithoutCompletingOrPenalizingScore() throws Exception {
        Caller customer = guest();
        Caller provider = guest();
        Booked booked = confirmedPortalBooking(customer, provider);
        CLOCK.now = START.plus(Duration.ofHours(2));

        JsonNode report = submitOutcome(customer, booked.requestId(), "no_show");
        assertThat(report.path("state").asText()).isEqualTo("disputed");
        assertThat(readOutcome(provider, booked.requestId()).path("state").asText()).isEqualTo("disputed");
        assertThat(readOutcome(provider, booked.requestId()).path("response").isMissingNode()
                || readOutcome(provider, booked.requestId()).path("response").isNull()).isTrue();
        // Once finalized as no_show, participant cannot rewrite their answer.
        mvc.perform(post("/v1/requests/" + booked.requestId() + "/outcome")
                        .header("Authorization", "Bearer " + customer.token())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"response\":\"completed\"}"))
                .andExpect(status().isConflict());
        // Even if the other party marks completed, request remains confirmed/disputed with 0 completed jobs.
        JsonNode other = submitOutcome(provider, booked.requestId(), "completed");
        assertThat(other.path("state").asText()).isEqualTo("disputed");
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, booked.requestId()))
                .isEqualTo("confirmed");
        assertThat(jdbc.queryForObject("SELECT coalesce(max(completed_jobs),0) FROM provider_scores WHERE user_id=?",
                Integer.class, provider.id())).isZero();
    }

    // The slot is START + 1 h and the default length 60 minutes, so answers are due at START + 50 h.
    private static final Instant DUE = START.plus(Duration.ofHours(50));

    private List<String> listed(Caller customer, String scope) throws Exception {
        var page = mapper.readTree(mvc.perform(get("/v1/bookings?scope=" + scope).header("Authorization", "Bearer " + customer.token()))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        app.plug.foundation.ContractSchemas.validate("BookingList", page);
        return java.util.stream.StreamSupport.stream(page.path("items").spliterator(), false)
                .map(item -> item.at("/request/status").asText()).toList();
    }

    private int jobs(Caller provider) {
        return jdbc.queryForObject("SELECT coalesce(max(completed_jobs),0) FROM provider_scores WHERE user_id=?", Integer.class, provider.id());
    }

    private int reports(Caller customer) {
        return jdbc.queryForObject("SELECT count(*) FROM safety_reports WHERE reporter=? AND status='received'", Integer.class, customer.id());
    }

    @Test
    void silentCustomerWithProviderCompletedClosesAsCompletedAndStillTakesALateReport() throws Exception {
        Caller customer = guest();
        Caller provider = guest();
        Booked booked = confirmedPortalBooking(customer, provider);
        CLOCK.now = START.plus(Duration.ofHours(3));
        submitOutcome(provider, booked.requestId(), "completed");
        CLOCK.now = DUE.minusSeconds(1);
        service.workOnce();
        assertThat(listed(customer, "active")).containsExactly("confirmed");
        CLOCK.now = DUE;
        service.workOnce();
        assertThat(listed(customer, "active")).isEmpty();
        assertThat(listed(customer, "past")).containsExactly("completed");
        assertThat(jobs(provider)).isEqualTo(1);
        // The worker won the race: the customer's answer is still kept, and changes no score.
        JsonNode late = submitOutcome(customer, booked.requestId(), "no_show");
        assertThat(late.path("state").asText()).isEqualTo("completed");
        assertThat(late.path("response").asText()).isEqualTo("no_show");
        assertThat(reports(customer)).isEqualTo(1);
        assertThat(jobs(provider)).isEqualTo(1);
    }

    @Test
    void nobodyAnsweringClosesAsNotVerifiedUntilBothSayCompleted() throws Exception {
        Caller customer = guest();
        Caller provider = guest();
        Booked booked = confirmedPortalBooking(customer, provider);
        String scores = "SELECT count(*) FROM score_history WHERE provider_id=?";
        int before = jdbc.queryForObject(scores, Integer.class, provider.id());
        CLOCK.now = DUE.minusSeconds(1);
        assertThat(listed(customer, "active")).containsExactly("confirmed");
        assertThat(listed(customer, "past")).isEmpty();
        CLOCK.now = DUE;
        service.workOnce();
        assertThat(listed(customer, "active")).isEmpty();
        assertThat(listed(customer, "past")).containsExactly("confirmed");
        assertThat(listed(customer, "all")).containsExactly("confirmed");
        assertThat(readOutcome(customer, booked.requestId()).path("state").asText()).isEqualTo("awaiting");
        mvc.perform(post("/v1/requests/" + booked.requestId() + "/messages").header("Authorization", "Bearer " + customer.token())
                .header("Idempotency-Key", "late-" + UUID.randomUUID()).contentType(MediaType.APPLICATION_JSON)
                .content("{\"kind\":\"text\",\"body\":\"Hello\"}")).andExpect(status().isConflict());
        // A provider's claim after the deadline earns nothing on its own.
        CLOCK.now = DUE.plusSeconds(1);
        submitOutcome(provider, booked.requestId(), "completed");
        CLOCK.now = DUE.plus(Duration.ofDays(30));
        service.workOnce();
        assertThat(listed(customer, "past")).containsExactly("confirmed");
        assertThat(jdbc.queryForObject(scores, Integer.class, provider.id())).isEqualTo(before);
        assertThat(submitOutcome(customer, booked.requestId(), "completed").path("state").asText()).isEqualTo("completed");
        assertThat(jobs(provider)).isEqualTo(1);
    }

    @Test
    void aConcernOrProviderNonCompletedAnswerClosesWithoutCompleting() throws Exception {
        for (String[] answer : new String[][] {{"customer", "no_show"}, {"customer", "problem"}, {"provider", "no_show"},
            {"provider", "problem"}, {"provider", "working"}}) {
            CLOCK.now = START;
            Caller customer = guest();
            Caller provider = guest();
            Booked booked = confirmedPortalBooking(customer, provider);
            CLOCK.now = START.plus(Duration.ofHours(3));
            boolean byCustomer = answer[0].equals("customer");
            submitOutcome(byCustomer ? customer : provider, booked.requestId(), answer[1]);
            if (byCustomer) submitOutcome(provider, booked.requestId(), "completed");
            CLOCK.now = DUE;
            service.workOnce();
            assertThat(listed(customer, "active")).as(answer[1]).isEmpty();
            assertThat(listed(customer, "past")).as(answer[1]).containsExactly("confirmed");
            assertThat(reports(customer)).as(answer[1]).isEqualTo(byCustomer ? 1 : 0);
            assertThat(jobs(provider)).as(answer[1]).isZero();
        }
    }

    @Test
    void anAnswerHoldingTheLockBeatsTheWorker() throws Exception {
        Caller customer = guest();
        Caller provider = guest();
        Booked booked = confirmedPortalBooking(customer, provider);
        CLOCK.now = START.plus(Duration.ofHours(3));
        submitOutcome(provider, booked.requestId(), "completed");
        CLOCK.now = DUE;
        new TransactionTemplate(transactions).executeWithoutResult(held -> {
            jdbc.queryForList("SELECT id FROM requests WHERE id=? FOR UPDATE", booked.requestId());
            jdbc.update("UPDATE request_reservations SET customer_outcome='no_show',customer_outcome_at=? WHERE request_id=?",
                    Timestamp.from(DUE), booked.requestId());
            java.util.concurrent.CompletableFuture.runAsync(service::workOnce).orTimeout(10, java.util.concurrent.TimeUnit.SECONDS).join();
        });
        service.workOnce();
        assertThat(listed(customer, "past")).containsExactly("confirmed");
        assertThat(jobs(provider)).isZero();
    }

    @Test
    void aCustomerCompletedAloneCompletesOnlyWhenSentByTheDeadline() throws Exception {
        for (boolean late : new boolean[] {false, true}) {
            CLOCK.now = START;
            Caller customer = guest();
            Caller provider = guest();
            Booked booked = confirmedPortalBooking(customer, provider);
            CLOCK.now = late ? DUE.plusMillis(1) : DUE;
            submitOutcome(customer, booked.requestId(), "completed");
            assertThat(listed(customer, late ? "past" : "active")).as("late " + late).containsExactly("confirmed");
            CLOCK.now = DUE.plus(Duration.ofDays(30));
            service.workOnce();
            assertThat(listed(customer, "past")).as("late " + late).containsExactly(late ? "confirmed" : "completed");
            assertThat(jobs(provider)).as("late " + late).isEqualTo(late ? 0 : 1);
        }
    }

    /// Turns a portal booking into a text booking directly in the database, so nothing is texted.
    private String asTextBooking(Booked booked) {
        String supplier = "sup_" + UUID.randomUUID();
        jdbc.update("INSERT INTO suppliers(id,business_name,phone_hash,phone_ciphertext,phone_last2,verification_status,"
                + "consent_state,consent_version,consent_changed_at,created_at,updated_at)"
                + " VALUES(?,'Text Shop',?,'\\x00'::bytea,'00','verified','granted','sms-2026-10-09',now(),now(),now())", supplier, supplier);
        jdbc.update("INSERT INTO places(id,name,address,category,location,is_seed) VALUES(?,'Text Shop','1 Main St','barber',"
                + "ST_SetSRID(ST_MakePoint(-92.714,32.528),4326)::geography,FALSE)", supplier.replace("sup_", "plc_"));
        jdbc.update("UPDATE request_matches SET channel='sms',provider_id=NULL,supplier_id=? WHERE match_id=?", supplier, booked.matchId());
        jdbc.update("UPDATE request_offers SET source='sms',provider_id=NULL,supplier_id=?,place_id=? WHERE id=?", supplier,
                supplier.replace("sup_", "plc_"), booked.offerId());
        jdbc.update("UPDATE request_reservations SET provider_id=? WHERE request_id=?", supplier, booked.requestId());
        return supplier;
    }

    @Test
    void aTextBookingFilesTheNoShowReportAndALateCompletedDoesNotCompleteIt() throws Exception {
        List<String> suppliers = new ArrayList<>();
        try {
            Caller customer = guest();
            Booked noShow = confirmedPortalBooking(customer, guest());
            suppliers.add(asTextBooking(noShow));
            CLOCK.now = START.plus(Duration.ofHours(3));
            assertThat(submitOutcome(customer, noShow.requestId(), "no_show").path("state").asText()).isEqualTo("disputed");
            var report = jdbc.queryForMap("SELECT reference_id,subject_user FROM safety_reports WHERE reporter=?", customer.id());
            assertThat(report.get("reference_id")).isEqualTo(noShow.matchId());
            assertThat(report.get("subject_user")).isNull();

            for (boolean late : new boolean[] {false, true}) {
                CLOCK.now = START;
                Caller other = guest();
                Booked booked = confirmedPortalBooking(other, guest());
                suppliers.add(asTextBooking(booked));
                CLOCK.now = late ? DUE.plusMillis(1) : DUE;
                submitOutcome(other, booked.requestId(), "completed");
                service.workOnce();
                assertThat(listed(other, "past")).containsExactly(late ? "confirmed" : "completed");
            }
            assertThat(jdbc.queryForObject("SELECT count(*) FROM sms_outbox WHERE supplier_id = ANY(?)", Integer.class,
                    (Object) suppliers.toArray(String[]::new))).isZero();
        } finally {
            for (String supplier : suppliers) {
                jdbc.update("DELETE FROM requests WHERE id IN (SELECT request_id FROM request_matches WHERE supplier_id=?)", supplier);
                jdbc.update("DELETE FROM suppliers WHERE id=?", supplier);
                jdbc.update("DELETE FROM places WHERE id=?", supplier.replace("sup_", "plc_"));
            }
        }
    }

    private JsonNode inboxItem(Caller provider) throws Exception {
        var inbox = mapper.readTree(mvc.perform(get("/v1/providers/me/inbox").header("Authorization", "Bearer " + provider.token()))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        app.plug.foundation.ContractSchemas.validate("ProviderInbox", inbox);
        assertThat(inbox.path("items")).hasSize(1);
        return inbox.path("items").get(0);
    }

    @Test
    void theProvidersInboxSaysNotVerifiedOnlyOnceTheBookingClosed() throws Exception {
        for (boolean claimed : new boolean[] {false, true}) {
            CLOCK.now = START;
            Caller provider = guest();
            Booked booked = confirmedPortalBooking(guest(), provider);
            CLOCK.now = DUE.minusSeconds(1);
            if (claimed) submitOutcome(provider, booked.requestId(), "completed");
            assertThat(inboxItem(provider).has("not_verified")).isFalse();
            // A claim made in time is about to complete the job, so it is never shown as not verified.
            CLOCK.now = DUE;
            assertThat(inboxItem(provider).path("not_verified").asBoolean()).isEqualTo(!claimed);
            service.workOnce();
            assertThat(inboxItem(provider).path("not_verified").asBoolean()).isEqualTo(!claimed);
            assertThat(inboxItem(provider).path("status").asText()).isEqualTo("confirmed");
        }
    }
}
