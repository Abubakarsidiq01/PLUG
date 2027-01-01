package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneId;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicInteger;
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

@Tag("database")
// Two connections: a create that holds one while the limiter waits for another fails here at once.
@SpringBootTest(properties = {"spring.datasource.hikari.maximum-pool-size=2", "spring.datasource.hikari.minimum-idle=1",
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(ClassificationAdmissionTest.Configuration.class)
class ClassificationAdmissionTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired CountingProvider provider;
    @Autowired JdbcTemplate jdbc;
    @Autowired PlatformTransactionManager transactions;
    @Autowired IntentAdapter intent;
    @Autowired RequestService requests;
    private final java.util.List<String> users = new java.util.ArrayList<>();

    @org.junit.jupiter.api.AfterEach void removeOnlyThisTestsRecords() {
        provider.probe = () -> { };
        provider.answer = null;
        intent.withDailyLimits(2000, 200);
        new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            for (String user : users) {
                jdbc.update("DELETE FROM asks WHERE user_id=?", user);
                jdbc.update("DELETE FROM place_questions WHERE user_id=?", user);
                jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
                jdbc.update("DELETE FROM requests WHERE user_id=?", user);
                jdbc.update("DELETE FROM users WHERE id=?", user);
            }
        });
    }

    @TestConfiguration static class Configuration {
        @Bean @Primary CountingProvider countingProvider() { return new CountingProvider(); }
    }
    static class CountingProvider implements IntentAdapter.Provider {
        final AtomicInteger calls = new AtomicInteger();
        volatile Runnable probe = () -> { };
        volatile String answer;
        @Override public String extract(String text, Instant now, ZoneId zone, Duration deadline) {
            calls.incrementAndGet();
            probe.run();
            return answer;
        }
    }

    @Test void replayConflictAndRateLimitNeverInvokeTheModel() throws Exception {
        for (String path : new String[] {"/v1/asks", "/v1/requests"}) {
            var guest = guest();
            String token = guest.path("access_token").asText();
            String key = UUID.randomUUID().toString();
            int before = provider.calls.get();
            String first = send(path, token, key, "Barber under $35", 201);
            assertThat(send(path, token, key, "Barber under $35", 201)).isEqualTo(first);
            send(path, token, key, "Braids under $35", 409);
            assertThat(provider.calls.get() - before).isEqualTo(1);
            for (int i = 0; i < 9; i++) send(path, token, UUID.randomUUID().toString(), "Barber under $35", 201);
            send(path, token, UUID.randomUUID().toString(), "Barber under $35", 429);
            // Retrying an accepted mutation still works after the creation budget is used.
            assertThat(send(path, token, key, "Barber under $35", 201)).isEqualTo(first);
            assertThat(provider.calls.get() - before).isEqualTo(10);
        }
    }

    @Test void classificationDoesNotHoldTheAccountLock() throws Exception {
        for (String path : new String[] {"/v1/asks", "/v1/requests"}) {
            var guest = guest();
            var acquired = new AtomicInteger();
            provider.probe = () -> new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
                jdbc.queryForObject("SELECT id FROM users WHERE id=? FOR UPDATE NOWAIT", String.class,
                        guest.at("/account/user_id").asText());
                acquired.incrementAndGet();
            });
            try {
                send(path, guest.path("access_token").asText(), UUID.randomUUID().toString(), "Barber under $35", 201);
                assertThat(acquired.get()).isEqualTo(1);
            } finally { provider.probe = () -> { }; }
        }
    }

    @Test void parallelCreatesNeverWaitForASecondConnection() throws Exception {
        int callers = 8;
        var tokens = new java.util.ArrayList<String>();
        for (int i = 0; i < callers; i++) tokens.add(guest().path("access_token").asText());
        for (String path : new String[] {"/v1/asks", "/v1/requests"}) {
            var start = new java.util.concurrent.CyclicBarrier(callers);
            var calls = new java.util.ArrayList<java.util.concurrent.Callable<String>>();
            for (String token : tokens) {
                calls.add(() -> {
                    start.await(10, java.util.concurrent.TimeUnit.SECONDS);
                    return send(path, token, UUID.randomUUID().toString(), "Barber under $35", 201);
                });
            }
            try (var pool = java.util.concurrent.Executors.newFixedThreadPool(callers)) {
                for (var call : pool.invokeAll(calls)) assertThat(call.get()).isNotBlank();
            }
        }
    }

    @Test void aSpentOrUnreadableDailyLimitCreatesNothingAndTheSameKeyWorksLater() throws Exception {
        var counts = org.springframework.test.util.ReflectionTestUtils.getField(intent, "spending");
        for (boolean spent : new boolean[] {true, false}) {
            var guest = guest();
            String token = guest.path("access_token").asText();
            String user = guest.at("/account/user_id").asText();
            var unclear = mapper.readTree(send("/v1/asks", token, UUID.randomUUID().toString(), "Something", 201));
            var before = records(user);
            int calls = provider.calls.get();
            String key = UUID.randomUUID().toString();
            try {
                if (spent) intent.withDailyLimits(0, 200);
                else org.springframework.test.util.ReflectionTestUtils.setField(intent, "spending",
                        new app.plug.foundation.FixedWindowLimiter(new org.springframework.jdbc.datasource.DriverManagerDataSource(
                                "jdbc:postgresql://127.0.0.1:1/none")));
                for (String refused : new String[] {send("/v1/asks", token, key, "Barber under $35", 429),
                        send("/v1/requests", token, key, "Barber under $35", 429),
                        answer(unclear, token, key, "barber", 429), answer(unclear, token, key, "place_question", 429)}) {
                    var error = mapper.readTree(refused).path("error");
                    assertThat(error.path("code").asText()).isEqualTo("rate_limited");
                    // Not the per-minute limit, whose wait is never over 60 seconds.
                    if (spent) assertThat(error.path("retry_after_seconds").asInt()).isGreaterThan(3600);
                }
                requests.workOnce();
            } finally {
                intent.withDailyLimits(2000, 200);
                org.springframework.test.util.ReflectionTestUtils.setField(intent, "spending", counts);
            }
            assertThat(provider.calls.get()).isEqualTo(calls);
            assertThat(records(user)).isEqualTo(before);
            send("/v1/asks", token, key, "Barber under $35", 201);
            send("/v1/requests", token, key, "Barber under $35", 201);
            answer(unclear, token, key, "barber", 200);
        }
    }

    @Test void aRestrictedClarificationAnswerIsRefusedAndChangesNothing() throws Exception {
        var guest = guest();
        String token = guest.path("access_token").asText();
        String user = guest.at("/account/user_id").asText();
        var unclear = mapper.readTree(send("/v1/asks", token, UUID.randomUUID().toString(), "Something", 201));
        var before = records(user);
        provider.answer = ClaudeIntentProvider.DECLINED;
        String key = UUID.randomUUID().toString();
        for (String value : new String[] {"barber", "place_question"}) {
            assertThat(mapper.readTree(answer(unclear, token, key, value, 422)).at("/error/code").asText())
                    .isEqualTo("restricted_intent");
        }
        assertThat(records(user)).isEqualTo(before);
        assertThat(jdbc.queryForList("SELECT reason FROM audit_events WHERE actor_id=? AND action='request.restricted'",
                String.class, user)).containsExactly("restricted_intent:model_flagged", "restricted_intent:model_flagged");
        provider.answer = null;
        answer(unclear, token, key, "barber", 200);
    }

    @Test void aDraftRequestAnswerIsHeldBackOrRefusedAndTheSameKeyWorksLater() throws Exception {
        for (int status : new int[] {429, 422}) {
            var guest = guest();
            String token = guest.path("access_token").asText();
            String user = guest.at("/account/user_id").asText();
            var draft = mapper.readTree(send("/v1/requests", token, UUID.randomUUID().toString(), "Something", 201));
            assertThat(draft.path("status").asText()).isEqualTo("draft");
            var before = records(user);
            String key = UUID.randomUUID().toString();
            if (status == 429) intent.withDailyLimits(0, 200);
            else provider.answer = ClaudeIntentProvider.DECLINED;
            assertThat(mapper.readTree(answerRequest(draft, token, key, status)).at("/error/code").asText())
                    .isEqualTo(status == 429 ? "rate_limited" : "restricted_intent");
            requests.workOnce();
            assertThat(records(user)).isEqualTo(before);
            assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE user_id=?", String.class, user)).isEqualTo("draft");
            assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='request.restricted'",
                    Integer.class, user)).isEqualTo(status == 422 ? 1 : 0);
            intent.withDailyLimits(2000, 200);
            provider.answer = null;
            String accepted = answerRequest(draft, token, key, 200);
            assertThat(mapper.readTree(accepted).path("status").asText()).isEqualTo("submitted");
            int calls = provider.calls.get();
            assertThat(answerRequest(draft, token, key, 200)).isEqualTo(accepted);
            assertThat(provider.calls.get()).as("a replay never calls the model").isEqualTo(calls);
        }
    }

    @Test void aRequestCanceledWhileItsAnswerIsCheckedStaysCanceled() throws Exception {
        var guest = guest();
        String token = guest.path("access_token").asText();
        var draft = mapper.readTree(send("/v1/requests", token, UUID.randomUUID().toString(), "Something", 201));
        String id = draft.path("request_id").asText();
        var canceled = new AtomicInteger();
        // NOWAIT fails here at once if the answer still holds a row lock during the model call.
        provider.probe = () -> new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            jdbc.queryForObject("SELECT id FROM users WHERE id=? FOR UPDATE NOWAIT", String.class, guest.at("/account/user_id").asText());
            jdbc.queryForObject("SELECT id FROM requests WHERE id=? FOR UPDATE NOWAIT", String.class, id);
            canceled.addAndGet(jdbc.update("UPDATE requests SET status='canceled' WHERE id=?", id));
        });
        answerRequest(draft, token, UUID.randomUUID().toString(), 409);
        assertThat(canceled.get()).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)).isEqualTo("canceled");
    }

    private String answerRequest(com.fasterxml.jackson.databind.JsonNode draft, String token, String key, int expected) throws Exception {
        return mvc.perform(post("/v1/requests/" + draft.path("request_id").asText() + "/clarifications")
                .header("Authorization", "Bearer " + token).header("Idempotency-Key", key)
                .with(request -> { request.setRemoteAddr(UUID.randomUUID().toString()); return request; })
                .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(new RequestPayloads.Answer(
                        draft.at("/clarification/clarification_id").asText(), "barber"))))
                .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    @Test void answersHaveTheirOwnLimitBeforeThePaidCall() throws Exception {
        var guest = guest();
        String token = guest.path("access_token").asText();
        var unclear = mapper.readTree(send("/v1/asks", token, UUID.randomUUID().toString(), "Something", 201));
        var draft = mapper.readTree(send("/v1/requests", token, UUID.randomUUID().toString(), "Something", 201));
        intent.withDailyLimits(2000, 0);
        // Ten answers across both routes reach the network share; the eleventh stops at the account's own limit.
        for (int i = 0; i < 10; i++) {
            String held = i % 2 == 0 ? answer(unclear, token, UUID.randomUUID().toString(), "barber", 429)
                    : answerRequest(draft, token, UUID.randomUUID().toString(), 429);
            assertThat(mapper.readTree(held).at("/error/retry_after_seconds").asInt()).isGreaterThan(3600);
        }
        for (String own : new String[] {answer(unclear, token, UUID.randomUUID().toString(), "barber", 429),
                answerRequest(draft, token, UUID.randomUUID().toString(), 429)}) {
            assertThat(mapper.readTree(own).at("/error/retry_after_seconds").asInt()).isLessThanOrEqualTo(60);
        }
    }

    /// Everything an ask could leave behind: the asks themselves, what they became, replay keys and outreach.
    private java.util.List<Object> records(String user) {
        var found = new java.util.ArrayList<Object>(jdbc.queryForList("SELECT * FROM asks WHERE user_id=?", user).stream()
                .map(Object::toString).toList());
        for (String table : new String[] {"requests", "place_questions", "request_idempotency"}) {
            found.add(jdbc.queryForObject("SELECT count(*) FROM " + table + " WHERE user_id=?", Integer.class, user));
        }
        for (String table : new String[] {"request_matches", "sms_outbox"}) {
            found.add(jdbc.queryForObject("SELECT count(*) FROM " + table, Integer.class));
        }
        return found;
    }

    private String answer(com.fasterxml.jackson.databind.JsonNode ask, String token, String key, String value, int expected)
            throws Exception {
        return mvc.perform(post("/v1/asks/" + ask.path("ask_id").asText() + "/clarifications")
                .header("Authorization", "Bearer " + token).header("Idempotency-Key", key)
                .with(request -> { request.setRemoteAddr(UUID.randomUUID().toString()); return request; })
                .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(new RequestPayloads.Answer(
                        ask.at("/clarification/clarification_id").asText(), value))))
                .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    private com.fasterxml.jackson.databind.JsonNode guest() throws Exception {
        var result = mapper.readTree(mvc.perform(post("/v1/auth/guest")
                .with(request -> { request.setRemoteAddr(UUID.randomUUID().toString()); return request; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"consent_version\":\"2026-12-29\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        users.add(result.at("/account/user_id").asText());
        jdbc.update("UPDATE users SET account_type='phone' WHERE id=?", result.at("/account/user_id").asText());
        result = mapper.readTree(mvc.perform(post("/v1/auth/refresh")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"refresh_token\":\"" + result.path("refresh_token").asText() + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        return result;
    }
    private String send(String path, String token, String key, String text, int expected) throws Exception {
        var body = mapper.createObjectNode().put("text", text).put("time_zone", "America/Chicago");
        body.putObject("location").put("latitude", 32.528).put("longitude", -92.714).put("precision", "coarse");
        return mvc.perform(post(path).header("Authorization", "Bearer " + token).header("Idempotency-Key", key)
                .with(request -> { request.setRemoteAddr(UUID.randomUUID().toString()); return request; })
                .contentType(MediaType.APPLICATION_JSON).content(body.toString()))
                .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }
}
