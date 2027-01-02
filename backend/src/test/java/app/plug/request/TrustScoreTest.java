package app.plug.request;

import app.plug.request.ProviderPayloads;
import app.plug.request.ProviderService;
import app.plug.request.RequestClock;
import app.plug.request.RequestService;

import app.plug.reputation.ReputationLedger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S13 trust score v1 and P3.S14 New and standing (manual v4 §12C.2, §12C.3, §19A.5; contract
/// 0.7.0 ProviderScore, ProviderScoreBreakdown, ProviderStanding, listProviders, setProviderStanding).
/// Owner rules 2026-11-17: completion is completed / confirmed bookings (asker cancels excluded, at
/// least 3), responsiveness is answered / (answered + silent) (at least 5), reliability is null,
/// standing is 100 or 0; the value is their weighted mean (25, 15, 10, 10) over the non-null ones.
@Tag("database")
@SpringBootTest(properties = {"plug.verified-outcomes.enabled=false", "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.request-recovery.enabled=true", "plug.account-safety.enabled=true", "plug.provider-inbox.enabled=true", "plug.ratings.enabled=true", "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import({TrustScoreTest.TimeConfiguration.class, app.plug.identity.RatingTestMail.class})
class TrustScoreTest {
    static final Instant START = ReservationTest.START;
    static final ReservationTest.MutableClock CLOCK = new ReservationTest.MutableClock();
    static final String BASE = ProviderOfferTest.BASE;
    static final String NEAR = ProviderOfferTest.NEAR;
    static final String ASK = "{\"text\":\"Barber under $35 in 30 minutes\",\"location\":" + NEAR + "}";

    @TestConfiguration static class TimeConfiguration {
        @Bean @Primary RequestClock mutableRequestClock() { return new RequestClock(CLOCK); }
    }

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired RequestService service;
    @Autowired PlatformTransactionManager transactions;
    private final List<String> users = new ArrayList<>();
    private final List<String> staff = new ArrayList<>();

    @BeforeEach void resetClock() { CLOCK.now = START; }

    @AfterEach void removeOnlyThisTestsRecords() {
        new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            for (String user : users) {
                jdbc.update("DELETE FROM live_blocks WHERE blocker=? OR blocked=?", user, user);
                jdbc.update("DELETE FROM request_reservations WHERE request_id IN (SELECT id FROM requests WHERE user_id=?)", user);
                jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
                jdbc.update("DELETE FROM requests WHERE user_id=?", user);
            }
            for (String user : users) jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
            for (String user : users) jdbc.update("DELETE FROM users WHERE id=?", user);
            for (String user : staff) {
                jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
                jdbc.update("DELETE FROM users WHERE id=?", user);
            }
        });
    }

    // ---- helpers -------------------------------------------------------------------------

    JsonNode guest() throws Exception {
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
    String userId(JsonNode session) { return session.at("/account/user_id").asText(); }
    MockHttpServletRequestBuilder signed(JsonNode who, MockHttpServletRequestBuilder request) {
        request.with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; });
        if (who != null) request.header("Authorization", "Bearer " + who.get("access_token").asText());
        return request;
    }
    ResultActions post(JsonNode who, String path, String body, String key) throws Exception {
        var request = signed(who, MockMvcRequestBuilders.post(path));
        if (body != null) request.contentType(MediaType.APPLICATION_JSON).content(body);
        if (key != null) request.header("Idempotency-Key", key);
        return mvc.perform(request);
    }
    ResultActions get(JsonNode who, String path) throws Exception { return mvc.perform(signed(who, MockMvcRequestBuilders.get(path))); }
    JsonNode json(ResultActions result, String schema) throws Exception {
        JsonNode body = mapper.readTree(result.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate(body.has("error") ? "Error" : schema, body);
        return body;
    }
    JsonNode errorOf(ResultActions result, int status) throws Exception {
        result.andExpect(status().is(status));
        return json(result, "Error").get("error");
    }
    String key() { return "trust-test-" + UUID.randomUUID(); }
    void provide(JsonNode who) throws Exception {
        post(who, "/v1/providers/skills", "{\"skill_tags\":[\"barber\"],\"travel_radius_m\":4828,\"base_location\":" + BASE
                + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"00:00\",\"to\":\"24:00\"}],"
                + "\"time_zone\":\"America/Chicago\",\"business\":{\"name\":\"Fresh Line Studio\"}}", null).andExpect(status().isOk());
    }
    String requestStatus(String id) { return jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id); }
    String matchId(String requestId, JsonNode provider) {
        var ids = jdbc.queryForList("SELECT match_id FROM request_matches WHERE request_id=? AND provider_id=?", String.class,
                requestId, userId(provider));
        return ids.isEmpty() ? null : ids.getFirst();
    }
    record Ask(JsonNode asker, String id) {}
    /// A fresh asker's barber request, worked until its matched providers wait for replies.
    Ask ask() throws Exception {
        var asker = guest();
        String id = json(post(asker, "/v1/requests", ASK, key()).andExpect(status().isCreated()), "RequestResource")
                .path("request_id").asText();
        for (int n = 0; n < 3; n++) service.workOnce();
        assertThat(requestStatus(id)).isEqualTo("awaiting_responses");
        return new Ask(asker, id);
    }
    ResultActions sendOffer(JsonNode provider, String requestId) throws Exception {
        return post(provider, "/v1/requests/" + requestId + "/offers", "{\"price_cents\":3000,\"currency\":\"USD\",\"available_at\":\""
                + CLOCK.now.plus(Duration.ofMinutes(20)) + "\"}", key());
    }
    String offerOk(JsonNode provider, String requestId) throws Exception {
        return json(sendOffer(provider, requestId).andExpect(status().isCreated()), "Offer").path("offer_id").asText();
    }
    ResultActions answer(JsonNode provider, String matchId, String decision) throws Exception {
        return post(provider, "/v1/providers/me/inbox/" + matchId + "/reservation", "{\"decision\":\"" + decision + "\"}", null);
    }
    /// Offer, choose, confirm: a confirmed booking, not yet completed.
    Ask confirmedBooking(JsonNode provider) throws Exception {
        Ask a = ask();
        String offer = offerOk(provider, a.id());
        service.workOnce();
        assertThat(requestStatus(a.id())).isEqualTo("ranked");
        post(a.asker(), "/v1/requests/" + a.id() + "/select", "{\"offer_id\":\"" + offer + "\"}", key()).andExpect(status().isOk());
        answer(provider, matchId(a.id(), provider), "confirm").andExpect(status().isOk());
        assertThat(requestStatus(a.id())).isEqualTo("confirmed");
        return a;
    }
    ResultActions putAccount(JsonNode who, String path, String body, String retry) throws Exception {
        return mvc.perform(signed(who, MockMvcRequestBuilders.put(path)).contentType(MediaType.APPLICATION_JSON)
                .header("Idempotency-Key", retry).content(body));
    }

    @Test void preferencesArePrivateRevisionedAndIdempotent() throws Exception {
        var user = guest();
        var other = guest();
        String path = "/v1/me/notifications";
        String input = """
                {"revision":1,"request_updates":true,"provider_matches":false,"scout_tasks":false}
                """;
        get(null, path).andExpect(status().isUnauthorized());
        get(user, "/v1/me/privacy").andExpect(status().isForbidden());
        var initial = json(get(user,path).andExpect(status().isOk()), "NotificationPreferences");
        assertThat(initial.get("request_updates").asBoolean()).isFalse();
        String retry = key();
        var saved = json(putAccount(user,path,input,retry).andExpect(status().isOk()), "NotificationPreferences");
        assertThat(saved.get("revision").intValue()).isEqualTo(2);
        assertThat(json(putAccount(user,path,input,retry).andExpect(status().isOk()), "NotificationPreferences")).isEqualTo(saved);
        String reordered = """
                {"request_updates":true,"revision":1,"scout_tasks":false,"provider_matches":false}
                """;
        assertThat(json(putAccount(user,path,reordered,retry),"NotificationPreferences")).isEqualTo(saved);
        putAccount(user,path,input,key()).andExpect(status().isConflict());
        putAccount(user,path,input.replace("true","false"),retry).andExpect(status().isConflict());
        putAccount(user,path,input.replace("true","1"),key()).andExpect(status().isBadRequest());
        assertThat(json(get(other,path), "NotificationPreferences")).isEqualTo(initial);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='notifications.updated'",
                Integer.class,userId(user))).isEqualTo(1);
    }

    @Test void visibilityStopsMatchingAndDoesNotReviveOldInvitations() throws Exception {
        var provider = guest();
        provide(provider);
        Ask open = ask();
        var second = guest();
        provide(second);
        String path = "/v1/me/privacy";
        var hidden = json(putAccount(provider,path,"{\"revision\":1,\"profile_visible\":false}",key())
                .andExpect(status().isOk()), "ProviderPrivacy");
        assertThat(hidden.get("profile_visible").asBoolean()).isFalse();
        assertThat(matchId(ask().id(),provider)).isNull();
        putAccount(provider,path,"{\"revision\":2,\"profile_visible\":true}",key()).andExpect(status().isOk());
        sendOffer(provider,open.id()).andExpect(status().isNotFound());
        assertThat(matchId(ask().id(),provider)).isNotNull();
    }

    @Test void reportsAndDirectionalBlocksRequireAnOwnedInteraction() throws Exception {
        var provider = guest();
        provide(provider);
        var open = ask();
        var outsider = guest();
        String match = matchId(open.id(),provider);
        String offer = offerOk(provider,open.id());
        String block = "/v1/me/blocks/" + offer;
        String reverse = "/v1/me/blocks/" + match;
        String input = "{\"blocked\":true,\"revision\":1}";
        String report = """
                {"subject":"profile","reference_id":"%s","category":"privacy","detail":"private evidence"}
                """.formatted(offer);
        get(outsider,block).andExpect(status().isNotFound());
        putAccount(outsider,block,input,key()).andExpect(status().isNotFound());
        post(outsider,"/v1/reports",report,key()).andExpect(status().isNotFound());
        post(open.asker(),"/v1/reports",report,null).andExpect(status().isBadRequest());
        String retry = key();
        var blocked = json(putAccount(open.asker(),block,input,retry).andExpect(status().isOk()), "InteractionBlock");
        assertThat(blocked.get("revision").intValue()).isEqualTo(2);
        assertThat(json(putAccount(open.asker(),block,input,retry),"InteractionBlock")).isEqualTo(blocked);
        assertThat(json(get(provider,reverse),"InteractionBlock").get("blocked").asBoolean()).isFalse();
        assertThat(jdbc.queryForObject("SELECT withdrawn_at IS NOT NULL FROM request_offers WHERE id=?",Boolean.class,offer)).isTrue();
        String receiptKey = key();
        var receipt = json(post(open.asker(),"/v1/reports",report,receiptKey).andExpect(status().isCreated()),"SafetyCaseReceipt");
        assertThat(json(post(open.asker(),"/v1/reports",report,receiptKey),"SafetyCaseReceipt")).isEqualTo(receipt);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM safety_reports WHERE reporter=?", Integer.class,userId(open.asker()))).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT resulting_state::text FROM audit_events WHERE resource_id=?",
                String.class,receipt.get("case_id").asText())).doesNotContain("private evidence");
        putAccount(provider,reverse,input,key()).andExpect(status().isOk());
        putAccount(open.asker(),block,"{\"blocked\":false,\"revision\":2}",key()).andExpect(status().isOk());
        assertThat(json(get(provider,reverse),"InteractionBlock").get("blocked").asBoolean()).isTrue();
        assertThat(jdbc.queryForObject("SELECT safety_closed FROM request_matches WHERE match_id=?",Boolean.class,match)).isTrue();
        String next = json(post(open.asker(),"/v1/requests", ASK,key()).andExpect(status().isCreated()),"RequestResource")
                .get("request_id").asText();
        for (int i=0; i<3; i++) service.workOnce();
        assertThat(matchId(next,provider)).isNull();
        assertThat(matchId(ask().id(),provider)).isNotNull();
    }

    @Test void blockingReleasesOnlyPendingBookings() throws Exception {
        var provider = guest();
        provide(provider);
        Ask chosen = ask();
        String offer = offerOk(provider, chosen.id());
        service.workOnce();
        post(chosen.asker(), "/v1/requests/" + chosen.id() + "/select", "{\"offer_id\":\"" + offer + "\"}", key())
                .andExpect(status().isOk());
        String path = "/v1/me/blocks/" + matchId(chosen.id(), provider);
        putAccount(provider, path, "{\"blocked\":true,\"revision\":1}", key()).andExpect(status().isOk());
        assertThat(jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=?", String.class,
                chosen.id())).isEqualTo("released");
        var booked = confirmedBooking(provider);
        putAccount(provider, "/v1/me/blocks/" + matchId(booked.id(),provider),
                "{\"blocked\":true,\"revision\":1}", key()).andExpect(status().isOk());
        assertThat(requestStatus(booked.id())).isEqualTo("confirmed");
    }

    /// The worker's second update of a request takes KEY SHARE on its asker, which blocking must not hold off.
    @Test void blockingDoesNotDeadlockWithTheWorker() throws Exception {
        var provider = guest();
        provide(provider);
        Ask open = ask();
        String path = "/v1/me/blocks/" + offerOk(provider, open.id());
        try (var pool = java.util.concurrent.Executors.newSingleThreadExecutor()) {
            // Stands in for a worker pass on this request.
            var blocked = new TransactionTemplate(transactions).execute(ignored -> {
                jdbc.update("UPDATE requests SET updated_at=updated_at WHERE id=?", open.id());
                var call = pool.submit(() -> putAccount(open.asker(), path, "{\"blocked\":true,\"revision\":1}", key())
                        .andReturn().getResponse().getStatus());
                try { Thread.sleep(500); } catch (InterruptedException stop) { Thread.currentThread().interrupt(); }
                jdbc.update("UPDATE requests SET worker_checked_at=clock_timestamp() WHERE id=?", open.id());
                return call;
            });
            assertThat(blocked.get()).isEqualTo(200);
        }
    }

    private void waitingOnLocks(int sessions) {
        org.awaitility.Awaitility.await().atMost(Duration.ofSeconds(10)).until(() -> jdbc.queryForObject(
                "SELECT count(DISTINCT pid) FROM pg_locks WHERE NOT granted"
                + " AND pid IN (SELECT pid FROM pg_stat_activity WHERE datname=current_database())", Integer.class) == sessions);
    }

    /// Two dispatchers, as with two servers. The block must not hold the blocker's profile while it waits
    /// for a request: the first dispatcher holds q and wants the blocker, the second holds the pair's
    /// request and wants q. The held profile m stops the first dispatcher between q and the blocker.
    @Test void blockingDoesNotDeadlockWithTwoDispatchers() throws Exception {
        var byId = new java.util.HashMap<String, JsonNode>();
        for (int n = 0; n < 3; n++) {
            var account = guest();
            byId.put(userId(account), account);
        }
        // Dispatch locks profiles in database id order: q, then m, then the blocker.
        var order = jdbc.queryForList("SELECT id FROM users WHERE id=ANY(?) ORDER BY id", String.class,
                (Object) byId.keySet().toArray(String[]::new));
        var blocker = byId.get(order.get(2));
        provide(blocker);
        Ask pair = ask();
        String path = "/v1/me/blocks/" + matchId(pair.id(), blocker);
        provide(byId.get(order.get(0)));
        provide(byId.get(order.get(1)));
        // The pair's request is due its second wave. The new one was never checked, so it is dispatched first.
        CLOCK.now = CLOCK.now.plusSeconds(121);
        unworked();
        try (var pool = java.util.concurrent.Executors.newFixedThreadPool(3)) {
            var calls = new TransactionTemplate(transactions).execute(ignored -> {
                jdbc.queryForList("SELECT user_id FROM provider_profiles WHERE user_id=? FOR NO KEY UPDATE", order.get(1));
                var first = pool.submit(service::workOnce);
                waitingOnLocks(1);
                var second = pool.submit(service::workOnce);
                waitingOnLocks(2);
                var block = pool.submit(() -> putAccount(blocker, path, "{\"blocked\":true,\"revision\":1}", key())
                        .andExpect(status().isOk()));
                waitingOnLocks(3);
                return List.<java.util.concurrent.Future<?>>of(first, second, block);
            });
            for (var call : calls) assertThat(call).succeedsWithin(Duration.ofSeconds(5));
        }
    }

    /// Foreign key checks take KEY SHARE on the account. Blocking them can deadlock with the worker.
    private void assertOnlyWritersWait(String user, Runnable locks) {
        var second = new TransactionTemplate(transactions);
        second.setPropagationBehavior(org.springframework.transaction.TransactionDefinition.PROPAGATION_REQUIRES_NEW);
        new TransactionTemplate(transactions).executeWithoutResult(held -> {
            locks.run();
            second.executeWithoutResult(ignored -> {
                String lock = "SELECT id FROM users WHERE id=? FOR ";
                assertThat(jdbc.queryForList(lock + "NO KEY UPDATE SKIP LOCKED", user)).as("a writer waits").isEmpty();
                assertThat(jdbc.queryForList(lock + "KEY SHARE SKIP LOCKED", user)).as("a foreign key check passes").hasSize(1);
            });
        });
    }

    @Test void standingLockDoesNotBlockForeignKeyChecks() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        assertOnlyWritersWait(userId(provider),
                () -> providers.setStanding(owner, userId(provider), "suspended", "Under review."));
    }

    @Test void licenceLockDoesNotBlockForeignKeyChecks() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        assertOnlyWritersWait(userId(provider),
                () -> providers.setLicenceVerified(owner, userId(provider), false, "Under review."));
    }

    @Autowired ReputationLedger ledger;

    private String syntheticCompletion(String provider, String customer) {
        String request = "req_" + UUID.randomUUID();
        var now = java.sql.Timestamp.from(CLOCK.now);
        jdbc.update("""
                INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at)
                VALUES(?,?,'Barber','completed',?,?,?)
                """, request, customer, now, now, java.sql.Timestamp.from(CLOCK.now.plusSeconds(600)));
        jdbc.update("""
                INSERT INTO request_constraints(request_id,currency,max_distance_m,latitude,longitude,precision,skill_tags)
                VALUES(?,'USD',1000,32,-92,'coarse',ARRAY['barber'])
                """, request);
        jdbc.update("""
                INSERT INTO request_reservations(id,request_id,provider_id,status,booking_ref,confirm_by,created_at,confirmed_at)
                VALUES(?,?,?,'confirmed','ABCD',?,?,?)
                """, "rsv_" + UUID.randomUUID(), request, provider, now, now, now);
        return request;
    }

    private String submitRating(String provider, JsonNode customer) throws Exception {
        String request = syntheticCompletion(provider, userId(customer));
        var response = read(post(customer, "/v1/requests/" + request + "/rating", "{\"score\":95}", key()));
        return response.get("rating_id").asText();
    }

    private String risk(String id) {
        return jdbc.queryForObject("SELECT risk_signal FROM job_ratings WHERE id=?", String.class, id);
    }

    @Test void reciprocalAndRepeatRatingsFreezeThePreviousProfileUntilAnOwnerChecks() throws Exception {
        var first = guest();
        var second = guest();
        provide(first);
        provide(second);
        String provider = userId(first);
        assertThat(risk(submitRating(provider, second))).isNull();
        assertThat(risk(submitRating(provider, second))).isNull();
        assertThat(ledger.refresh(provider, "test").overall().completedJobs()).isEqualTo(2);
        String flagged = submitRating(provider, second);
        assertThat(risk(flagged)).isEqualTo("repeat_customer");
        assertThat(ledger.refresh(provider, "scheduled").overall().completedJobs()).isEqualTo(2);
        assertThat(risk(submitRating(userId(second), first))).isEqualTo("reciprocal");
        var owner = staffMember("owner", true);
        var queue = read(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/ratings")));
        assertThat(queue.toString()).contains("repeat_customer").doesNotContain(provider);
        String base = "/v1/admin/cases/" + jdbc.queryForObject(
                "SELECT case_id FROM job_ratings WHERE id=?", String.class, flagged);
        String action = "{\"outcome\":\"uphold\",\"revision\":1,\"reason\":\"Verified booking\"}";
        read(decide(owner, base + "/challenge", action, key(), null));
        read(decide(owner, base + "/decision", action, key(), testMail.token()));
        assertThat(ledger.refresh(provider, "scheduled").overall().completedJobs()).isEqualTo(3);
        CLOCK.now = CLOCK.now.plus(Duration.ofDays(30));
        assertThat(risk(submitRating(provider, second))).isNull();
    }

    @Test void ratingClosingAThreeAccountLoopGoesToReview() throws Exception {
        var a = guest();
        var b = guest();
        var c = guest();
        provide(a);
        provide(b);
        provide(c);
        assertThat(risk(submitRating(userId(b), a))).isNull();
        assertThat(risk(submitRating(userId(c), b))).isNull();
        assertThat(risk(submitRating(userId(a), c))).isEqualTo("rating_loop");
    }

    @Test void velocityUsesARollingHourAcrossDifferentCustomers() throws Exception {
        var provider = guest();
        provide(provider);
        for (int i = 0; i < 4; i++) assertThat(risk(submitRating(userId(provider), guest()))).isNull();
        assertThat(risk(submitRating(userId(provider), guest()))).isEqualTo("rapid_ratings");
        CLOCK.now = CLOCK.now.plusSeconds(3600);
        assertThat(risk(submitRating(userId(provider), guest()))).isNull();
    }

    @Test void badgeHistoryRequiresVerifiedEvidenceAndAFullHoldAfterRevocation() throws Exception {
        var account = guest();
        provide(account);
        String provider = userId(account);
        for (int i = 0; i < 25; i++) {
            String customer = "usr_" + UUID.randomUUID();
            users.add(customer);
            jdbc.update("INSERT INTO users(id,account_type) VALUES(?,'guest')", customer);
            syntheticCompletion(provider, customer);
        }
        assertThat(ledger.refresh(provider, "scheduled").verified()).isFalse();
        jdbc.update("INSERT INTO identities(id,user_id,provider,subject_hash,created_at) VALUES(?,?,'phone',?,?)",
                "idn_" + UUID.randomUUID(), provider, key(), java.sql.Timestamp.from(CLOCK.now));
        jdbc.update("INSERT INTO reputation_evidence(provider_id,document_verified_at) VALUES(?,?)",
                provider, java.sql.Timestamp.from(CLOCK.now));
        assertThat(ledger.refresh(provider, "scheduled").verified()).isFalse();
        CLOCK.now = CLOCK.now.plus(Duration.ofDays(60));
        assertThat(ledger.refresh(provider, "scheduled").verified()).isTrue();
        assertThat(ledger.refresh(provider, "profile_read").verified()).isTrue();
        jdbc.update("UPDATE reputation_evidence SET last_incident_at=? WHERE provider_id=?",
                java.sql.Timestamp.from(CLOCK.now), provider);
        assertThat(ledger.refresh(provider, "incident").verified()).isFalse();
        CLOCK.now = CLOCK.now.plus(Duration.ofDays(90));
        assertThat(ledger.refresh(provider, "scheduled").verified()).isFalse();
        CLOCK.now = CLOCK.now.plus(Duration.ofDays(60));
        assertThat(ledger.refresh(provider, "scheduled").verified()).isTrue();
        assertThat(jdbc.queryForList("SELECT badge_event FROM reputation_history WHERE provider_id=?"
                + " AND badge_event IS NOT NULL ORDER BY id", String.class, provider))
                .containsExactly("granted", "removed", "granted");
        assertThat(jdbc.update("DELETE FROM reputation_history WHERE provider_id=?", provider)).isZero();
    }

    @Autowired app.plug.identity.RatingTestMail testMail;

    private JsonNode read(ResultActions response) throws Exception {
        return mapper.readTree(response.andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
    }

    private ResultActions decide(PlugPrincipal owner, String path, String input, String token, String proof) throws Exception {
        var req = MockMvcRequestBuilders.post(path).contentType(MediaType.APPLICATION_JSON).content(input)
                .header("Idempotency-Key", token);
        if (proof != null) req.header(path.endsWith("/recovery") ? "X-Recovery-Approval" :
                path.startsWith("/v1/admin/reports/") ? "X-Report-Approval" : "X-Rating-Approval", proof);
        return asStaff(owner, req);
    }

    private static final String RETRY = """
            {"action":"retry_routing","reason":"Worker interrupted","revision":1}
            """;

    private Ask unworked() throws Exception {
        var asker = guest();
        return new Ask(asker, json(post(asker, "/v1/requests", ASK, key()).andExpect(status().isCreated()),
                "RequestResource").get("request_id").asText());
    }

    @Test void stalledRoutingRequiresOwnerApprovalAndReplaysOnlyOnce() throws Exception {
        var provider = guest();
        provide(provider);
        var stalled = unworked();
        var owner = staffMember("owner", true);
        var reader = staffMember("staff", true);
        String queue = "/v1/admin/recovery";
        String retry = "/v1/admin/requests/" + stalled.id() + "/recovery";
        String challenge = retry + "/challenge";
        asStaff(reader, MockMvcRequestBuilders.get(queue)).andExpect(status().isForbidden());
        asStaff(staffMember("owner", false), MockMvcRequestBuilders.get(queue)).andExpect(status().isForbidden());
        assertThat(read(asStaff(owner, MockMvcRequestBuilders.get(queue))).toString()).doesNotContain(stalled.id());
        decide(owner, challenge, RETRY, key(), null).andExpect(status().isConflict());
        CLOCK.now = CLOCK.now.plusSeconds(30);
        var pending = json(asStaff(owner, MockMvcRequestBuilders.get(queue)).andExpect(status().isOk()), "RecoveryQueue");
        assertThat(pending.toString()).contains(stalled.id()).doesNotContain("Barber", userId(stalled.asker()));
        decide(reader, challenge, RETRY, key(), null).andExpect(status().isForbidden());
        decide(owner, challenge, RETRY.replace("Worker interrupted", " "), key(), null).andExpect(status().isBadRequest());
        decide(owner, challenge, RETRY.replace(":1", ":2"), key(), null).andExpect(status().isConflict());
        String issuance = key();
        var receipt = json(decide(owner, challenge, RETRY, issuance, null).andExpect(status().isOk()), "RecoveryChallenge");
        String proof = testMail.token();
        assertThat(proof).startsWith("recovery_");
        assertThat(read(decide(owner, challenge, RETRY, issuance, null))).isEqualTo(receipt);
        decide(owner, retry, RETRY, key(), null).andExpect(status().isForbidden());
        decide(owner, retry, RETRY.replace("Worker", "Service"), key(), proof).andExpect(status().isForbidden());
        var other = new PlugPrincipal(owner.userId(), "ses_other", owner.scopes(), true);
        decide(other, retry, RETRY, key(), proof).andExpect(status().isForbidden());
        String token = key();
        var event = json(decide(owner, retry, RETRY, token, proof).andExpect(status().isOk()), "RecoveryEvent");
        assertThat(event.get("after").asText()).isEqualTo("routed");
        String invitation = matchId(stalled.id(), provider);
        assertThat(invitation).isNotNull();
        service.workOnce();
        assertThat(read(decide(owner, retry, RETRY, token, proof))).isEqualTo(event);
        decide(owner, retry, RETRY.replace("Worker","Service"), token, proof).andExpect(status().isConflict());
        decide(owner, retry, RETRY, key(), proof).andExpect(status().isConflict());
        assertThat(matchId(stalled.id(), provider)).isEqualTo(invitation);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=? AND provider_id=?",
                Integer.class, stalled.id(), userId(provider))).isOne();
        assertThat(jdbc.queryForObject("""
                SELECT count(*) FROM audit_events WHERE resource_id=? AND action='recovery' AND actor_id=?
                AND reason='Worker interrupted' AND previous_state->>'status'='submitted'
                AND resulting_state->>'status'='routed' AND request_id=?
                """, Integer.class, stalled.id(), owner.userId(), event.get("request_id").asText())).isOne();
    }

    @Test void approvalCannotOverrideCancellationWorkerOrFanoutDeadline() throws Exception {
        var provider = guest();
        provide(provider);
        for (String cause : List.of("cancel", "worker", "deadline")) {
            var owner = staffMember("owner", true);
            var stalled = unworked();
            CLOCK.now = CLOCK.now.plusSeconds(30);
            String retry = "/v1/admin/requests/" + stalled.id() + "/recovery";
            read(decide(owner, retry + "/challenge", RETRY, key(), null));
            switch (cause) {
                case "cancel" -> post(stalled.asker(), "/v1/requests/" + stalled.id() + "/cancel", null, null)
                        .andExpect(status().isOk());
                case "worker" -> service.workOnce();
                case "deadline" -> CLOCK.now = CLOCK.now.plusSeconds(270);
            }
            String before = requestStatus(stalled.id());
            decide(owner, retry, RETRY, key(), testMail.token()).andExpect(status().isConflict());
            assertThat(requestStatus(stalled.id())).isEqualTo(before);
            if (!cause.equals("worker")) assertThat(matchId(stalled.id(), provider)).isNull();
            assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE resource_id=? AND action='recovery'",
                    Integer.class, stalled.id())).isZero();
        }
    }

    @Test void reportReviewRequiresFreshScopedApprovalAndPreservesEvidence() throws Exception {
        var provider = guest();
        provide(provider);
        var open = ask();
        String offer = offerOk(provider, open.id());
        String report = """
                {"subject":"profile","reference_id":"%s","category":"privacy","detail":"private evidence"}
                """.formatted(offer);
        String id = json(post(open.asker(), "/v1/reports", report, key()).andExpect(status().isCreated()),
                "SafetyCaseReceipt").get("case_id").asText();
        var owner = staffMember("owner", true);
        var staff = staffMember("staff", true);
        String queue = "/v1/admin/reports";
        asStaff(staff, MockMvcRequestBuilders.get(queue)).andExpect(status().isForbidden());
        var pending = json(asStaff(owner, MockMvcRequestBuilders.get(queue)).andExpect(status().isOk()), "SafetyReportQueue");
        assertThat(pending.toString()).contains(id, "private evidence").doesNotContain(offer, userId(open.asker()));
        assertThat(pending.findValuesAsText("reported_user_id")).contains(userId(provider));
        String challenge = queue + "/" + id + "/challenge";
        String decision = queue + "/" + id + "/decision";
        String action = "{\"outcome\":\"dismissed\",\"revision\":1,\"reason\":\"Evidence reviewed\"}";
        decide(staff, challenge, action, key(), null).andExpect(status().isForbidden());
        decide(owner, decision, action, key(), null).andExpect(status().isForbidden());
        String retry = key();
        var issued = json(decide(owner, challenge, action, retry, null).andExpect(status().isOk()), "SafetyReportChallenge");
        String first = testMail.token();
        assertThat(first).startsWith("report_");
        assertThat(read(decide(owner, challenge, action, retry, null))).isEqualTo(issued);
        decide(owner, challenge, action, key(), null).andExpect(status().isTooManyRequests());
        CLOCK.now = CLOCK.now.plusSeconds(300);
        decide(owner, decision, action, key(), first).andExpect(status().isForbidden());
        read(decide(owner, challenge, action, key(), null));
        String proof = testMail.token();
        var other = new PlugPrincipal(owner.userId(), "ses_other", owner.scopes(), true);
        decide(other, decision, action, key(), proof).andExpect(status().isForbidden());
        String changed = action.replace("dismissed", "substantiated");
        decide(owner, decision, changed, key(), proof).andExpect(status().isForbidden());
        decide(owner, decision, action.replace("reviewed", "changed"), key(), proof).andExpect(status().isForbidden());
        String token = key();
        var event = json(decide(owner, decision, action, token, proof).andExpect(status().isOk()), "SafetyReportEvent");
        assertThat(read(decide(owner, decision, action, token, proof))).isEqualTo(event);
        decide(owner, decision, changed, token, proof).andExpect(status().isConflict());
        decide(owner, decision, action, key(), proof).andExpect(status().isConflict());
        assertThat(read(asStaff(owner, MockMvcRequestBuilders.get(queue))).toString()).doesNotContain(id);
        assertThat(jdbc.queryForObject("SELECT detail FROM safety_reports WHERE id=?", String.class, id)).isEqualTo("private evidence");
        assertThat(jdbc.queryForObject("""
                SELECT count(*) FROM audit_events WHERE event_id=? AND actor_id=? AND resource_id=?
                AND previous_state->>'status'='received' AND resulting_state->>'status'='dismissed'
                AND reason='Evidence reviewed'
                """, Integer.class, event.get("event_id").asText(), owner.userId(), id)).isOne();
        jdbc.update("UPDATE staff_accounts SET status='disabled',disabled_at=now() WHERE user_id=?", owner.userId());
        decide(owner, decision, action, token, proof).andExpect(status().isForbidden());
    }

    @Test void reviewHistoryPagesPreserveTiesAndOwnership() throws Exception {
        var provider = guest();
        var other = guest();
        String list = "/v1/providers/me/ratings";
        var expected = new java.util.ArrayList<String>();
        for (int n = 0; n < 53; n++) {
            String request = syntheticCompletion(userId(provider), userId(other));
            String rating = "rat_" + UUID.randomUUID();
            jdbc.update("INSERT INTO job_ratings(id,request_id,score,status,review,submitted_at)"
                    + " VALUES(?,?,95,'published',?,?)", rating, request, "x".repeat(1000),
                    java.sql.Timestamp.from(START.minusSeconds(n == 52 ? 1 : 0)));
            expected.add(rating);
        }
        expected.subList(0, 52).sort(null);
        var response = get(provider, list).andExpect(status().isOk());
        var first = read(response);
        System.out.printf("B9 reviews count=%d bytes=%d%n", first.size(),
                response.andReturn().getResponse().getContentAsByteArray().length);
        assertThat(first.size()).isEqualTo(50);
        var mobile = get(provider, list + "?limit=11").andExpect(status().isOk());
        assertThat(read(mobile).size()).isEqualTo(11);
        System.out.println("B9 mobile bytes=" + mobile.andReturn().getResponse().getContentAsByteArray().length);
        for (String bad : java.util.List.of("0", "-1", "51", "abc")) {
            get(provider, list + "?limit=" + bad).andExpect(status().isBadRequest());
        }
        String next = list + "?cursor=" + first.get(49).get("rating_id").asText();
        var rest = read(get(provider, next));
        var received = new java.util.ArrayList<String>();
        received.addAll(first.findValuesAsText("rating_id"));
        received.addAll(rest.findValuesAsText("rating_id"));
        assertThat(received).isEqualTo(expected);
        assertThat(read(get(provider, list + "?cursor=" + expected.getLast())).size()).isZero();
        assertThat(read(get(other, list)).size()).isZero();
        get(other, next).andExpect(status().isBadRequest());
        get(provider, list + "?cursor=invalid").andExpect(status().isBadRequest());
        get(null, list).andExpect(status().isUnauthorized());
    }

    @Test void reviewAndDisputeChangeOnlyTheApprovedScore() throws Exception {
        var provider = guest();
        provide(provider);
        completeJob(provider);
        completeJob(provider);
        var booking = confirmedBooking(provider);
        CLOCK.now = CLOCK.now.plus(Duration.ofHours(4));
        service.workOnce();
        var rating = read(post(booking.asker(), "/v1/requests/" + booking.id() + "/rating",
                "{\"score\":0,\"review\":\"Different service\"}", key()));
        String id = rating.get("rating_id").asText();
        String list = "/v1/providers/me/ratings";
        String profile = "/v1/me/reputation/v2";
        assertThat(read(get(provider, list)).size()).isZero();
        assertThat(read(get(provider, profile)).at("/overall/value").asInt()).isEqualTo(100);
        var owner = staffMember("owner", true);
        var staffUser = staffMember("staff", true);
        String queue = "/v1/admin/ratings";
        asStaff(staffUser, MockMvcRequestBuilders.get(queue)).andExpect(status().isForbidden());
        var pending = read(asStaff(owner, MockMvcRequestBuilders.get(queue)));
        assertThat(pending.toString()).doesNotContain(userId(booking.asker()));
        String caseId = jdbc.queryForObject("SELECT case_id FROM job_ratings WHERE id=?", String.class, id);
        assertThat(pending.toString()).contains(caseId);
        String base = "/v1/admin/cases/" + caseId;
        String action = "{\"outcome\":\"uphold\",\"revision\":1,\"reason\":\"Review checked\"}";
        String decision = base + "/decision";
        String challenge = base + "/challenge";
        decide(staffUser, challenge, action, key(), null).andExpect(status().isForbidden());
        decide(owner, decision, action, key(), null).andExpect(status().isForbidden());
        read(decide(owner, challenge, action, key(), null));
        String proof = testMail.token();
        var otherSession = new PlugPrincipal(owner.userId(), "ses_other", owner.scopes(), true);
        decide(otherSession, decision, action, key(), proof).andExpect(status().isForbidden());
        decide(owner, decision, action.replace("checked", "changed"), key(), proof).andExpect(status().isForbidden());
        decide(owner, decision, action.replace("uphold", "overturn"), key(), proof).andExpect(status().isForbidden());
        String token = key();
        var event = read(decide(owner, decision, action, token, proof));
        assertThat(event.path("after").asText()).isEqualTo("published");
        assertThat(read(decide(owner, decision, action, token, proof))).isEqualTo(event);
        decide(owner, decision, action, key(), proof).andExpect(status().isConflict());
        assertThat(read(get(provider, profile)).at("/overall/value").asInt()).isBetween(1, 99);
        assertThat(read(get(provider, list)).at("/0/can_dispute").asBoolean()).isTrue();
        String dispute = "/v1/ratings/" + id + "/disputes";
        String reason = "{\"reason\":\"Wrong booking\"}";
        post(booking.asker(), dispute, reason, key()).andExpect(status().isNotFound());
        String retry = key();
        var receipt = read(post(provider, dispute, reason, retry));
        assertThat(read(post(provider, dispute, reason, retry))).isEqualTo(receipt);
        post(provider, dispute, reason, key()).andExpect(status().isConflict());
        assertThat(read(get(provider, list)).toString()).doesNotContain("Different service");
        assertThat(read(get(provider, profile)).at("/overall/value").asInt()).isEqualTo(100);
        CLOCK.now = CLOCK.now.plusSeconds(61);
        String reverse = action.replace("uphold", "overturn").replace(":1", ":3");
        read(decide(owner, challenge, reverse, key(), null));
        String expired = testMail.token();
        CLOCK.now = CLOCK.now.plusSeconds(301);
        decide(owner, decision, reverse, key(), expired).andExpect(status().isForbidden());
        read(decide(owner, challenge, reverse, key(), null));
        read(decide(owner, decision, reverse, key(), testMail.token()));
        assertThat(read(get(provider, list)).at("/0/status").asText()).isEqualTo("overturned");
        assertThat(read(get(provider, profile)).at("/overall/value").asInt()).isEqualTo(100);
        assertThat(jdbc.update("UPDATE rating_decisions SET reason='changed' WHERE case_id=?", caseId)).isZero();
        assertThat(jdbc.update("DELETE FROM rating_decisions WHERE case_id=?", caseId)).isZero();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM rating_decisions WHERE case_id=?", Integer.class, caseId)).isEqualTo(2);
        assertThat(storedTrust(provider)).isEqualTo(100);
    }

    @Test void ratingRequiresCompletionOwnershipAndOneImmutableSubmission() throws Exception {
        var provider = guest();
        provide(provider);
        var booking = confirmedBooking(provider);
        var customer = booking.asker();
        String path = "/v1/requests/" + booking.id() + "/rating";
        String body = """
                {"score":0,"review":"On time but wrong service"}
                """;
        String token = key();
        post(customer, path, body, token).andExpect(status().isConflict());
        CLOCK.now = CLOCK.now.plus(Duration.ofHours(4));
        service.workOnce();
        assertThat(requestStatus(booking.id())).isEqualTo("completed");
        post(provider, path, body, token).andExpect(status().isNotFound());
        get(customer, path).andExpect(status().isNotFound());
        post(customer, path, body, null).andExpect(status().isBadRequest());
        for (String invalid : List.of("{\"score\":101}", "{\"score\":1.5}", "{\"score\":4,\"provider_id\":\"other\"}",
                "{\"score\":1,\"review\":\" \"}")) {
            post(customer, path, invalid, token).andExpect(status().isBadRequest());
        }
        var first = post(customer, path, body, token).andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        String id = mapper.readTree(first).path("rating_id").asText();
        assertThat(id).startsWith("rat_");
        assertThat(first).doesNotContain("wrong service");
        assertThat(post(customer, path, body, token).andExpect(status().isOk()).andReturn().getResponse().getContentAsString())
                .isEqualTo(first);
        post(customer, path, "{\"score\":100}", token).andExpect(status().isConflict());
        post(customer, path, body, key()).andExpect(status().isConflict());
        get(provider, path).andExpect(status().isNotFound());
        assertThat(get(customer, path).andExpect(status().isOk()).andReturn().getResponse().getContentAsString()).isEqualTo(first);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE resource_id=? AND action='rating.submitted'"
                + " AND reason IS NULL", Integer.class, id)).isOne();
        assertThat(jdbc.queryForObject("SELECT score FROM job_ratings WHERE id=?", Integer.class, id)).isZero();
    }

    /// A booking worked through to completed: three hours after its slot, the worker completes it.
    void completeJob(JsonNode provider) throws Exception {
        Ask a = confirmedBooking(provider);
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(20)).plus(Duration.ofHours(3));
        service.workOnce();
        assertThat(requestStatus(a.id())).isEqualTo("completed");
        // Past the hourly notification cap before the next request.
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
    }
    /// A match the provider never answers, past respond_by, seen by the worker.
    void silentMatch(JsonNode provider) throws Exception {
        Ask a = ask();
        assertThat(matchId(a.id(), provider)).isNotNull();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(6));
        service.workOnce();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
    }
    JsonNode me(JsonNode provider) throws Exception {
        return json(get(provider, "/v1/providers/me").andExpect(status().isOk()), "ProviderProfile");
    }
    void assertComponent(JsonNode breakdown, String name, Integer value, int basis) {
        JsonNode component = breakdown.get(name);
        assertThat(component.has("value")).as(name + " always carries value").isTrue();
        if (value == null) assertThat(component.get("value").isNull()).as(name).isTrue();
        else assertThat(component.get("value").asInt()).as(name).isEqualTo(value);
        assertThat(component.get("basis").asInt()).as(name + " basis").isEqualTo(basis);
    }
    List<String> causes(JsonNode provider) {
        return jdbc.queryForList("SELECT cause FROM score_history WHERE provider_id=? ORDER BY id", String.class, userId(provider));
    }
    Integer storedTrust(JsonNode provider) {
        return jdbc.queryForObject("SELECT trust_score FROM provider_scores WHERE user_id=?", Integer.class, userId(provider));
    }

    // Staff: a users row of type staff and its staff account, as an invitation would leave them.
    PlugPrincipal staffMember(String role, boolean secondFactor) {
        String id = "usr_staff-" + UUID.randomUUID();
        jdbc.update("INSERT INTO users(id,account_type) VALUES(?,'staff')", id);
        jdbc.update("INSERT INTO staff_accounts(user_id,email,password_hash,role) VALUES(?,?,'not-a-real-hash',?)", id,
                id.substring(4, 24).toLowerCase() + "@example.com", role);
        staff.add(id);
        return new PlugPrincipal(id, "ses_staff", Set.of(PlugPrincipal.SCOPE_ADMIN), secondFactor);
    }
    ResultActions asStaff(PlugPrincipal principal, MockHttpServletRequestBuilder request) throws Exception {
        return mvc.perform(request.with(authentication(new UsernamePasswordAuthenticationToken(principal, null, List.of()))));
    }
    ResultActions standing(PlugPrincipal owner, String userId, String body) throws Exception {
        return asStaff(owner, MockMvcRequestBuilders.post("/v1/admin/providers/" + userId + "/standing")
                .contentType(MediaType.APPLICATION_JSON).content(body));
    }
    JsonNode suspend(PlugPrincipal owner, JsonNode provider, String to) throws Exception {
        return json(standing(owner, userId(provider), "{\"standing\":\"" + to + "\",\"reason\":\"Asked a customer to pay outside PLUG.\"}")
                .andExpect(status().isOk()).andExpect(header().string("Cache-Control", "no-store")), "AdminProvider");
    }

    // ---- 1. New is a state, never a zero; scored from the third completed job ------------

    @Test void underThreeCompletedJobsIsNewWithNoValueAndTheThirdScoresTheWeightedValue() throws Exception {
        var provider = guest();
        provide(provider);
        JsonNode fresh = me(provider);
        // Reads are stable: the same profile twice, whatever the clock says in between.
        CLOCK.now = CLOCK.now.plusSeconds(30);
        assertThat(me(provider)).isEqualTo(fresh);
        assertThat(fresh.at("/score_breakdown/updated_at").asText()).isEqualTo(fresh.path("created_at").asText());
        assertThat(fresh.path("standing").asText()).isEqualTo("active");
        assertThat(fresh.path("score").path("state").asText()).isEqualTo("new");
        assertThat(fresh.path("score").has("value")).isFalse();
        JsonNode breakdown = fresh.path("score_breakdown");
        assertThat(breakdown.path("version").asText()).isEqualTo("v1");
        assertComponent(breakdown, "completion", null, 0);
        assertComponent(breakdown, "reliability", null, 0);
        assertComponent(breakdown, "responsiveness", null, 0);
        assertComponent(breakdown, "standing", 100, 0);
        assertThat(breakdown.has("customer_rating") && breakdown.get("customer_rating").isNull()).isTrue();

        completeJob(provider);
        completeJob(provider);
        JsonNode two = me(provider);
        assertThat(two.path("score").path("state").asText()).isEqualTo("new");
        assertThat(two.path("score").path("completed_jobs").asInt()).isEqualTo(2);
        assertThat(two.path("score").has("value")).isFalse();
        assertComponent(two.path("score_breakdown"), "completion", null, 2);
        assertComponent(two.path("score_breakdown"), "responsiveness", null, 2);
        assertThat(storedTrust(provider)).as("New is stored as no value, never 0").isNull();

        completeJob(provider);
        JsonNode three = me(provider);
        assertThat(three.path("score").path("state").asText()).isEqualTo("scored");
        assertThat(three.path("score").path("completed_jobs").asInt()).isEqualTo(3);
        // completion 100 (25) and standing 100 (10); responsiveness has 3 of the 5 matches it needs.
        assertThat(three.path("score").path("value").asInt()).isEqualTo(100);
        assertComponent(three.path("score_breakdown"), "completion", 100, 3);
        // Reliability has no evidence before Phase 5 reviews: null, resting on the 3 confirmed jobs.
        assertComponent(three.path("score_breakdown"), "reliability", null, 3);
        assertComponent(three.path("score_breakdown"), "responsiveness", null, 3);
        assertThat(storedTrust(provider)).isEqualTo(100);

        // Two silent matches: 3 answered of 5 is 60, so (25*100 + 10*60 + 10*100) / 45 = 91.
        silentMatch(provider);
        silentMatch(provider);
        JsonNode scored = me(provider);
        assertComponent(scored.path("score_breakdown"), "responsiveness", 60, 5);
        assertThat(scored.path("score").path("value").asInt()).isEqualTo(91);
        assertThat(storedTrust(provider)).isEqualTo(91);
        assertThat(jdbc.queryForObject("SELECT response_rate FROM provider_scores WHERE user_id=?", Double.class, userId(provider)))
                .isEqualTo(0.6);
        assertThat(causes(provider)).contains("offer_sent", "job_completed", "silence_detected")
                .doesNotContain("standing_changed");
        // Every row records the change it made and why.
        assertThat(jdbc.queryForObject("SELECT new_value FROM score_history WHERE provider_id=? ORDER BY id DESC LIMIT 1",
                Integer.class, userId(provider))).isEqualTo(91);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM score_history WHERE provider_id=? AND components->'responsiveness'->>'value'='60'",
                Integer.class, userId(provider))).isEqualTo(1);
    }

    @Test void offersCarryTheProvidersScoreNewThenScored() throws Exception {
        var provider = guest();
        provide(provider);
        Ask first = ask();
        offerOk(provider, first.id());
        service.workOnce();
        JsonNode listed = json(get(first.asker(), "/v1/requests/" + first.id() + "/offers").andExpect(status().isOk()), "OfferList");
        JsonNode newScore = listed.at("/offers/0/provider_score");
        assertThat(newScore.path("state").asText()).isEqualTo("new");
        assertThat(newScore.has("value")).isFalse();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        for (int n = 0; n < 3; n++) completeJob(provider);
        Ask later = ask();
        JsonNode offer = json(sendOffer(provider, later.id()).andExpect(status().isCreated()), "Offer");
        // 3 completed of 3 confirmed; 5 offers of 5 matches answered: 100 everywhere.
        assertThat(offer.path("provider_score").path("state").asText()).isEqualTo("scored");
        assertThat(offer.path("provider_score").path("value").asInt()).isEqualTo(100);
        assertThat(offer.path("provider_score").path("completed_jobs").asInt()).isEqualTo(3);
    }

    // ---- 2. completion: asker cancellations are not the provider's failure ---------------

    @Test void anAskerCancellingAConfirmedBookingDoesNotLowerCompletion() throws Exception {
        var provider = guest();
        provide(provider);
        for (int n = 0; n < 3; n++) completeJob(provider);
        Ask booked = confirmedBooking(provider);
        post(booked.asker(), "/v1/requests/" + booked.id() + "/cancel", "", null).andExpect(status().isOk());
        JsonNode after = me(provider);
        assertComponent(after.path("score_breakdown"), "completion", 100, 3);
        assertThat(after.path("score").path("value").asInt()).isEqualTo(100);
    }

    @Test void aConfirmedJobStillInProgressDoesNotCountUntilItCompletes() throws Exception {
        var provider = guest();
        provide(provider);
        for (int n = 0; n < 3; n++) completeJob(provider);
        confirmedBooking(provider);
        // Job 4 is confirmed but its slot + 3 h has not come: 3 of 3, not 3 of 4.
        assertComponent(me(provider).path("score_breakdown"), "completion", 100, 3);
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(20)).plus(Duration.ofHours(2));
        assertComponent(me(provider).path("score_breakdown"), "completion", 100, 3);
        CLOCK.now = CLOCK.now.plus(Duration.ofHours(1));
        service.workOnce();
        JsonNode done = me(provider);
        assertComponent(done.path("score_breakdown"), "completion", 100, 4);
        assertThat(done.path("score").path("completed_jobs").asInt()).isEqualTo(4);
    }

    @Test void aReleaseOrTimeoutBeforeConfirmingIsNotABooking() throws Exception {
        var provider = guest();
        provide(provider);
        Ask released = ask();
        String offer = offerOk(provider, released.id());
        service.workOnce();
        post(released.asker(), "/v1/requests/" + released.id() + "/select", "{\"offer_id\":\"" + offer + "\"}", key())
                .andExpect(status().isOk());
        answer(provider, matchId(released.id(), provider), "release").andExpect(status().isOk());
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        Ask timedOut = ask();
        String second = offerOk(provider, timedOut.id());
        service.workOnce();
        post(timedOut.asker(), "/v1/requests/" + timedOut.id() + "/select", "{\"offer_id\":\"" + second + "\"}", key())
                .andExpect(status().isOk());
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(21));
        service.workOnce();
        assertComponent(me(provider).path("score_breakdown"), "completion", null, 0);
        // Recomputed on both, but nothing moved, so only the two offers are in the log.
        assertThat(causes(provider)).containsExactly("offer_sent", "offer_sent");
    }

    // ---- 3. responsiveness: a decline is an answer, silence is not ------------------------

    @Test void declinesNeverLowerResponsivenessAndSilenceDoes() throws Exception {
        var provider = guest();
        provide(provider);
        for (int n = 0; n < 5; n++) {
            Ask a = ask();
            post(provider, "/v1/providers/me/inbox/" + matchId(a.id(), provider) + "/decline", "{\"reason\":\"busy\"}", null)
                    .andExpect(status().isOk());
            CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(16));
        }
        assertComponent(me(provider).path("score_breakdown"), "responsiveness", 100, 5);
        assertThat(causes(provider)).contains("match_declined");
        // An open match inside respond_by is neither answered nor silent.
        Ask open = ask();
        assertComponent(me(provider).path("score_breakdown"), "responsiveness", 100, 5);
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(6));
        service.workOnce();
        assertThat(matchId(open.id(), provider)).isNotNull();
        // 5 answered of 6 is 83.
        assertComponent(me(provider).path("score_breakdown"), "responsiveness", 83, 6);
        assertThat(jdbc.queryForObject("SELECT response_rate FROM provider_scores WHERE user_id=?", Double.class, userId(provider)))
                .isEqualTo(0.833);
        assertThat(causes(provider)).endsWith("silence_detected");
        // The provider is still New (no completed jobs), so the public score has no value.
        assertThat(me(provider).path("score").has("value")).isFalse();
        assertThat(storedTrust(provider)).isNull();
    }

    @Test void aReplyAfterRespondByIsStillSilence() throws Exception {
        var provider = guest();
        provide(provider);
        Ask declined = ask();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(6));
        post(provider, "/v1/providers/me/inbox/" + matchId(declined.id(), provider) + "/decline", "{\"reason\":\"busy\"}", null)
                .andExpect(status().isOk());
        assertThat(service.responsiveness(userId(provider))).isEqualTo(new RequestService.Responsiveness(0, 1));
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        Ask offered = ask();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(6));
        offerOk(provider, offered.id());
        assertThat(service.responsiveness(userId(provider))).isEqualTo(new RequestService.Responsiveness(0, 2));
        // The same reply inside the window is an answer.
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        Ask onTime = ask();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(4));
        offerOk(provider, onTime.id());
        assertThat(service.responsiveness(userId(provider))).isEqualTo(new RequestService.Responsiveness(1, 2));
    }

    // ---- 4. standing: suspend and reinstate ----------------------------------------------

    @Test void aSuspensionWaitsForTheProvidersAccountLockSoARacingOfferCannotSlipPast() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        var held = new java.util.concurrent.CountDownLatch(1);
        var release = new java.util.concurrent.CountDownLatch(1);
        var pool = java.util.concurrent.Executors.newFixedThreadPool(2);
        try {
            // Stands in for an offer, decline or answer in flight: they lock the account row first.
            var holder = pool.submit(() -> new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
                jdbc.queryForList("SELECT id FROM users WHERE id=? FOR UPDATE", userId(provider));
                held.countDown();
                try { release.await(); } catch (InterruptedException stop) { Thread.currentThread().interrupt(); }
            }));
            held.await();
            var suspension = pool.submit(() -> suspend(owner, provider, "suspended"));
            Thread.sleep(700);
            assertThat(suspension.isDone()).as("waits for the account lock").isFalse();
            release.countDown();
            holder.get();
            assertThat(suspension.get().path("standing").asText()).isEqualTo("suspended");
        } finally {
            release.countDown();
            pool.shutdownNow();
        }
    }

    @Test void suspendingStopsMatchingRefusesActionsWithdrawsOffersReleasesReservationsAndReinstatingRestores() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        // A live offer, a pending reservation and an open match.
        Ask offered = ask();
        String liveOffer = offerOk(provider, offered.id());
        Ask chosen = ask();
        String chosenOffer = offerOk(provider, chosen.id());
        service.workOnce();
        post(chosen.asker(), "/v1/requests/" + chosen.id() + "/select", "{\"offer_id\":\"" + chosenOffer + "\"}", key())
                .andExpect(status().isOk());
        Ask open = ask();
        String openMatch = matchId(open.id(), provider);

        JsonNode suspended = suspend(owner, provider, "suspended");
        assertThat(suspended.path("user_id").asText()).isEqualTo(userId(provider));
        assertThat(suspended.path("standing").asText()).isEqualTo("suspended");
        assertThat(suspended.path("accepting").asBoolean()).as("suspending stops accepting").isFalse();
        assertThat(suspended.path("display_name").asText()).isEqualTo("Fresh Line Studio");
        assertComponent(suspended.path("score_breakdown"), "standing", 0, 0);
        assertThat(me(provider).path("standing").asText()).isEqualTo("suspended");

        // Live offers withdrawn; the pending reservation released, so that request has no offer left.
        assertThat(jdbc.queryForObject("SELECT withdrawn_at IS NOT NULL FROM request_offers WHERE id=?", Boolean.class, liveOffer)).isTrue();
        assertThat(jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=?", String.class, chosen.id()))
                .isEqualTo("released");
        assertThat(requestStatus(chosen.id())).isEqualTo("expired");
        assertThat(json(get(offered.asker(), "/v1/requests/" + offered.id() + "/offers").andExpect(status().isOk()), "OfferList")
                .get("offers").size()).isZero();

        // Offer, decline and reservation answer are 403.
        assertThat(errorOf(sendOffer(provider, open.id()), 403).path("code").asText()).isEqualTo("forbidden");
        errorOf(post(provider, "/v1/providers/me/inbox/" + openMatch + "/decline", null, null), 403);
        errorOf(answer(provider, matchId(chosen.id(), provider), "confirm"), 403);
        assertThat(jdbc.queryForObject("SELECT declined_at IS NULL FROM request_matches WHERE match_id=?", Boolean.class, openMatch)).isTrue();

        // Never matched while suspended.
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        var other = guest();
        provide(other);
        Ask unseen = ask();
        assertThat(matchId(unseen.id(), provider)).isNull();
        assertThat(matchId(unseen.id(), other)).isNotNull();

        // The change is audited with its reason and logged against the score.
        assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='provider.standing_changed'"
                + " AND actor_role='owner' AND previous_state->>'standing'='active' AND resulting_state->>'standing'='suspended'"
                + " AND resource_id=? AND reason LIKE 'suspended:%'", Integer.class, owner.userId(), userId(provider))).isEqualTo(1);
        // The open match then went silent while suspended, which the worker logged too.
        assertThat(causes(provider)).containsExactly("offer_sent", "offer_sent", "standing_changed", "silence_detected");
        assertThat(jdbc.queryForObject("SELECT components->'standing'->>'value' FROM score_history WHERE provider_id=?"
                + " AND cause='standing_changed'", String.class, userId(provider))).isEqualTo("0");

        // Reinstated: standing 100 again, but accepting stays off until the provider turns it on.
        JsonNode active = suspend(owner, provider, "active");
        assertThat(active.path("standing").asText()).isEqualTo("active");
        assertThat(active.path("accepting").asBoolean()).isFalse();
        assertComponent(active.path("score_breakdown"), "standing", 100, 0);
        assertThat(causes(provider)).endsWith("silence_detected", "standing_changed");
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        assertThat(matchId(ask().id(), provider)).as("not accepting, so not matched").isNull();
        // The provider accepts again themselves, and is matched and may offer again.
        provide(provider);
        assertThat(me(provider).path("accepting").asBoolean()).isTrue();
        CLOCK.now = CLOCK.now.plus(Duration.ofMinutes(61));
        Ask back = ask();
        assertThat(matchId(back.id(), provider)).isNotNull();
        offerOk(provider, back.id());
    }

    @Test void standingBasisCountsDaysSinceTheProfileOrTheLastChange() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        CLOCK.now = START.plus(Duration.ofDays(12)).plus(Duration.ofHours(1));
        assertComponent(me(provider).path("score_breakdown"), "standing", 100, 12);
        suspend(owner, provider, "suspended");
        CLOCK.now = CLOCK.now.plus(Duration.ofDays(2));
        assertComponent(me(provider).path("score_breakdown"), "standing", 0, 2);
    }

    // ---- 5. the admin routes: owner only, validated, audited -----------------------------

    @Test void theProviderAdminRoutesAreOwnerOnly() throws Exception {
        var provider = guest();
        provide(provider);
        String path = "/v1/admin/providers/" + userId(provider) + "/standing";
        String body = "{\"standing\":\"suspended\",\"reason\":\"Under review.\"}";
        mvc.perform(MockMvcRequestBuilders.get("/v1/admin/providers")).andExpect(status().isUnauthorized());
        mvc.perform(MockMvcRequestBuilders.post(path).contentType(MediaType.APPLICATION_JSON).content(body))
                .andExpect(status().isUnauthorized());
        get(provider, "/v1/admin/providers").andExpect(status().isForbidden());
        post(provider, path, body, null).andExpect(status().isForbidden());
        for (PlugPrincipal refused : List.of(staffMember("owner", false), staffMember("staff", true),
                new PlugPrincipal("usr_admin-" + UUID.randomUUID(), "ses_x", Set.of(PlugPrincipal.SCOPE_ADMIN), true))) {
            errorOf(asStaff(refused, MockMvcRequestBuilders.get("/v1/admin/providers")), 403);
            errorOf(standing(refused, userId(provider), body), 403);
        }
        assertThat(me(provider).path("standing").asText()).isEqualTo("active");
    }

    @Test void standingValidatesItsBodyAndAnUnknownProviderIsNotFound() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        String id = userId(provider);
        assertThat(errorOf(standing(owner, id, "{\"standing\":\"suspended\"}"), 400).at("/details/0/code").asText()).isEqualTo("required");
        for (String bad : List.of("{\"standing\":\"suspended\",\"reason\":\"no\"}",
                "{\"standing\":\"suspended\",\"reason\":\"" + "x".repeat(301) + "\"}",
                "{\"standing\":\"suspended\",\"reason\":3}",
                "{\"standing\":\"banned\",\"reason\":\"Under review.\"}",
                "{\"reason\":\"Under review.\"}",
                "{\"standing\":\"suspended\",\"reason\":\"Under review.\",\"note\":\"x\"}",
                "[\"suspended\"]")) {
            errorOf(standing(owner, id, bad), 400);
        }
        errorOf(standing(owner, "usr_" + UUID.randomUUID(), "{\"standing\":\"suspended\",\"reason\":\"Under review.\"}"), 404);
        errorOf(standing(owner, "not-a-user", "{\"standing\":\"suspended\",\"reason\":\"Under review.\"}"), 404);
        assertThat(me(provider).path("standing").asText()).isEqualTo("active");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='provider.standing_changed'",
                Integer.class, owner.userId())).isZero();
    }

    @Test void retiredProfilesStayOutOfOwnerListingsAndStandingChanges() throws Exception {
        var owner = staffMember("owner", true);
        var provider = guest();
        provide(provider);
        String id = userId(provider);
        jdbc.update("""
                UPDATE provider_profiles SET retired_at=now(), accepting=false, base_location=NULL,
                location_precision=NULL,time_zone=NULL,travel_radius_m=NULL,business='{}'::jsonb WHERE user_id=?
                """, id);
        var page = read(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/providers")));
        assertThat(page.path("items").findValuesAsText("user_id")).doesNotContain(id);
        errorOf(standing(owner, id, "{\"standing\":\"active\",\"reason\":\"Reinstate\"}"), 404);
        assertThat(jdbc.queryForObject("SELECT accepting FROM provider_profiles WHERE user_id=?", Boolean.class, id)).isFalse();
    }

    @Autowired ProviderService providers;

    @ParameterizedTest
    @ValueSource(ints = {10, 50, 100})
    @org.springframework.transaction.annotation.Transactional
    void providerPageStatementBudget(int limit) {
        var owner = staffMember("owner", true);
        // All timestamps tie. The extra row must be the first item on the next page.
        jdbc.update("INSERT INTO users(id,account_type) SELECT 'usr_page-' || n,'guest' FROM generate_series(0,?) n", limit);
        jdbc.update("""
                INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,created_at,updated_at,business)
                SELECT 'usr_page-' || n,4828,ST_SetSRID(ST_MakePoint(-100,45),4326)::geography,
                       'coarse','America/Chicago',now(),now(),jsonb_build_object('name','Studio ' || n)
                FROM generate_series(0,?) n
                """, limit);
        jdbc.update("INSERT INTO provider_skills SELECT 'usr_page-' || n,'barber' FROM generate_series(0,?) n", limit);
        var page = ProviderReadBudget.measure("admin", limit, 5, () -> providers.list(owner, null, limit));
        assertThat(page.items()).hasSize(limit);
        assertThat(page.nextCursor()).isNotBlank();
        var next = providers.list(owner, page.nextCursor(), limit);
        assertThat(next.items().getFirst().userId()).isEqualTo("usr_page-0");
        for (var item : page.items()) {
            assertThat(item.displayName()).isEqualTo("Studio " + item.userId().substring("usr_page-".length()));
            assertThat(item.skills()).extracting(ProviderPayloads.SkillTag::tag).containsExactly("barber");
            assertThat(item.score().state()).isEqualTo("new");
        }
    }

    @Test void ownerPageKeepsEachProvidersLiveEvidenceAndOrderedCustomSkills() throws Exception {
        var owner = staffMember("owner", true);
        var experienced = guest();
        provide(experienced);
        completeJob(experienced);
        silentMatch(experienced);
        var newcomer = guest();
        post(newcomer, "/v1/providers/skills", """
                {"skill_tags":[],"custom_skills":["Kiln glazing","Chimney sweeping"],"travel_radius_m":8000,
                 "base_location":{"latitude":32.531,"longitude":-92.711,"precision":"coarse"},
                 "availability":[{"days":"every_day","from":"09:00","to":"24:00"}],"time_zone":"America/Chicago"}
                """, null).andExpect(status().isOk());
        var items = json(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/providers?limit=100"))
                .andExpect(status().isOk()), "AdminProviderPage").get("items");
        for (var provider : List.of(experienced, newcomer)) {
            var profile = me(provider);
            var item = java.util.stream.StreamSupport.stream(items.spliterator(), false)
                    .filter(row -> row.path("user_id").asText().equals(userId(provider))).findFirst().orElseThrow();
            for (String field : List.of("score", "score_breakdown", "skills", "custom_skills", "standing", "accepting",
                    "travel_radius_m", "licence_on_file", "created_at")) {
                assertThat(item.path(field)).as(field).isEqualTo(profile.path(field));
            }
            assertThat(item.path("display_name")).isEqualTo(profile.at("/business/name"));
        }
    }

    @Test void theOwnerListsProvidersInPagesAndEveryReadIsAudited() throws Exception {
        var owner = staffMember("owner", true);
        var first = guest();
        provide(first);
        CLOCK.now = START.plus(Duration.ofMinutes(1));
        var second = guest();
        provide(second);
        JsonNode page = json(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/providers?limit=1")).andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store")), "AdminProviderPage");
        assertThat(page.path("items").size()).isEqualTo(1);
        String cursor = page.path("next_cursor").asText();
        assertThat(cursor).isNotBlank();
        JsonNode next = json(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/providers?limit=1&cursor=" + cursor))
                .andExpect(status().isOk()), "AdminProviderPage");
        assertThat(next.path("items").get(0).path("user_id").asText()).isNotEqualTo(page.path("items").get(0).path("user_id").asText());
        JsonNode all = json(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/providers?limit=100")).andExpect(status().isOk()),
                "AdminProviderPage");
        assertThat(all.path("items").findValuesAsText("user_id")).contains(userId(first), userId(second));
        for (String query : List.of("?limit=0", "?limit=101", "?limit=abc", "?cursor=not-a-cursor")) {
            errorOf(asStaff(owner, MockMvcRequestBuilders.get("/v1/admin/providers" + query)), 400);
        }
        assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='admin.read' AND resource='providers'",
                Integer.class, owner.userId())).isGreaterThanOrEqualTo(3);
    }
}
