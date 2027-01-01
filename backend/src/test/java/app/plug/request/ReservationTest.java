package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ApiException;
import app.plug.foundation.ContractSchemas;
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
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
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
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S6: choosing an offer opens a reservation that only the provider can confirm (manual v4
/// 19.6). Contract 0.7.0: POST /v1/requests/{id}/select, RequestResource.reservation,
/// SelectionConflict. The provider decision is tested at service level (groups 7 and 8) and through
/// its contract 0.7.1 route, answerReservation (group 12). The clock is mutable and starts each
/// test at the fixed instant.
@Tag("database")
@SpringBootTest(properties = {"plug.verified-outcomes.enabled=false", "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true", "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(ReservationTest.TimeConfiguration.class)
class ReservationTest {
    static final Instant START = Instant.parse("2026-10-01T20:00:00Z");
    static final MutableClock CLOCK = new MutableClock();
    static final String BODY = "{\"text\":\"Barber under $35 in 30 minutes\","
            + "\"location\":{\"latitude\":32.528,\"longitude\":-92.714,\"precision\":\"coarse\"}}";
    static final String HERE = "{\"latitude\":32.528,\"longitude\":-92.714,\"precision\":\"coarse\"}";

    static final class MutableClock extends Clock {
        volatile Instant now = START;
        @Override public ZoneId getZone() { return ZoneOffset.UTC; }
        @Override public Clock withZone(ZoneId zone) { return this; }
        @Override public Instant instant() { return now; }
    }
    @TestConfiguration static class TimeConfiguration {
        @Bean @Primary RequestClock mutableRequestClock() { return new RequestClock(CLOCK); }
    }

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired RequestService service;
    @Autowired ReservationService reservations;
    @Autowired PlatformTransactionManager transactions;
    private final List<String> users = new ArrayList<>();

    @BeforeEach void resetClock() { CLOCK.now = START; }

    /// The worker drains 20 requests a pass; leftovers would starve later suites.
    @AfterEach void removeOnlyThisTestsRecords() {
        new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            for (String user : users) {
                jdbc.update("DELETE FROM live_blocks WHERE blocker=? OR blocked=?", user, user);
                jdbc.update("DELETE FROM account_settings WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_custom_skills WHERE user_id=?", user);
                jdbc.update("DELETE FROM request_reservations WHERE request_id IN (SELECT id FROM requests WHERE user_id=?)", user);
                jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
                jdbc.update("DELETE FROM requests WHERE user_id=?", user);
            }
            for (String user : users) jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
            for (String user : users) jdbc.update("DELETE FROM users WHERE id=?", user);
        });
    }

    // ---- helpers -------------------------------------------------------------------------

    JsonNode guest() throws Exception {
        JsonNode session = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/auth/guest").with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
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
    ResultActions post(JsonNode who, String path, String body, String key) throws Exception {
        var request = MockMvcRequestBuilders.post(path).with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content(body);
        if (who != null) request.header("Authorization", "Bearer " + who.get("access_token").asText());
        if (key != null) request.header("Idempotency-Key", key);
        return mvc.perform(request);
    }
    ResultActions read(JsonNode who, String path) throws Exception {
        return mvc.perform(get(path).with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .header("Authorization", "Bearer " + who.get("access_token").asText()));
    }
    JsonNode json(ResultActions result) throws Exception {
        JsonNode body = mapper.readTree(result.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate(body.has("error") ? "Error" : body.has("offers") ? "OfferList"
                : body.has("match_id") ? "InboxItem" : "RequestResource", body);
        return body;
    }
    String newKey() { return "reservation-test-" + UUID.randomUUID(); }
    String offerBody(String offerId) { return "{\"offer_id\":\"" + offerId + "\"}"; }
    ResultActions select(JsonNode who, String requestId, String offerId) throws Exception {
        return post(who, "/v1/requests/" + requestId + "/select", offerBody(offerId), newKey());
    }
    ResultActions cancel(JsonNode who, String requestId) throws Exception {
        return post(who, "/v1/requests/" + requestId + "/cancel", "", null);
    }
    JsonNode resource(JsonNode who, String requestId) throws Exception {
        return json(read(who, "/v1/requests/" + requestId).andExpect(status().isOk()));
    }
    JsonNode offers(JsonNode who, String requestId) throws Exception {
        return json(read(who, "/v1/requests/" + requestId + "/offers").andExpect(status().isOk())).get("offers");
    }
    /// Creates a request through the real flow and works it until it is ranked with seed offers.
    String rankedRequest(JsonNode owner) throws Exception {
        String id = json(post(owner, "/v1/requests", BODY, newKey()).andExpect(status().isCreated())).path("request_id").asText();
        for (int n = 0; n < 5; n++) service.workOnce();
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("ranked");
        assertThat(offers(owner, id).size()).isEqualTo(2);
        return id;
    }
    JsonNode errorOf(ResultActions result, int status) throws Exception {
        result.andExpect(status().is(status));
        JsonNode body = json(result);
        assertThat(body.has("error")).isTrue();
        return body.get("error");
    }
    void assertDetail(JsonNode error, String field, String code) {
        assertThat(error.at("/details/0/field").asText()).isEqualTo(field);
        assertThat(error.at("/details/0/code").asText()).isEqualTo(code);
    }
    Instant instant(JsonNode node, String pointer) { return Instant.parse(node.at(pointer).asText()); }
    Instant ts(String sql, Object... args) {
        var rows = jdbc.queryForList(sql, Timestamp.class, args);
        Timestamp value = rows.isEmpty() ? null : rows.get(0);
        return value == null ? null : value.toInstant();
    }
    String reservationStatus(String requestId) {
        return jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=?", String.class, requestId);
    }

    /// Owner with a ranked request, a provider linked to one offer and matched to the request.
    record Scene(JsonNode owner, String requestId, JsonNode offer, JsonNode other, String provider, String matchId,
            JsonNode providerSession) {}
    Scene scene() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        var providerSession = guest();
        String provider = userId(providerSession);
        post(providerSession, "/v1/providers/skills", "{\"skill_tags\":[\"barber\"],\"travel_radius_m\":4828,\"base_location\":" + HERE
                + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"09:00\",\"to\":\"24:00\"}],"
                + "\"time_zone\":\"America/Chicago\"}", null).andExpect(status().isOk());
        String matchId = "mat_" + UUID.randomUUID();
        jdbc.update("INSERT INTO request_matches(request_id,provider_id,distance_m,rank_score,notified_at,match_id) VALUES(?,?,?,?,?,?)",
                id, provider, 100, 50, Timestamp.from(START), matchId);
        jdbc.update("UPDATE request_offers SET provider_id=? WHERE id=?", provider, list.get(0).path("offer_id").asText());
        return new Scene(owner, id, list.get(0), list.get(1), provider, matchId, providerSession);
    }
    JsonNode selectOk(Scene s) throws Exception {
        return json(select(s.owner(), s.requestId(), s.offer().path("offer_id").asText()).andExpect(status().isOk()));
    }
    void assertApi(Runnable call, int status, String field, String code) {
        assertThatThrownBy(call::run).isInstanceOfSatisfying(ApiException.class, e -> {
            assertThat(e.status()).isEqualTo(status);
            if (field != null) {
                assertThat(e.details().get(0).field()).isEqualTo(field);
                assertThat(e.details().get(0).code()).isEqualTo(code);
            }
        });
    }

    // ---- 1. select happy path ------------------------------------------------------------

    @Test void selectingARankedOfferOpensAPendingReservationAwaitingTheSupplier() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var offer = offers(owner, id).get(0);
        var selected = json(select(owner, id, offer.path("offer_id").asText()).andExpect(status().isOk()));
        assertThat(selected.path("status").asText()).isEqualTo("user_selected");
        assertThat(selected.path("next_action").asText()).isEqualTo("await_supplier_confirmation");
        assertThat(selected.path("poll_after_seconds").asInt()).isEqualTo(5);
        var reservation = selected.path("reservation");
        assertThat(reservation.path("status").asText()).isEqualTo("pending");
        assertThat(reservation.path("reservation_id").asText()).startsWith("rsv_");
        assertThat(reservation.path("offer_id").asText()).isEqualTo(offer.path("offer_id").asText());
        assertThat(reservation.path("booking_ref").asText()).matches("^[2-9A-HJ-NP-Z]{4}$");
        Instant available = instant(offer, "/available_at");
        Instant floor = START.plus(Duration.ofMinutes(10));
        Instant cap = START.plus(Duration.ofMinutes(20));
        Instant expected = available.isAfter(floor) ? (available.isBefore(cap) ? available : cap) : floor;
        assertThat(instant(reservation, "/confirm_by")).isEqualTo(expected);
        assertThat(instant(reservation, "/created_at")).isEqualTo(START);
        assertThat(reservation.has("confirmed_at")).isFalse();
        assertThat(reservation.has("ended_at")).isFalse();
        assertThat(resource(owner, id).path("reservation")).isEqualTo(reservation);
    }

    /// confirm_by = min(selected_at + 20 min, max(available_at, selected_at + 10 min)), owner rule 0.7.1.
    Instant confirmByFor(Instant availableAt) throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        String offerId = offers(owner, id).get(0).path("offer_id").asText();
        // Keep the table checks: observed_at <= available_at < expires_at.
        jdbc.update("UPDATE request_offers SET observed_at=LEAST(observed_at,?),available_at=?,expires_at=GREATEST(expires_at,?) WHERE id=?",
                Timestamp.from(availableAt), Timestamp.from(availableAt), Timestamp.from(availableAt.plus(Duration.ofHours(1))), offerId);
        return instant(json(select(owner, id, offerId).andExpect(status().isOk())), "/reservation/confirm_by");
    }
    @Test void anOfferAlreadyAvailableGetsTenMinutesNotAnInstantTimeout() throws Exception {
        Instant confirmBy = confirmByFor(START.minus(Duration.ofMinutes(5)));
        assertThat(confirmBy).isEqualTo(START.plus(Duration.ofMinutes(10)));
    }
    @Test void aSlotFifteenMinutesAwayMustBeConfirmedByTheSlot() throws Exception {
        Instant slot = START.plus(Duration.ofMinutes(15));
        assertThat(confirmByFor(slot)).isEqualTo(slot);
    }
    @Test void aSlotTwoHoursAwayIsCappedAtTwentyMinutes() throws Exception {
        assertThat(confirmByFor(START.plus(Duration.ofHours(2)))).isEqualTo(START.plus(Duration.ofMinutes(20)));
    }

    // ---- 2. idempotency and validation ---------------------------------------------------

    @Test void sameKeySameBodyReplaysTheFirstAnswerAndOtherBodyIsRefused() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        String first = list.get(0).path("offer_id").asText();
        String key = newKey();
        String path = "/v1/requests/" + id + "/select";
        var created = json(post(owner, path, offerBody(first), key).andExpect(status().isOk()));
        assertThat(json(post(owner, path, offerBody(first), key).andExpect(status().isOk()))).isEqualTo(created);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_reservations WHERE request_id=?", Integer.class, id)).isEqualTo(1);
        var reused = errorOf(post(owner, path, offerBody(list.get(1).path("offer_id").asText()), key), 409);
        assertDetail(reused, "Idempotency-Key", "idempotency_key_reused");
    }

    @Test void missingIdempotencyKeyAndBadOfferIdAreValidationFailures() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        String path = "/v1/requests/" + id + "/select";
        String offer = offers(owner, id).get(0).path("offer_id").asText();
        var noKey = errorOf(post(owner, path, offerBody(offer), null), 400);
        assertDetail(noKey, "Idempotency-Key", "invalid");
        for (String bad : List.of("{\"offer_id\":\"nope\"}", "{}", "{\"offer_id\":\"off_" + "x".repeat(70) + "\"}")) {
            assertDetail(errorOf(post(owner, path, bad, newKey()), 400), "offer_id", "invalid");
        }
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("ranked");
    }

    // ---- 3. selection race ---------------------------------------------------------------

    void race(boolean sameOffer) throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        String[] offerIds = {list.get(0).path("offer_id").asText(), list.get(sameOffer ? 0 : 1).path("offer_id").asText()};
        var pool = Executors.newFixedThreadPool(2);
        var go = new CountDownLatch(1);
        List<Future<String[]>> results = new ArrayList<>();
        for (String offerId : offerIds) {
            results.add(pool.submit(() -> {
                go.await();
                var response = select(owner, id, offerId).andReturn().getResponse();
                return new String[] {String.valueOf(response.getStatus()), response.getContentAsString()};
            }));
        }
        go.countDown();
        List<String[]> done = new ArrayList<>();
        for (var future : results) done.add(future.get());
        pool.shutdown();
        assertThat(done.stream().map(r -> r[0]).sorted().toList()).containsExactly("200", "409");
        JsonNode loser = mapper.readTree(done.stream().filter(r -> r[0].equals("409")).findFirst().orElseThrow()[1]);
        ContractSchemas.validate("Error", loser);
        assertDetail(loser.get("error"), "offer_id", "already_selected");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_reservations WHERE request_id=?", Integer.class, id)).isEqualTo(1);
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("user_selected");
    }
    @Test void twoConcurrentSelectionsOfDifferentOffersLeaveExactlyOneWinner() throws Exception { race(false); }
    @Test void twoConcurrentSelectionsOfTheSameOfferLeaveExactlyOneWinner() throws Exception { race(true); }

    @Test void selectingAgainAfterWinningWithANewKeyIsAlreadySelected() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        select(owner, id, list.get(0).path("offer_id").asText()).andExpect(status().isOk());
        assertDetail(errorOf(select(owner, id, list.get(1).path("offer_id").asText()), 409), "offer_id", "already_selected");
    }

    // ---- 4. not selectable ---------------------------------------------------------------

    @Test void aRequestThatIsNotRankedCannotBeSelected() throws Exception {
        var owner = guest();
        String id = json(post(owner, "/v1/requests", BODY, newKey()).andExpect(status().isCreated())).path("request_id").asText();
        service.workOnce();
        service.workOnce();
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("awaiting_responses");
        assertDetail(errorOf(select(owner, id, "off_" + UUID.randomUUID()), 409), "request_id", "not_selectable");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_reservations WHERE request_id=?", Integer.class, id)).isZero();
    }

    // ---- 5. offer expiry -----------------------------------------------------------------

    @Test void anExpiredOfferIsNeitherListedNorSelectable() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        String dead = list.get(0).path("offer_id").asText();
        jdbc.update("UPDATE request_offers SET observed_at=?,available_at=?,expires_at=? WHERE id=?",
                Timestamp.from(START.minusSeconds(7200)), Timestamp.from(START.minusSeconds(3600)), Timestamp.from(START), dead);
        assertThat(offers(owner, id).findValuesAsText("offer_id")).doesNotContain(dead).hasSize(1);
        assertDetail(errorOf(select(owner, id, dead), 409), "offer_id", "offer_unavailable");
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("ranked");
    }

    @Test void anotherRequestsOfferIsUnavailableToThisRequest() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var other = guest();
        String foreign = offers(other, rankedRequest(other)).get(0).path("offer_id").asText();
        assertDetail(errorOf(select(owner, id, foreign), 409), "offer_id", "offer_unavailable");
    }

    // ---- 6. timeout ----------------------------------------------------------------------

    @Test void unconfirmedReservationTimesOutLazilyAndTheRequestReturnsToRankedWithTheOtherOffer() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        var selected = json(select(owner, id, list.get(0).path("offer_id").asText()).andExpect(status().isOk()));
        Instant confirmBy = instant(selected, "/reservation/confirm_by");
        CLOCK.now = confirmBy.minusSeconds(1);
        assertThat(resource(owner, id).at("/reservation/status").asText()).isEqualTo("pending");
        CLOCK.now = confirmBy;
        var after = resource(owner, id);
        assertThat(after.path("status").asText()).isEqualTo("ranked");
        assertThat(after.at("/reservation/status").asText()).isEqualTo("timed_out");
        assertThat(instant(after, "/reservation/ended_at")).isEqualTo(confirmBy);
        assertThat(after.at("/reservation").has("confirmed_at")).isFalse();
        assertThat(after.at("/progress/offers_ready").asInt()).isEqualTo(1);
        assertThat(offers(owner, id).findValuesAsText("offer_id")).containsExactly(list.get(1).path("offer_id").asText());
        assertThat(ts("SELECT withdrawn_at FROM request_offers WHERE id=?", list.get(0).path("offer_id").asText())).isNotNull();
    }

    @Test void theWorkerTimesOutAnUnconfirmedReservationWithoutAnyoneAsking() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var selected = json(select(owner, id, offers(owner, id).get(0).path("offer_id").asText()).andExpect(status().isOk()));
        Instant confirmBy = instant(selected, "/reservation/confirm_by");
        CLOCK.now = confirmBy.minusSeconds(1);
        service.workOnce();
        assertThat(reservationStatus(id)).isEqualTo("pending");
        CLOCK.now = confirmBy;
        service.workOnce();
        assertThat(reservationStatus(id)).isEqualTo("timed_out");
        assertThat(ts("SELECT ended_at FROM request_reservations WHERE request_id=?", id)).isEqualTo(confirmBy);
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)).isEqualTo("ranked");
    }

    @Test void timeoutWithNoOtherLiveOfferExpiresTheRequestAsNotConfirmed() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var list = offers(owner, id);
        var selected = json(select(owner, id, list.get(0).path("offer_id").asText()).andExpect(status().isOk()));
        jdbc.update("DELETE FROM request_offers WHERE id=?", list.get(1).path("offer_id").asText());
        CLOCK.now = instant(selected, "/reservation/confirm_by");
        var after = resource(owner, id);
        assertThat(after.path("status").asText()).isEqualTo("expired");
        assertThat(after.path("no_result_reason").asText()).isEqualTo("not_confirmed");
        assertThat(after.path("next_action").asText()).isEqualTo("show_no_result");
        assertThat(after.at("/reservation/status").asText()).isEqualTo("timed_out");
        assertThat(after.at("/progress/offers_ready").asInt()).isZero();
        assertThat(after.has("poll_after_seconds")).isFalse();
    }

    @Test void aRequestOwnExpiryDoesNotExpireAWaitingReservation() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var selected = json(select(owner, id, offers(owner, id).get(0).path("offer_id").asText()).andExpect(status().isOk()));
        Instant confirmBy = instant(selected, "/reservation/confirm_by");
        Instant requestExpiry = instant(selected, "/expires_at");
        assertThat(confirmBy).isBeforeOrEqualTo(requestExpiry);
        jdbc.update("UPDATE requests SET expires_at=? WHERE id=?", Timestamp.from(START.plusSeconds(1)), id);
        CLOCK.now = START.plusSeconds(2);
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("user_selected");
    }

    // ---- 7. confirmation only by a supplier event ----------------------------------------

    @Test void noTimerCancelOrSelectionEverConfirms() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        var selected = json(select(owner, id, offers(owner, id).get(0).path("offer_id").asText()).andExpect(status().isOk()));
        assertThat(selected.path("status").asText()).isNotEqualTo("confirmed");
        CLOCK.now = instant(selected, "/reservation/confirm_by").plusSeconds(60);
        service.workOnce();
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)).isNotEqualTo("confirmed");
        assertThat(jdbc.queryForList("SELECT status FROM request_reservations WHERE request_id=?", String.class, id)).doesNotContain("confirmed");
        var other = guest();
        String second = rankedRequest(other);
        select(other, second, offers(other, second).get(0).path("offer_id").asText()).andExpect(status().isOk());
        assertThat(json(cancel(other, second).andExpect(status().isOk())).path("status").asText()).isEqualTo("canceled");
        assertThat(reservationStatus(second)).isEqualTo("canceled");
    }

    @Test void providerConfirmBeforeConfirmByConfirmsOnceAndRepeatIsTheSameResult() throws Exception {
        var s = scene();
        selectOk(s);
        var first = reservations.decide(s.provider(), s.matchId(), "confirm");
        assertThat(reservationStatus(s.requestId())).isEqualTo("confirmed");
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("confirmed");
        assertThat(resource.path("next_action").asText()).isEqualTo("show_result");
        assertThat(resource.at("/reservation/status").asText()).isEqualTo("confirmed");
        assertThat(instant(resource, "/reservation/confirmed_at")).isEqualTo(START);
        assertThat(resource.at("/reservation").has("ended_at")).isFalse();
        assertThat(reservations.decide(s.provider(), s.matchId(), "confirm")).isEqualTo(first);
        assertApi(() -> reservations.decide(s.provider(), s.matchId(), "release"), 409, "match_id", "reservation_closed");
        assertThat(reservationStatus(s.requestId())).isEqualTo("confirmed");
    }

    @Test void providerDecisionAtOrAfterConfirmByIsClosed() throws Exception {
        var s = scene();
        Instant confirmBy = instant(selectOk(s), "/reservation/confirm_by");
        CLOCK.now = confirmBy;
        assertApi(() -> reservations.decide(s.provider(), s.matchId(), "confirm"), 409, "match_id", "reservation_closed");
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, s.requestId())).isNotEqualTo("confirmed");
        assertThat(jdbc.queryForList("SELECT status FROM request_reservations WHERE request_id=?", String.class, s.requestId()))
                .doesNotContain("confirmed");
    }

    @Test void providerDecisionOnSomeoneElsesOrMalformedMatchIsNotFound() throws Exception {
        var s = scene();
        selectOk(s);
        String stranger = userId(guest());
        assertApi(() -> reservations.decide(stranger, s.matchId(), "confirm"), 404, null, null);
        assertApi(() -> reservations.decide(s.provider(), "mat_" + UUID.randomUUID(), "confirm"), 404, null, null);
        assertApi(() -> reservations.decide(s.provider(), "not-a-match", "confirm"), 404, null, null);
        assertApi(() -> reservations.decide(s.provider(), "mat_" + "x".repeat(70), "confirm"), 404, null, null);
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
    }

    @Test void providerDecisionWithNoReservationForThatProviderIsNoReservation() throws Exception {
        var s = scene();
        assertApi(() -> reservations.decide(s.provider(), s.matchId(), "confirm"), 409, "match_id", "no_reservation");
        // The asker chose the other offer, which is not this provider's.
        select(s.owner(), s.requestId(), s.other().path("offer_id").asText()).andExpect(status().isOk());
        assertApi(() -> reservations.decide(s.provider(), s.matchId(), "confirm"), 409, "match_id", "no_reservation");
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
    }

    // ---- 8. release ----------------------------------------------------------------------

    @Test void providerReleaseEndsTheReservationWithdrawsTheOfferAndReturnsToRanked() throws Exception {
        var s = scene();
        selectOk(s);
        CLOCK.now = START.plusSeconds(30);
        var first = reservations.decide(s.provider(), s.matchId(), "release");
        assertThat(reservations.decide(s.provider(), s.matchId(), "release")).isEqualTo(first);
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("ranked");
        assertThat(resource.at("/reservation/status").asText()).isEqualTo("released");
        assertThat(instant(resource, "/reservation/ended_at")).isEqualTo(CLOCK.now);
        assertThat(resource.at("/reservation").has("confirmed_at")).isFalse();
        assertThat(resource.at("/progress/offers_ready").asInt()).isEqualTo(1);
        assertThat(offers(s.owner(), s.requestId()).findValuesAsText("offer_id"))
                .containsExactly(s.other().path("offer_id").asText());
        assertApi(() -> reservations.decide(s.provider(), s.matchId(), "confirm"), 409, "match_id", "reservation_closed");
    }

    @Test void providerReleaseWithNoOtherLiveOfferExpiresTheRequestAsNotConfirmed() throws Exception {
        var s = scene();
        selectOk(s);
        jdbc.update("DELETE FROM request_offers WHERE id=?", s.other().path("offer_id").asText());
        reservations.decide(s.provider(), s.matchId(), "release");
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("expired");
        assertThat(resource.path("no_result_reason").asText()).isEqualTo("not_confirmed");
        assertThat(resource.path("next_action").asText()).isEqualTo("show_no_result");
        assertThat(reservationStatus(s.requestId())).isEqualTo("released");
    }

    /// Contract 0.7.6 (item 12): back in ranked past its own deadline, the request expires as no_offers.
    @Test void releaseAfterTheRequestOwnExpiryWithAnotherLiveOfferExpiresAsNoOffersNotNotConfirmed() throws Exception {
        var s = scene();
        selectOk(s);
        jdbc.update("UPDATE requests SET expires_at=? WHERE id=?", Timestamp.from(START.plusSeconds(1)), s.requestId());
        CLOCK.now = START.plusSeconds(2);
        reservations.decide(s.provider(), s.matchId(), "release");
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, s.requestId())).isEqualTo("ranked");
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("expired");
        assertThat(resource.path("no_result_reason").asText()).isEqualTo("no_offers");
        assertThat(reservationStatus(s.requestId())).isEqualTo("released");
    }

    /// Contract 0.7.6 (item 12), timeout path: the pending reservation outlives the request's own deadline.
    /// no_coverage is unreachable here: an offer exists, so its seed work or match row counts as contacted.
    @Test void timeoutAfterTheRequestOwnExpiryWithAnotherLiveOfferExpiresAsNoOffersNotNotConfirmed() throws Exception {
        var s = scene();
        Instant confirmBy = instant(selectOk(s), "/reservation/confirm_by");
        jdbc.update("UPDATE requests SET expires_at=? WHERE id=?", Timestamp.from(START.plusSeconds(1)), s.requestId());
        CLOCK.now = START.plusSeconds(2);
        service.workOnce();
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
        CLOCK.now = confirmBy;
        service.workOnce();
        assertThat(reservationStatus(s.requestId())).isEqualTo("timed_out");
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, s.requestId())).isEqualTo("expired");
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("expired");
        assertThat(resource.path("no_result_reason").asText()).isEqualTo("no_offers");
        assertThat(resource.at("/reservation/status").asText()).isEqualTo("timed_out");
    }

    // ---- 9. completion -------------------------------------------------------------------

    Instant confirmedScene(Scene s) throws Exception {
        selectOk(s);
        reservations.decide(s.provider(), s.matchId(), "confirm");
        return instant(s.offer(), "/available_at");
    }
    @Test void aConfirmedBookingCompletesThreeHoursAfterTheSlotViaTheWorker() throws Exception {
        var s = scene();
        Instant slot = confirmedScene(s);
        CLOCK.now = slot.plus(Duration.ofHours(3)).minusSeconds(1);
        service.workOnce();
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, s.requestId())).isEqualTo("confirmed");
        CLOCK.now = slot.plus(Duration.ofHours(3));
        service.workOnce();
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, s.requestId())).isEqualTo("completed");
    }
    @Test void aConfirmedBookingCompletesLazilyOnRead() throws Exception {
        var s = scene();
        Instant slot = confirmedScene(s);
        CLOCK.now = slot.plus(Duration.ofHours(3)).minusSeconds(1);
        assertThat(resource(s.owner(), s.requestId()).path("status").asText()).isEqualTo("confirmed");
        CLOCK.now = slot.plus(Duration.ofHours(3));
        var done = resource(s.owner(), s.requestId());
        assertThat(done.path("status").asText()).isEqualTo("completed");
        assertThat(done.path("next_action").asText()).isEqualTo("show_result");
    }
    @Test void aBookingCanceledBeforeCompletionStaysCanceled() throws Exception {
        var s = scene();
        Instant slot = confirmedScene(s);
        assertThat(json(cancel(s.owner(), s.requestId()).andExpect(status().isOk())).path("status").asText()).isEqualTo("canceled");
        CLOCK.now = slot.plus(Duration.ofHours(4));
        service.workOnce();
        assertThat(resource(s.owner(), s.requestId()).path("status").asText()).isEqualTo("canceled");
    }

    // ---- 10. cancel ----------------------------------------------------------------------

    @Test void cancelingWithAPendingReservationCancelsBoth() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        select(owner, id, offers(owner, id).get(0).path("offer_id").asText()).andExpect(status().isOk());
        CLOCK.now = START.plusSeconds(20);
        var canceled = json(cancel(owner, id).andExpect(status().isOk()));
        assertThat(canceled.path("status").asText()).isEqualTo("canceled");
        assertThat(canceled.at("/reservation/status").asText()).isEqualTo("canceled");
        assertThat(instant(canceled, "/reservation/ended_at")).isEqualTo(CLOCK.now);
        assertThat(canceled.at("/reservation").has("confirmed_at")).isFalse();
    }

    @Test void cancelingAConfirmedReservationDropsConfirmedAtAndSetsEndedAt() throws Exception {
        var s = scene();
        confirmedScene(s);
        CLOCK.now = START.plusSeconds(60);
        var canceled = json(cancel(s.owner(), s.requestId()).andExpect(status().isOk()));
        assertThat(canceled.at("/reservation/status").asText()).isEqualTo("canceled");
        assertThat(instant(canceled, "/reservation/ended_at")).isEqualTo(CLOCK.now);
        assertThat(canceled.at("/reservation").has("confirmed_at")).isFalse();
        assertThat(ts("SELECT confirmed_at FROM request_reservations WHERE request_id=?", s.requestId()))
                .as("the stored row follows the contract too").isNull();
    }

    // ---- 11. authorization and limits ----------------------------------------------------

    @Test void selectWithoutASessionIsUnauthenticated() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        post(null, "/v1/requests/" + id + "/select", offerBody(offers(owner, id).get(0).path("offer_id").asText()), newKey())
                .andExpect(status().isUnauthorized());
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("ranked");
    }

    @Test void anotherUsersOrMalformedRequestIdIsNotFound() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        String offer = offers(owner, id).get(0).path("offer_id").asText();
        errorOf(select(guest(), id, offer), 404);
        errorOf(select(owner, "not-a-request", offer), 404);
        errorOf(select(owner, "req_" + UUID.randomUUID(), offer), 404);
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("ranked");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_reservations WHERE request_id=?", Integer.class, id)).isZero();
    }

    @Test void theEleventhSelectAttemptInAWindowIsRateLimitedWithRetryAfter() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        for (int n = 0; n < 10; n++) {
            assertDetail(errorOf(select(owner, id, "off_" + UUID.randomUUID()), 409), "offer_id", "offer_unavailable");
        }
        var result = select(owner, id, "off_" + UUID.randomUUID());
        result.andExpect(status().isTooManyRequests()).andExpect(header().exists("Retry-After"));
        var error = json(result).get("error");
        assertThat(error.path("code").asText()).isEqualTo("rate_limited");
        assertThat(error.path("retry_after_seconds").asInt()).isPositive();
    }

    // ---- 12. answerReservation: POST /v1/providers/me/inbox/{match_id}/reservation ----------

    ResultActions answer(JsonNode who, String matchId, String body) throws Exception {
        return post(who, "/v1/providers/me/inbox/" + matchId + "/reservation", body, null);
    }
    ResultActions answer(Scene s, String decision) throws Exception {
        return answer(s.providerSession(), s.matchId(), "{\"decision\":\"" + decision + "\"}");
    }
    String requestStatus(String requestId) {
        return jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, requestId);
    }

    @Test void confirmReturnsTheConfirmedInboxItemAndConfirmsTheRequest() throws Exception {
        var s = scene();
        selectOk(s);
        jdbc.update("UPDATE request_matches SET distance_m=1249 WHERE match_id=?", s.matchId());
        CLOCK.now = START.plusSeconds(40);
        var item = json(answer(s, "confirm").andExpect(status().isOk()));
        assertThat(item.path("match_id").asText()).isEqualTo(s.matchId());
        assertThat(item.path("request_id").asText()).isEqualTo(s.requestId());
        assertThat(item.path("status").asText()).isEqualTo("confirmed");
        assertThat(item.path("service_name").asText()).isNotBlank();
        assertThat(item.path("skill_tags").get(0).asText()).isEqualTo("barber");
        assertThat(item.path("currency").asText()).isEqualTo("USD");
        assertThat(item.has("budget_cents")).isTrue();
        assertThat(item.has("needed_by")).isTrue();
        assertThat(item.path("distance_m").asInt()).isEqualTo(1000);
        assertThat(instant(item, "/notified_at")).isEqualTo(START);
        assertThat(instant(item, "/respond_by")).isEqualTo(START.plus(Duration.ofMinutes(5)));
        assertThat(item.at("/offer/offer_id").asText()).isEqualTo(s.offer().path("offer_id").asText());
        assertThat(item.at("/reservation/status").asText()).isEqualTo("confirmed");
        assertThat(instant(item, "/reservation/confirmed_at")).isEqualTo(CLOCK.now);
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("confirmed");
        assertThat(resource.at("/reservation/status").asText()).isEqualTo("confirmed");
        // Repeating the same decision is 200 with the same item.
        assertThat(json(answer(s, "confirm").andExpect(status().isOk()))).isEqualTo(item);
        assertDetail(errorOf(answer(s, "release"), 409), "match_id", "reservation_closed");
        assertThat(reservationStatus(s.requestId())).isEqualTo("confirmed");
    }

    @Test void releaseReturnsNotChosenAndTheRequestReturnsToRanked() throws Exception {
        var s = scene();
        selectOk(s);
        CLOCK.now = START.plusSeconds(30);
        var item = json(answer(s, "release").andExpect(status().isOk()));
        assertThat(item.path("status").asText()).isEqualTo("not_chosen");
        assertThat(item.at("/reservation/status").asText()).isEqualTo("released");
        assertThat(instant(item, "/reservation/ended_at")).isEqualTo(CLOCK.now);
        assertThat(item.at("/offer/offer_id").asText()).as("the item still carries the withdrawn offer")
                .isEqualTo(s.offer().path("offer_id").asText());
        assertThat(json(answer(s, "release").andExpect(status().isOk()))).isEqualTo(item);
        assertThat(requestStatus(s.requestId())).isEqualTo("ranked");
        assertDetail(errorOf(answer(s, "confirm"), 409), "match_id", "reservation_closed");
    }

    @Test void confirmNeedsTheCurrentConsentButReleaseStaysOpen() throws Exception {
        var s = scene();
        selectOk(s);
        jdbc.update("UPDATE consents SET version='2026-09-01' WHERE user_id=?", s.provider());
        assertDetail(errorOf(answer(s, "confirm"), 403), "consent", "consent_required");
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
        assertThat(json(answer(s, "release").andExpect(status().isOk())).at("/reservation/status").asText()).isEqualTo("released");
    }

    @Test void releaseWithNoOtherLiveOfferExpiresTheRequestAsNotConfirmedThroughTheRoute() throws Exception {
        var s = scene();
        selectOk(s);
        jdbc.update("DELETE FROM request_offers WHERE id=?", s.other().path("offer_id").asText());
        assertThat(json(answer(s, "release").andExpect(status().isOk())).path("status").asText()).isEqualTo("not_chosen");
        var resource = resource(s.owner(), s.requestId());
        assertThat(resource.path("status").asText()).isEqualTo("expired");
        assertThat(resource.path("no_result_reason").asText()).isEqualTo("not_confirmed");
    }

    @Test void aDecisionAtConfirmByIsClosedAndTheItemIsNotChosen() throws Exception {
        var s = scene();
        CLOCK.now = instant(selectOk(s), "/reservation/confirm_by");
        assertDetail(errorOf(answer(s, "confirm"), 409), "match_id", "reservation_closed");
        // The 409 rolls back; the asker's next read settles the timeout.
        assertThat(resource(s.owner(), s.requestId()).path("status").asText()).isEqualTo("ranked");
        JsonNode item = mapper.valueToTree(service.inboxItem(s.provider(), s.matchId()));
        ContractSchemas.validate("InboxItem", item);
        assertThat(item.path("status").asText()).isEqualTo("not_chosen");
        assertThat(item.at("/reservation/status").asText()).isEqualTo("timed_out");
    }

    @Test void aDecisionOnACanceledReservationIsClosedAndTheItemIsClosed() throws Exception {
        var s = scene();
        selectOk(s);
        cancel(s.owner(), s.requestId()).andExpect(status().isOk());
        assertDetail(errorOf(answer(s, "confirm"), 409), "match_id", "reservation_closed");
        assertDetail(errorOf(answer(s, "release"), 409), "match_id", "reservation_closed");
        JsonNode item = mapper.valueToTree(service.inboxItem(s.provider(), s.matchId()));
        ContractSchemas.validate("InboxItem", item);
        assertThat(item.path("status").asText()).isEqualTo("closed");
        assertThat(item.at("/reservation/status").asText()).isEqualTo("canceled");
        assertThat(requestStatus(s.requestId())).isEqualTo("canceled");
    }

    @Test void aDecisionWithNoReservationIsNoReservation() throws Exception {
        var s = scene();
        assertDetail(errorOf(answer(s, "confirm"), 409), "match_id", "no_reservation");
        assertThat(requestStatus(s.requestId())).isEqualTo("ranked");
    }

    @Test void theRouteNeedsASession() throws Exception {
        var s = scene();
        selectOk(s);
        answer(null, s.matchId(), "{\"decision\":\"confirm\"}").andExpect(status().isUnauthorized());
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
    }

    @Test void anotherProvidersMissingOrMalformedMatchIsNotFound() throws Exception {
        var s = scene();
        selectOk(s);
        String confirm = "{\"decision\":\"confirm\"}";
        errorOf(answer(guest(), s.matchId(), confirm), 404);
        errorOf(answer(s.providerSession(), "mat_" + UUID.randomUUID(), confirm), 404);
        errorOf(answer(s.providerSession(), "not-a-match", confirm), 404);
        errorOf(answer(s.providerSession(), "mat_" + "x".repeat(70), confirm), 404);
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
    }

    @Test void aBodyThatIsNotAReservationDecisionIsAValidationFailure() throws Exception {
        var s = scene();
        selectOk(s);
        for (String bad : List.of("{}", "{\"decision\":\"confirm\",\"extra\":1}", "{\"decision\":\"maybe\"}",
                "{\"decision\":true}", "[]", "")) {
            assertDetail(errorOf(answer(s.providerSession(), s.matchId(), bad), 400), "decision", "invalid");
        }
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
    }

    @Test void theThirtyFirstDecisionInAWindowIsRateLimitedWithRetryAfter() throws Exception {
        var s = scene();
        for (int n = 0; n < 30; n++) assertDetail(errorOf(answer(s, "confirm"), 409), "match_id", "no_reservation");
        var result = answer(s, "confirm");
        result.andExpect(status().isTooManyRequests()).andExpect(header().exists("Retry-After"));
        assertThat(json(result).at("/error/code").asText()).isEqualTo("rate_limited");
    }

    // ---- 13. If-Booking-State guard on cancel --------------------------------------------

    ResultActions cancelWithState(JsonNode who, String requestId, String state) throws Exception {
        var request = MockMvcRequestBuilders.post("/v1/requests/" + requestId + "/cancel")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("");
        if (who != null) request.header("Authorization", "Bearer " + who.get("access_token").asText());
        if (state != null) request.header("If-Booking-State", state);
        return mvc.perform(request);
    }

    @Test void cancelWithMatchingIfBookingStateSucceedsForNonePendingAndConfirmed() throws Exception {
        var beforeSelect = guest();
        String rankedId = rankedRequest(beforeSelect);
        assertThat(json(cancelWithState(beforeSelect, rankedId, "none").andExpect(status().isOk()))
                .path("status").asText()).isEqualTo("canceled");

        var pending = scene();
        selectOk(pending);
        assertThat(json(cancelWithState(pending.owner(), pending.requestId(), "pending").andExpect(status().isOk()))
                .path("status").asText()).isEqualTo("canceled");
        assertThat(reservationStatus(pending.requestId())).isEqualTo("canceled");

        var confirmed = scene();
        confirmedScene(confirmed);
        assertThat(json(cancelWithState(confirmed.owner(), confirmed.requestId(), "confirmed").andExpect(status().isOk()))
                .path("status").asText()).isEqualTo("canceled");
        assertThat(reservationStatus(confirmed.requestId())).isEqualTo("canceled");
    }

    @Test void cancelWithMismatchedIfBookingStateReturnsBookingChangedWithoutMutating() throws Exception {
        var pending = scene();
        selectOk(pending);
        var pendingErr = errorOf(cancelWithState(pending.owner(), pending.requestId(), "none"), 409);
        assertThat(pendingErr.path("code").asText()).isEqualTo("conflict");
        assertDetail(pendingErr, "request_id", "booking_changed");
        assertThat(requestStatus(pending.requestId())).isEqualTo("user_selected");
        assertThat(reservationStatus(pending.requestId())).isEqualTo("pending");

        var confirmed = scene();
        confirmedScene(confirmed);
        for (String stale : List.of("pending", "none")) {
            var err = errorOf(cancelWithState(confirmed.owner(), confirmed.requestId(), stale), 409);
            assertThat(err.path("code").asText()).isEqualTo("conflict");
            assertDetail(err, "request_id", "booking_changed");
        }
        assertThat(requestStatus(confirmed.requestId())).isEqualTo("confirmed");
        assertThat(reservationStatus(confirmed.requestId())).isEqualTo("confirmed");

        var released = scene();
        selectOk(released);
        reservations.decide(released.provider(), released.matchId(), "release");
        var releaseErr = errorOf(cancelWithState(released.owner(), released.requestId(), "pending"), 409);
        assertThat(releaseErr.path("code").asText()).isEqualTo("conflict");
        assertDetail(releaseErr, "request_id", "booking_changed");
        assertThat(requestStatus(released.requestId())).isEqualTo("ranked");
        assertThat(reservationStatus(released.requestId())).isEqualTo("released");

        var timedOut = scene();
        CLOCK.now = instant(selectOk(timedOut), "/reservation/confirm_by");
        var timeoutErr = errorOf(cancelWithState(timedOut.owner(), timedOut.requestId(), "pending"), 409);
        assertThat(timeoutErr.path("code").asText()).isEqualTo("conflict");
        assertDetail(timeoutErr, "request_id", "booking_changed");
        // The 409 rolls back the lazy timeout write; the asker's next read settles it.
        assertThat(requestStatus(timedOut.requestId())).isEqualTo("user_selected");
        assertThat(reservationStatus(timedOut.requestId())).isEqualTo("pending");
        var settledTimeout = resource(timedOut.owner(), timedOut.requestId());
        assertThat(settledTimeout.path("status").asText()).isEqualTo("ranked");
        assertThat(settledTimeout.at("/reservation/status").asText()).isEqualTo("timed_out");
    }

    @Test void cancelWithInvalidIfBookingStateIsValidationFailedForOwnerAndNotFoundForOthers() throws Exception {
        var s = scene();
        selectOk(s);
        var stranger = guest();
        String unknown = "req_" + UUID.randomUUID();
        for (String bad : List.of("CONFIRMED", " pending ", "", "invalid")) {
            var ownedErr = errorOf(cancelWithState(s.owner(), s.requestId(), bad), 400);
            assertThat(ownedErr.path("code").asText()).isEqualTo("validation_failed");
            assertDetail(ownedErr, "If-Booking-State", "invalid");
            errorOf(cancelWithState(stranger, s.requestId(), bad), 404);
            errorOf(cancelWithState(s.owner(), unknown, bad), 404);
        }
        assertThat(requestStatus(s.requestId())).isEqualTo("user_selected");
        assertThat(reservationStatus(s.requestId())).isEqualTo("pending");
    }

    @Test void cancelWithoutIfBookingStateRemainsBackwardCompatible() throws Exception {
        var s = scene();
        confirmedScene(s);
        assertThat(json(cancelWithState(s.owner(), s.requestId(), null).andExpect(status().isOk()))
                .path("status").asText()).isEqualTo("canceled");
    }

    @Test void cancelOfConfirmedBookingPastThreeHoursSettlesCompletedAndIsNotCancelable() throws Exception {
        var s = scene();
        Instant slot = confirmedScene(s);
        CLOCK.now = slot.plus(Duration.ofHours(3));
        var err = errorOf(cancelWithState(s.owner(), s.requestId(), "confirmed"), 409);
        assertThat(err.path("code").asText()).isEqualTo("conflict");
        assertDetail(err, "request_id", "not_cancelable");
        // The 409 rolls back the lazy completion write; the asker's next read persists completed.
        assertThat(requestStatus(s.requestId())).isEqualTo("confirmed");
        assertThat(resource(s.owner(), s.requestId()).path("status").asText()).isEqualTo("completed");
    }

    @Test void cancelingAnAlreadyCanceledRequestReturns200IdempotentlyWithIfBookingState() throws Exception {
        var s = scene();
        selectOk(s);
        var first = json(cancelWithState(s.owner(), s.requestId(), "pending").andExpect(status().isOk()));
        assertThat(first.path("status").asText()).isEqualTo("canceled");
        for (String state : List.of("none", "pending", "confirmed")) {
            var repeat = json(cancelWithState(s.owner(), s.requestId(), state).andExpect(status().isOk()));
            assertThat(repeat.path("status").asText()).isEqualTo("canceled");
            assertThat(repeat.path("reservation")).isEqualTo(first.path("reservation"));
        }
    }

    // ---- 14. GET /v1/bookings ------------------------------------------------------------

    String providerAccount() throws Exception {
        var providerSession = guest();
        String provider = userId(providerSession);
        post(providerSession, "/v1/providers/skills", "{\"skill_tags\":[\"barber\"],\"travel_radius_m\":4828,\"base_location\":" + HERE
                + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"09:00\",\"to\":\"24:00\"}],"
                + "\"time_zone\":\"America/Chicago\"}", null).andExpect(status().isOk());
        return provider;
    }

    String insertPortalBooking(JsonNode owner, String provider, String rsvId, Instant availableAt, Instant createdAt,
            Instant confirmBy, String status) {
        String id = "req_" + UUID.randomUUID();
        String offerId = "off_" + UUID.randomUUID();
        String matchId = "mat_" + UUID.randomUUID();
        Instant expires = availableAt.plus(Duration.ofMinutes(15));
        String reqStatus = switch (status) {
            case "pending" -> "user_selected";
            case "confirmed" -> "confirmed";
            case "canceled" -> "canceled";
            case "released", "timed_out" -> "expired";
            case "completed" -> "completed";
            default -> throw new IllegalArgumentException(status);
        };
        String rsvStatus = status.equals("completed") ? "confirmed" : status;
        Timestamp confirmedAt = status.equals("confirmed") || status.equals("completed") ? Timestamp.from(createdAt.plusSeconds(10)) : null;
        Timestamp endedAt = List.of("released", "timed_out", "canceled").contains(status) ? Timestamp.from(createdAt.plusSeconds(20)) : null;
        jdbc.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at) VALUES(?,?,?,?,?,?,?)",
                id, userId(owner), "Barber under $35 in 30 minutes", reqStatus,
                Timestamp.from(createdAt), Timestamp.from(createdAt), Timestamp.from(createdAt.plus(Duration.ofMinutes(30))));
        jdbc.update("INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,"
                + "budget_cents,currency,needed_by,max_distance_m,latitude,longitude,precision)"
                + " VALUES(?,'barber','Haircut',ARRAY['barber'],false,3500,'USD',?,5000,32.528,-92.714,'coarse')",
                id, Timestamp.from(availableAt.plus(Duration.ofHours(1))));
        jdbc.update("INSERT INTO request_matches(request_id,provider_id,distance_m,rank_score,notified_at,replied_at,match_id)"
                + " VALUES(?,?,400,50,?,?,?)", id, provider, Timestamp.from(createdAt), Timestamp.from(createdAt), matchId);
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,note,distance_m)"
                + " VALUES(?,?,'Haircut',3000,'USD',?,?,?,'confirmed','portal',?,'Chair open',400)",
                offerId, id, Timestamp.from(availableAt), Timestamp.from(expires), Timestamp.from(createdAt), provider);
        jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at,confirmed_at,ended_at)"
                + " VALUES(?,?,?,?,?,?,?,?,?,?)",
                rsvId, id, offerId, provider, rsvStatus, "AB23", Timestamp.from(confirmBy), Timestamp.from(createdAt), confirmedAt, endedAt);
        if (reqStatus.equals("expired")) {
            jdbc.update("UPDATE requests SET no_result_reason='not_confirmed' WHERE id=?", id);
        }
        return id;
    }

    @Test void elapsedPortalSlotIsNeverPlacedOnHoldEvenWhenTheOfferHasNotExpired() throws Exception {
        var owner = guest();
        String id = rankedRequest(owner);
        String offerId = "off_" + UUID.randomUUID();
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,distance_m)"
                + " VALUES(?,?,'Haircut',3000,'USD',?,?,?,'confirmed','portal',?,400)",
                offerId, id, Timestamp.from(START), Timestamp.from(START.plusSeconds(900)), Timestamp.from(START), providerAccount());
        assertDetail(errorOf(select(owner, id, offerId), 409), "offer_id", "offer_unavailable");
        assertThat(resource(owner, id).path("status").asText()).isEqualTo("ranked");
    }

    JsonNode bookingsOf(JsonNode who) throws Exception {
        var res = read(who, "/v1/bookings").andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store")).andReturn().getResponse();
        JsonNode body = mapper.readTree(res.getContentAsString());
        ContractSchemas.validate("BookingList", body);
        return body;
    }

    @Test void bookingsReturnsActivePortalBookingsWithPinnedTermsAfterOfferExpiryOrWithdrawal() throws Exception {
        var owner = guest();
        String provider = providerAccount();

        String pendingId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.minusSeconds(60), START.plus(Duration.ofMinutes(10)), "pending");
        jdbc.update("UPDATE request_offers SET withdrawn_at=? WHERE request_id=?", Timestamp.from(START.minusSeconds(5)), pendingId);

        String confirmedId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.minus(Duration.ofHours(2)), START.minus(Duration.ofHours(2)).minusSeconds(60),
                START.minus(Duration.ofHours(2)), "confirmed");
        // Offer expires_at is already in the past (slot + 15m), but slot + 3h is still in the future.
        jdbc.update("UPDATE request_offers SET withdrawn_at=? WHERE request_id=?", Timestamp.from(START.minus(Duration.ofMinutes(30))), confirmedId);

        JsonNode items = bookingsOf(owner).path("items");
        assertThat(items).hasSize(2);
        assertThat(items.findValuesAsText("request_id")).containsExactly(pendingId, confirmedId);
        assertThat(items.get(0).at("/request/status").asText()).isEqualTo("user_selected");
        assertThat(items.get(0).at("/request/poll_after_seconds").asInt()).isEqualTo(5);
        assertThat(items.get(0).at("/offer/source").asText()).isEqualTo("portal");
        assertThat(items.get(0).at("/offer/price_cents").asInt()).isEqualTo(3000);
        assertThat(items.get(1).at("/request/status").asText()).isEqualTo("confirmed");
        assertThat(items.get(1).at("/request").has("poll_after_seconds")).isFalse();
        assertThat(items.get(1).at("/offer/source").asText()).isEqualTo("portal");
    }

    @Test void bookingsExcludesSeedInactiveElapsedAndOrphanedOfferReservations() throws Exception {
        var owner = guest();
        String provider = providerAccount();

        // Active seed reservation must be excluded.
        String seedId = rankedRequest(owner);
        select(owner, seedId, offers(owner, seedId).get(0).path("offer_id").asText()).andExpect(status().isOk());

        // Excluded states and elapsed windows.
        insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(), START.plus(Duration.ofMinutes(20)), START, START.plus(Duration.ofMinutes(15)), "canceled");
        insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(), START.plus(Duration.ofMinutes(20)), START, START.plus(Duration.ofMinutes(15)), "released");
        insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(), START.plus(Duration.ofMinutes(20)), START, START.plus(Duration.ofMinutes(15)), "timed_out");
        String expiredRequestId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START, START.plus(Duration.ofMinutes(15)), "pending");
        jdbc.update("UPDATE requests SET status='expired',no_result_reason='no_offers' WHERE id=?", expiredRequestId);
        insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(), START.minus(Duration.ofHours(4)), START.minus(Duration.ofHours(5)), START.minus(Duration.ofHours(4)), "completed");
        insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(), START.plus(Duration.ofMinutes(20)), START.minus(Duration.ofMinutes(20)), START, "pending");
        insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(), START.minus(Duration.ofHours(3)), START.minus(Duration.ofHours(4)), START.minus(Duration.ofHours(3)), "confirmed");

        // Null offer_id must be excluded without 500.
        String nullOfferId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START, START.plus(Duration.ofMinutes(15)), "pending");
        jdbc.update("UPDATE request_reservations SET offer_id=NULL WHERE request_id=?", nullOfferId);

        String keptId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START, START.plus(Duration.ofMinutes(15)), "pending");

        JsonNode items = bookingsOf(owner).path("items");
        assertThat(items).hasSize(1);
        assertThat(items.get(0).at("/request/request_id").asText()).isEqualTo(keptId);
    }

    @Test void bookingsIsolatesCallersAndLimitsToTwentyDescendingByCreatedAtAndId() throws Exception {
        var alice = guest();
        var bob = guest();
        String provider = providerAccount();

        insertPortalBooking(bob, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(100), START.plus(Duration.ofMinutes(15)), "pending");

        List<String> expectedIds = new ArrayList<>();
        // Insert 22 bookings: 21 distinct timestamps plus a tie on the newest timestamp to check id DESC.
        Instant newest = START.plusSeconds(21);
        String tieHigh = insertPortalBooking(alice, provider, "rsv_zzzz-" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), newest, START.plus(Duration.ofMinutes(15)), "pending");
        String tieLow = insertPortalBooking(alice, provider, "rsv_aaaa-" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), newest, START.plus(Duration.ofMinutes(15)), "pending");
        expectedIds.add(tieHigh);
        expectedIds.add(tieLow);
        for (int n = 19; n >= 0; n--) {
            expectedIds.add(insertPortalBooking(alice, provider, "rsv_" + UUID.randomUUID(),
                    START.plus(Duration.ofMinutes(20)), START.plusSeconds(n), START.plus(Duration.ofMinutes(15)), "pending"));
        }

        JsonNode page = bookingsOf(alice);
        JsonNode aliceItems = page.path("items");
        assertThat(aliceItems).hasSize(20);
        assertThat(aliceItems.findValuesAsText("request_id")).containsExactlyElementsOf(expectedIds.subList(0, 20));
        assertThat(bookingsOf(bob).path("items")).hasSize(1);
        String cursor = page.path("next_cursor").asText();
        assertThat(cursor).isEqualTo(aliceItems.at("/19/request/reservation/reservation_id").asText());
        var last = bookingsOf(alice, "/v1/bookings?cursor=" + cursor);
        assertThat(last.path("items").findValuesAsText("request_id")).containsExactlyElementsOf(expectedIds.subList(20, 22));
        assertThat(last.has("next_cursor")).isFalse();
        for (String bad : List.of(cursor, "not-a-cursor", "rsv_missing")) {
            assertDetail(errorOf(read(bob, "/v1/bookings?cursor=" + bad), 400), "cursor", "invalid");
        }

        var first = bookingsOf(alice, "/v1/bookings?limit=1");
        String tieCursor = first.path("next_cursor").asText();
        assertThat(tieCursor).startsWith("rsv_zzzz-");
        cancel(alice, tieHigh).andExpect(status().isOk());
        var second = bookingsOf(alice, "/v1/bookings?limit=1&cursor=" + tieCursor);
        assertThat(second.at("/items/0/request/request_id").asText()).isEqualTo(tieLow);
        // Exactly 20 rows remain after the second tie, with no empty continuation.
        var rest = bookingsOf(alice, "/v1/bookings?cursor=" + second.path("next_cursor").asText());
        assertThat(rest.path("items").findValuesAsText("request_id")).containsExactlyElementsOf(expectedIds.subList(2, 22));
        assertThat(rest.has("next_cursor")).isFalse();
    }

    JsonNode bookingsOf(JsonNode who, String path) throws Exception {
        var res = read(who, path).andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store")).andReturn().getResponse();
        JsonNode body = mapper.readTree(res.getContentAsString());
        ContractSchemas.validate("BookingList", body);
        return body;
    }

    @Test void bookingsSupportsPastCanceledAndAllScopesWithLimitAndEndedAt() throws Exception {
        var owner = guest();
        String provider = providerAccount();

        // Excluded seed reservation must never show up in any scope.
        String seedId = rankedRequest(owner);
        select(owner, seedId, offers(owner, seedId).get(0).path("offer_id").asText()).andExpect(status().isOk());

        String pendingId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(50), START.plus(Duration.ofMinutes(15)), "pending");
        String confirmedId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(40), START.plus(Duration.ofMinutes(15)), "confirmed");
        String completedId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.minus(Duration.ofHours(4)), START.minus(Duration.ofHours(5)), START.minus(Duration.ofHours(4)), "completed");
        jdbc.update("UPDATE request_reservations SET created_at=? WHERE request_id=?",
                Timestamp.from(START.plusSeconds(30)), completedId);
        // An earlier released reservation (from another provider) on the same completed request must not duplicate it in past/all.
        String otherProvider = providerAccount();
        String staleOffer = "off_" + UUID.randomUUID();
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,note,distance_m)"
                + " VALUES(?,?,'Haircut',3000,'USD',?,?,?,'confirmed','portal',?,'Old slot',400)",
                staleOffer, completedId, Timestamp.from(START.minus(Duration.ofHours(5))),
                Timestamp.from(START.minus(Duration.ofHours(4))), Timestamp.from(START.minus(Duration.ofHours(6))), otherProvider);
        jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at,ended_at)"
                + " VALUES(?,?,?,?, 'released','CD45',?,?,?)",
                "rsv_" + UUID.randomUUID(), completedId, staleOffer, otherProvider,
                Timestamp.from(START.minus(Duration.ofHours(5))), Timestamp.from(START.plusSeconds(1)),
                Timestamp.from(START.plusSeconds(2)));
        String releasedExpiredId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(20), START.plus(Duration.ofMinutes(15)), "released");
        String timedOutExpiredId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(10), START.plus(Duration.ofMinutes(15)), "timed_out");
        String canceledId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(5), START.plus(Duration.ofMinutes(15)), "canceled");
        String canceledAfterReleaseId = insertPortalBooking(owner, provider, "rsv_" + UUID.randomUUID(),
                START.plus(Duration.ofMinutes(20)), START.plusSeconds(3), START.plus(Duration.ofMinutes(15)), "released");
        jdbc.update("UPDATE requests SET status='canceled',no_result_reason=NULL WHERE id=?", canceledAfterReleaseId);

        // A release before a second provider's timeout must not create duplicate request IDs.
        jdbc.update("UPDATE request_offers SET request_id=? WHERE id=?", timedOutExpiredId, staleOffer);
        jdbc.update("UPDATE request_reservations SET request_id=? WHERE offer_id=?", timedOutExpiredId, staleOffer);
        assertThat(bookingsOf(owner, "/v1/bookings?scope=active").path("items").findValuesAsText("request_id"))
                .containsExactly(pendingId, confirmedId);
        JsonNode past = bookingsOf(owner, "/v1/bookings?scope=past").path("items");
        assertThat(past.findValuesAsText("request_id")).containsExactly(completedId, releasedExpiredId, timedOutExpiredId);
        var firstPast = bookingsOf(owner, "/v1/bookings?scope=past&limit=1");
        var restPast = bookingsOf(owner, "/v1/bookings?scope=past&cursor=" + firstPast.path("next_cursor").asText());
        assertThat(restPast.path("items").findValuesAsText("request_id")).containsExactly(releasedExpiredId, timedOutExpiredId);
        assertThat(past.get(0).at("/request/reservation/status").asText()).isEqualTo("confirmed");
        assertThat(past.get(1).at("/request/no_result_reason").asText()).isEqualTo("not_confirmed");
        assertThat(past.get(2).at("/request/reservation/status").asText()).isEqualTo("timed_out");
        assertThat(past.get(1).at("/request/reservation/ended_at").asText()).isNotBlank();
        assertThat(past.get(2).at("/request/reservation/ended_at").asText()).isNotBlank();

        JsonNode canceled = bookingsOf(owner, "/v1/bookings?scope=canceled").path("items");
        assertThat(canceled.findValuesAsText("request_id")).containsExactly(canceledId, canceledAfterReleaseId);
        assertThat(canceled.get(0).at("/request/reservation/ended_at").asText()).isNotBlank();

        assertThat(bookingsOf(owner, "/v1/bookings?scope=all").path("items").findValuesAsText("request_id"))
                .containsExactly(pendingId, confirmedId, completedId, releasedExpiredId, timedOutExpiredId, canceledId,
                        canceledAfterReleaseId);
        assertThat(bookingsOf(owner, "/v1/bookings?scope=all&limit=2").path("items").findValuesAsText("request_id"))
                .containsExactly(pendingId, confirmedId);
    }

    @Test void bookingsRejectsInvalidScopeAndLimitWithValidationFailed() throws Exception {
        var owner = guest();
        for (String bad : List.of("bogus", "", "ACTIVE")) {
            var err = errorOf(read(owner, "/v1/bookings?scope=" + bad), 400);
            assertThat(err.path("code").asText()).isEqualTo("validation_failed");
            assertDetail(err, "scope", "invalid");
        }
        for (String bad : List.of("0", "-1", "21", "abc", "")) {
            var err = errorOf(read(owner, "/v1/bookings?limit=" + bad), 400);
            assertThat(err.path("code").asText()).isEqualTo("validation_failed");
            assertDetail(err, "limit", "invalid");
        }
    }

    // ---- 15. P0 safety checks on select, decide and custom skills ------------------------

    @Test void selectingSuspendedRetiredOrBlockedProviderOfferIsNotSelectable() throws Exception {
        var suspended = scene();
        jdbc.update("UPDATE provider_profiles SET standing='suspended' WHERE user_id=?", suspended.provider());
        assertDetail(errorOf(select(suspended.owner(), suspended.requestId(), suspended.offer().path("offer_id").asText()), 409),
                "offer_id", "not_selectable");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_reservations WHERE request_id=?", Integer.class,
                suspended.requestId())).isZero();

        var retired = scene();
        jdbc.update("UPDATE provider_profiles SET accepting=false,base_location=NULL,location_precision=NULL,"
                + "travel_radius_m=NULL,time_zone=NULL,retired_at=? WHERE user_id=?", Timestamp.from(START), retired.provider());
        assertDetail(errorOf(select(retired.owner(), retired.requestId(), retired.offer().path("offer_id").asText()), 409),
                "offer_id", "not_selectable");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_reservations WHERE request_id=?", Integer.class,
                retired.requestId())).isZero();

        var customerBlocked = scene();
        jdbc.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", userId(customerBlocked.owner()), customerBlocked.provider());
        assertDetail(errorOf(select(customerBlocked.owner(), customerBlocked.requestId(),
                customerBlocked.offer().path("offer_id").asText()), 409), "offer_id", "not_selectable");

        var providerBlocked = scene();
        jdbc.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", providerBlocked.provider(), userId(providerBlocked.owner()));
        assertDetail(errorOf(select(providerBlocked.owner(), providerBlocked.requestId(),
                providerBlocked.offer().path("offer_id").asText()), 409), "offer_id", "not_selectable");
    }

    @Test void providerCannotConfirmPastStartOfferOrDoubleBookOverlappingSlots() throws Exception {
        var past = scene();
        String pastOffer = past.offer().path("offer_id").asText();
        Instant pastSlot = START.plus(Duration.ofMinutes(5));
        jdbc.update("UPDATE request_offers SET available_at=?,expires_at=? WHERE id=?",
                Timestamp.from(pastSlot), Timestamp.from(START.plus(Duration.ofMinutes(30))), pastOffer);
        selectOk(past);
        CLOCK.now = pastSlot;
        assertApi(() -> reservations.decide(past.provider(), past.matchId(), "confirm"), 409, "match_id", "reservation_closed");
        assertThat(reservationStatus(past.requestId())).isEqualTo("pending");

        CLOCK.now = START;
        var first = scene();
        String firstOffer = first.offer().path("offer_id").asText();
        jdbc.update("UPDATE request_offers SET available_at=?,expires_at=? WHERE id=?",
                Timestamp.from(START.plus(Duration.ofMinutes(30))), Timestamp.from(START.plus(Duration.ofMinutes(45))), firstOffer);
        selectOk(first);

        // Second request for the same provider with an overlapping slot (30m later inside 1h window).
        var secondOwner = guest();
        String secondReq = rankedRequest(secondOwner);
        String secondOffer = offers(secondOwner, secondReq).get(0).path("offer_id").asText();
        String secondMatch = ensureMatch(secondReq, first.provider());
        jdbc.update("UPDATE request_offers SET provider_id=?,available_at=?,expires_at=? WHERE id=?",
                first.provider(), Timestamp.from(START.plus(Duration.ofMinutes(60))),
                Timestamp.from(START.plus(Duration.ofMinutes(75))), secondOffer);
        select(secondOwner, secondReq, secondOffer).andExpect(status().isOk());

        // Concurrent confirms on overlapping slots: exactly one wins, the other gets 409 reservation_closed.
        var pool = Executors.newFixedThreadPool(2);
        var go = new CountDownLatch(1);
        var f1 = pool.submit(() -> {
            go.await();
            try {
                reservations.decide(first.provider(), first.matchId(), "confirm");
                return "ok";
            } catch (ApiException e) {
                return e.status() + ":" + e.details().get(0).code();
            }
        });
        var f2 = pool.submit(() -> {
            go.await();
            try {
                reservations.decide(first.provider(), secondMatch, "confirm");
                return "ok";
            } catch (ApiException e) {
                return e.status() + ":" + e.details().get(0).code();
            }
        });
        go.countDown();
        List<String> outcomes = List.of(f1.get(), f2.get());
        pool.shutdown();
        assertThat(outcomes).containsExactlyInAnyOrder("ok", "409:reservation_closed");

        // Non-overlapping slot exactly 1 hour after the winner (at +90m or +120m) is allowed.
        String winnerOffer = reservationStatus(first.requestId()).equals("confirmed") ? firstOffer : secondOffer;
        Instant winnerSlot = ts("SELECT available_at FROM request_offers WHERE id=?", winnerOffer);
        var thirdOwner = guest();
        String thirdReq = rankedRequest(thirdOwner);
        String thirdOffer = offers(thirdOwner, thirdReq).get(0).path("offer_id").asText();
        String thirdMatch = ensureMatch(thirdReq, first.provider());
        jdbc.update("UPDATE request_offers SET provider_id=?,available_at=?,expires_at=? WHERE id=?",
                first.provider(), Timestamp.from(winnerSlot.plus(Duration.ofHours(1))),
                Timestamp.from(winnerSlot.plus(Duration.ofMinutes(75))), thirdOffer);
        select(thirdOwner, thirdReq, thirdOffer).andExpect(status().isOk());
        assertThat(reservations.decide(first.provider(), thirdMatch, "confirm").reservationStatus()).isEqualTo("confirmed");
    }

    String ensureMatch(String requestId, String provider) {
        var existing = jdbc.queryForList("SELECT match_id FROM request_matches WHERE request_id=? AND provider_id=?",
                String.class, requestId, provider);
        if (!existing.isEmpty()) return existing.getFirst();
        String matchId = "mat_" + UUID.randomUUID();
        jdbc.update("INSERT INTO request_matches(request_id,provider_id,distance_m,rank_score,notified_at,match_id) VALUES(?,?,?,?,?,?)",
                requestId, provider, 100, 50, Timestamp.from(START), matchId);
        return matchId;
    }

    @Test void customSkillsBestForExcludesSuspendedRetiredAndHiddenProviders() throws Exception {
        String provider = providerAccount();
        String requester = userId(guest());
        CustomSkills skills = new CustomSkills(jdbc);
        String uniqueSkill = "Zylophone tuning";
        var prepared = skills.prepare(List.of(uniqueSkill), SkillVocabulary.load());
        skills.replace(provider, prepared);
        assertThat(skills.bestFor("Need zylophone tuning tomorrow", requester)).isPresent();

        jdbc.update("UPDATE provider_profiles SET standing='suspended' WHERE user_id=?", provider);
        assertThat(skills.bestFor("Need zylophone tuning tomorrow", requester)).isEmpty();

        jdbc.update("UPDATE provider_profiles SET standing='active' WHERE user_id=?", provider);
        jdbc.update("INSERT INTO account_settings(user_id,kind,revision,choices) VALUES(?, 'privacy', 1, '{\"profile_visible\":false}'::jsonb)",
                provider);
        assertThat(skills.bestFor("Need zylophone tuning tomorrow", requester)).isEmpty();

        jdbc.update("DELETE FROM account_settings WHERE user_id=?", provider);
        jdbc.update("UPDATE provider_profiles SET accepting=false,base_location=NULL,location_precision=NULL,"
                + "travel_radius_m=NULL,time_zone=NULL,retired_at=? WHERE user_id=?", Timestamp.from(START), provider);
        assertThat(skills.bestFor("Need zylophone tuning tomorrow", requester)).isEmpty();
    }
}
