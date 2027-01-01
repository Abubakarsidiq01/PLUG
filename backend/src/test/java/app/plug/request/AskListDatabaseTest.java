package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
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
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// Contract 0.16.0 GET /v1/asks. The worker is off, so every elapsed deadline here is one it has not seen.
@Tag("database")
@SpringBootTest(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true", "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(AskListDatabaseTest.TimeConfiguration.class)
class AskListDatabaseTest {
    static final Instant START = Instant.parse("2026-10-01T20:00:00Z");
    static final MutableClock CLOCK = new MutableClock();
    static final String HERE = "{\"latitude\":32.528,\"longitude\":-92.714,\"precision\":\"coarse\"}";
    static final List<String> SCOPES = List.of("active", "past", "canceled");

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
    @Autowired PlatformTransactionManager transactions;
    private final List<String> users = new ArrayList<>();
    /// Question ids seen before the answer, so a retry sends the same body.
    private final Map<String, String> answeredWith = new HashMap<>();

    @BeforeEach void resetClock() { CLOCK.now = START; }

    @AfterEach void removeOnlyThisTestsRecords() {
        new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            for (String user : users) {
                jdbc.update("DELETE FROM request_reservations WHERE request_id IN (SELECT id FROM requests WHERE user_id=?)", user);
                for (String table : List.of("asks", "place_questions", "request_idempotency", "requests")) {
                    jdbc.update("DELETE FROM " + table + " WHERE user_id=?", user);
                }
            }
            for (String user : users) jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
            for (String user : users) jdbc.update("DELETE FROM users WHERE id=?", user);
        });
    }

    // ---- helpers -------------------------------------------------------------------------

    ResultActions send(JsonNode who, MockHttpServletRequestBuilder request) throws Exception {
        request.with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; });
        if (who != null) request.header("Authorization", "Bearer " + who.path("access_token").asText());
        return mvc.perform(request);
    }
    ResultActions post(JsonNode who, String path, String body) throws Exception {
        return send(who, MockMvcRequestBuilders.post(path).header("Idempotency-Key", "ask-list-" + UUID.randomUUID())
                .contentType(MediaType.APPLICATION_JSON).content(body));
    }
    ResultActions read(JsonNode who, String path) throws Exception { return send(who, MockMvcRequestBuilders.get(path)); }
    JsonNode json(ResultActions result) throws Exception {
        return mapper.readTree(result.andReturn().getResponse().getContentAsString());
    }
    /// A real guest session: guest scope, never upgraded.
    JsonNode guest() throws Exception {
        JsonNode session = json(post(null, "/v1/auth/guest", "{\"consent_version\":\"2026-12-29\"}").andExpect(status().isCreated()));
        assertThat(session.at("/account/scopes/0").asText()).isEqualTo("guest");
        users.add(userId(session));
        return session;
    }
    JsonNode member() throws Exception {
        JsonNode session = guest();
        jdbc.update("UPDATE users SET account_type='phone' WHERE id=?", userId(session));
        return json(post(null, "/v1/auth/refresh", "{\"refresh_token\":\"" + session.path("refresh_token").asText() + "\"}")
                .andExpect(status().isOk()));
    }
    String provider() throws Exception {
        JsonNode session = member();
        post(session, "/v1/providers/skills", "{\"skill_tags\":[\"barber\"],\"travel_radius_m\":4828,\"base_location\":" + HERE
                + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"09:00\",\"to\":\"24:00\"}],\"time_zone\":\"America/Chicago\"}")
                .andExpect(status().isOk());
        return userId(session);
    }
    static String userId(JsonNode session) { return session.at("/account/user_id").asText(); }
    String ask(JsonNode who, String text) throws Exception {
        return json(post(who, "/v1/asks", "{\"text\":\"" + text + "\",\"location\":" + HERE + ",\"time_zone\":\"America/Chicago\"}")
                .andExpect(status().isCreated())).path("ask_id").asText();
    }
    ResultActions answer(JsonNode who, String id, String value, String key) throws Exception {
        String question = json(read(who, "/v1/asks/" + id)).at("/clarification/clarification_id").asText("cla_answered");
        String clarification = answeredWith.computeIfAbsent(id, ignored -> question);
        return send(who, MockMvcRequestBuilders.post("/v1/asks/" + id + "/clarifications").header("Idempotency-Key", key)
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"clarification_id\":\"" + clarification + "\",\"value\":\"" + value + "\"}"));
    }
    JsonNode list(JsonNode who, String query) throws Exception {
        JsonNode body = json(read(who, "/v1/asks" + query).andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store")));
        ContractSchemas.validate("AskList", body);
        return body;
    }
    List<String> ids(JsonNode page) { return page.path("items").findValuesAsText("ask_id"); }
    Map<String, String> states(JsonNode who, String scope) throws Exception {
        Map<String, String> states = new LinkedHashMap<>();
        list(who, "?scope=" + scope).path("items").forEach(item -> states.put(item.path("ask_id").asText(), item.path("state").asText()));
        return states;
    }
    void assertInvalid(ResultActions result, String field) throws Exception {
        JsonNode body = json(result.andExpect(status().isBadRequest()));
        ContractSchemas.validate("Error", body);
        assertThat(body.at("/error/code").asText()).isEqualTo("validation_failed");
        assertThat(body.at("/error/details/0/field").asText()).isEqualTo(field);
        assertThat(body.at("/error/details/0/code").asText()).isEqualTo("invalid");
    }
    String insertAsk(String user, String id, String requestId, Instant createdAt) {
        jdbc.update("INSERT INTO asks(id,user_id,text,ask_type,request_id,latitude,longitude,location_precision,created_at,updated_at)"
                + " VALUES(?,?,'Barber under $35',?,?,32.528,-92.714,'coarse',?,?)", id, user,
                requestId == null ? null : "service_request", requestId, Timestamp.from(createdAt), Timestamp.from(createdAt));
        return id;
    }
    String offer(String requestId, String provider, Instant availableAt) {
        String id = "off_" + UUID.randomUUID();
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,distance_m) VALUES(?,?,'Haircut',3000,'USD',?,?,?,'confirmed','portal',?,400)",
                id, requestId, Timestamp.from(availableAt), Timestamp.from(availableAt.plus(Duration.ofMinutes(15))),
                Timestamp.from(START.minus(Duration.ofHours(6))), provider);
        return id;
    }
    /// An ask whose request holds a reservation with a real provider.
    String booked(String user, String provider, String requestStatus, String reservationStatus, Instant availableAt, Instant confirmBy) {
        String request = "req_" + UUID.randomUUID();
        Instant created = START.minus(Duration.ofHours(5));
        jdbc.update("INSERT INTO requests(id,user_id,text,status,no_result_reason,created_at,updated_at,expires_at) VALUES(?,?,?,?,?,?,?,?)",
                request, user, "Barber under $35", requestStatus, requestStatus.equals("expired") ? "not_confirmed" : null,
                Timestamp.from(created), Timestamp.from(created), Timestamp.from(START.plus(Duration.ofMinutes(30))));
        jdbc.update("INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,budget_cents,currency,"
                + "max_distance_m,latitude,longitude,precision) VALUES(?,'barber','Haircut',ARRAY['barber'],false,3500,'USD',5000,32.528,"
                + "-92.714,'coarse')", request);
        jdbc.update("INSERT INTO request_matches(request_id,provider_id,distance_m,rank_score,notified_at,replied_at,match_id)"
                + " VALUES(?,?,400,50,?,?,?)", request, provider, Timestamp.from(created), Timestamp.from(created), "mat_" + UUID.randomUUID());
        jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at,"
                + "confirmed_at,ended_at) VALUES(?,?,?,?,?,'AB23',?,?,?,?)", "rsv_" + UUID.randomUUID(), request,
                offer(request, provider, availableAt), provider, reservationStatus, Timestamp.from(confirmBy), Timestamp.from(created),
                reservationStatus.equals("confirmed") ? Timestamp.from(created) : null,
                List.of("released", "timed_out", "canceled").contains(reservationStatus) ? Timestamp.from(created) : null);
        return insertAsk(user, "ask_" + UUID.randomUUID(), request, created);
    }
    String requestOf(String askId) { return jdbc.queryForObject("SELECT request_id FROM asks WHERE id=?", String.class, askId); }

    // ---- tests ---------------------------------------------------------------------------

    @Test void aGuestSeesEveryKindOfAskInExactlyOneScopeAndDeadlinesNeedNoWorker() throws Exception {
        var guest = guest();
        assertThat(list(guest, "").path("items")).isEmpty();
        String service = ask(guest, "Barber under $35 in 30 minutes");
        CLOCK.now = START.plusSeconds(1);
        String place = ask(guest, "How long is the line at Walmart?");
        CLOCK.now = START.plusSeconds(2);
        String unclear = ask(guest, "Something");
        CLOCK.now = START.plusSeconds(3);
        String stopped = ask(guest, "Barber under $35 in 30 minutes");
        post(guest, "/v1/requests/" + requestOf(stopped) + "/cancel", "").andExpect(status().isOk());

        JsonNode active = list(guest, "");
        assertThat(ids(active)).containsExactly(unclear, place, service);
        assertThat(active.has("next_cursor")).isFalse();
        assertThat(active.at("/items/0/ask_type").isNull()).isTrue();
        assertThat(active.at("/items/1/text").asText()).isEqualTo("How long is the line at Walmart?");
        assertThat(states(guest, "active")).isEqualTo(Map.of(unclear, "draft", place, "unknown", service, "submitted"));
        assertThat(states(guest, "past")).isEmpty();
        assertThat(states(guest, "canceled")).isEqualTo(Map.of(stopped, "canceled"));

        CLOCK.now = START.plus(Duration.ofMinutes(11));
        assertThat(states(guest, "active").keySet()).containsExactly(unclear, service);
        assertThat(states(guest, "past")).isEqualTo(Map.of(place, "unknown"));

        CLOCK.now = START.plus(Duration.ofMinutes(31));
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, requestOf(service))).isEqualTo("submitted");
        assertThat(states(guest, "active")).isEmpty();
        assertThat(states(guest, "past")).isEqualTo(Map.of(unclear, "expired", service, "expired", place, "unknown"));
        assertThat(states(guest, "canceled").keySet()).containsExactly(stopped);
    }

    @Test void anAskIsNeverInBothListsOrInNeitherAndItsStateMatchesTheReopenedAsk() throws Exception {
        var owner = member();
        String provider = provider();
        String user = userId(owner);
        Instant soon = START.plus(Duration.ofMinutes(20));
        Instant past = START.minus(Duration.ofMinutes(1));

        List<String> bookings = List.of(
                booked(user, provider, "user_selected", "pending", soon, START.plus(Duration.ofMinutes(10))),
                booked(user, provider, "confirmed", "confirmed", soon, soon),
                booked(user, provider, "completed", "confirmed", START.minus(Duration.ofHours(4)), past),
                booked(user, provider, "expired", "timed_out", soon, past),
                booked(user, provider, "canceled", "canceled", soon, past));

        // Bookings does not list these until the worker settles them, so the asks list must.
        String lapsed = booked(user, provider, "user_selected", "pending", soon, past);
        String lapsedWithAnotherOffer = booked(user, provider, "user_selected", "pending", soon, past);
        offer(requestOf(lapsedWithAnotherOffer), provider(), soon);
        String finished = booked(user, provider, "confirmed", "confirmed", START.minus(Duration.ofHours(4)), past);
        jdbc.update("UPDATE request_reservations SET outcome_required=false WHERE request_id=?", requestOf(finished));
        String recovering = booked(user, provider, "ranked", "released", soon, past);
        String offersGone = booked(user, provider, "ranked", "released", soon, past);
        jdbc.update("UPDATE request_offers SET withdrawn_at=? WHERE request_id=?", Timestamp.from(past), requestOf(offersGone));
        String orphaned = booked(user, provider, "canceled", "canceled", soon, past);
        jdbc.update("UPDATE request_reservations SET offer_id=NULL WHERE request_id=?", requestOf(orphaned));

        assertThat(states(owner, "active")).isEqualTo(Map.of(lapsedWithAnotherOffer, "ranked", recovering, "ranked"));
        assertThat(states(owner, "past")).isEqualTo(Map.of(lapsed, "expired", finished, "completed", offersGone, "expired"));
        assertThat(states(owner, "canceled")).isEqualTo(Map.of(orphaned, "canceled"));
        JsonNode booked = json(read(owner, "/v1/bookings?scope=all").andExpect(status().isOk()));
        assertThat(booked.path("items").findValuesAsText("request_id"))
                .containsExactlyInAnyOrderElementsOf(bookings.stream().map(this::requestOf).toList());

        // Opening an ask settles it for real; the list had already said the same.
        for (String scope : SCOPES) {
            for (var row : states(owner, scope).entrySet()) {
                JsonNode opened = json(read(owner, "/v1/asks/" + row.getKey()).andExpect(status().isOk()));
                assertThat(opened.at("/request/status").asText()).isEqualTo(row.getValue());
            }
        }
    }

    @Test void anUntypedAskIsAnswerableForThirtyMinutesThenRefusedWithoutCreatingAnything() throws Exception {
        var owner = guest();
        String late = ask(owner, "Something");
        String answered = ask(owner, "Something");
        CLOCK.now = START.plus(Duration.ofMinutes(30)).minusMillis(1);
        assertThat(states(owner, "active")).isEqualTo(Map.of(answered, "draft", late, "draft"));
        JsonNode first = json(answer(owner, answered, "place_question", "ask-list-answer-in-time").andExpect(status().isOk()));
        assertThat(first.path("ask_type").asText()).isEqualTo("place_question");

        CLOCK.now = START.plus(Duration.ofMinutes(30));
        assertThat(states(owner, "active").keySet()).containsExactly(answered);
        assertThat(states(owner, "past")).isEqualTo(Map.of(late, "expired"));
        for (String value : List.of("barber", "place_question")) {
            JsonNode refused = json(answer(owner, late, value, "ask-list-answer-late-" + value).andExpect(status().isConflict()));
            ContractSchemas.validate("Error", refused);
            assertThat(refused.at("/error/code").asText()).isEqualTo("conflict");
            assertThat(refused.at("/error/message").asText()).isEqualTo("This ask expired. Ask again.");
            assertThat(refused.at("/error/details/0/code").asText()).isEqualTo("not_awaiting_clarification");
        }
        assertThat(jdbc.queryForMap("SELECT ask_type,request_id,place_question_id FROM asks WHERE id=?", late).values())
                .containsOnlyNulls();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM requests WHERE user_id=?", Integer.class, userId(owner))).isZero();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM place_questions WHERE user_id=?", Integer.class, userId(owner))).isEqualTo(1);
        // A retry of the answer that arrived in time still replays.
        assertThat(json(answer(owner, answered, "place_question", "ask-list-answer-in-time").andExpect(status().isOk()))).isEqualTo(first);
    }

    @Test void onlyTheCallersOwnAsksAreReturnedAndAnotherAccountsCursorIsRefused() throws Exception {
        var alice = guest();
        var bob = member();
        String hers = ask(alice, "Barber under $35 in 30 minutes");
        String his = ask(bob, "How long is the line at Walmart?");
        for (String scope : SCOPES) {
            assertThat(ids(list(alice, "?scope=" + scope))).doesNotContain(his);
            assertThat(ids(list(bob, "?scope=" + scope))).doesNotContain(hers);
        }
        assertThat(ids(list(alice, ""))).containsExactly(hers);
        assertThat(ids(list(bob, ""))).containsExactly(his);
        assertInvalid(read(alice, "/v1/asks?cursor=" + his), "cursor");
        read(null, "/v1/asks").andExpect(status().isUnauthorized());
        var staff = new PlugPrincipal(userId(bob), "ses_staff", Set.of(PlugPrincipal.SCOPE_ADMIN), true);
        mvc.perform(MockMvcRequestBuilders.get("/v1/asks").with(authentication(
                new UsernamePasswordAuthenticationToken(staff, null, List.of())))).andExpect(status().isForbidden());
        jdbc.update("UPDATE users SET status='deleted',deleted_at=now() WHERE id=?", userId(alice));
        read(alice, "/v1/asks").andExpect(status().isUnauthorized());
    }

    @Test void pagesAreNewestFirstWithTiesAndSurviveAStateChange() throws Exception {
        var owner = guest();
        List<String> expected = new ArrayList<>();
        // Two at the newest instant: the id breaks the tie.
        for (String id : List.of("ask_zz-", "ask_aa-")) {
            expected.add(insertAsk(userId(owner), id + UUID.randomUUID(), null, START.plusSeconds(30)));
        }
        for (int n = 19; n >= 0; n--) expected.add(insertAsk(userId(owner), "ask_" + UUID.randomUUID(), null, START.plusSeconds(n)));

        JsonNode first = list(owner, "");
        assertThat(ids(first)).containsExactlyElementsOf(expected.subList(0, 20));
        assertThat(first.path("next_cursor").asText()).isEqualTo(expected.get(19));
        JsonNode last = list(owner, "?cursor=" + expected.get(19));
        assertThat(ids(last)).containsExactlyElementsOf(expected.subList(20, 22));
        assertThat(last.has("next_cursor")).isFalse();

        JsonNode one = list(owner, "?limit=1");
        assertThat(ids(one)).containsExactly(expected.get(0));
        // The boundary ask leaves this scope between the two reads.
        String request = json(post(owner, "/v1/requests", "{\"text\":\"Barber under $35 in 30 minutes\",\"location\":" + HERE + "}")
                .andExpect(status().isCreated())).path("request_id").asText();
        post(owner, "/v1/requests/" + request + "/cancel", "").andExpect(status().isOk());
        jdbc.update("UPDATE asks SET ask_type='service_request',request_id=? WHERE id=?", request, expected.get(0));
        JsonNode rest = list(owner, "?cursor=" + one.path("next_cursor").asText());
        assertThat(ids(rest)).containsExactlyElementsOf(expected.subList(1, 21));
        assertThat(rest.path("next_cursor").asText()).isEqualTo(expected.get(20));
    }

    @Test void invalidParametersAreRefusedAndReadsAreLimitedPerAccount() throws Exception {
        var owner = guest();
        for (String bad : List.of("bogus", "", "ACTIVE", "all")) assertInvalid(read(owner, "/v1/asks?scope=" + bad), "scope");
        for (String bad : List.of("0", "-1", "21", "abc", "")) assertInvalid(read(owner, "/v1/asks?limit=" + bad), "limit");
        for (String bad : List.of("", "rsv_1", "ask_missing", "ask_%27")) assertInvalid(read(owner, "/v1/asks?cursor=" + bad), "cursor");
        // The 13 refusals above count too.
        for (int n = 13; n < 60; n++) read(owner, "/v1/asks").andExpect(status().isOk());
        read(owner, "/v1/asks").andExpect(status().isTooManyRequests()).andExpect(header().exists("Retry-After"));
        read(guest(), "/v1/asks").andExpect(status().isOk());
    }
}
