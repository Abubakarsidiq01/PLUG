package app.plug.livecheck;

import app.plug.livecheck.LiveCheckPolicy;
import app.plug.livecheck.LivePlaceReader;
import app.plug.livecheck.PlaceWebFeed;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.transaction.annotation.Transactional;

@Tag("database")
@SpringBootTest(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.live-checks.enabled=true", "plug.identity.pepper=phase4-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Transactional
class LiveCheckDatabaseTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired PlaceWebFeed feed;
    @Autowired JdbcTemplate db;
    final String place = "plc_" + UUID.randomUUID();
    final String path = "/v1/live-checks";

    String guest(boolean member) throws Exception {
        var session = send(post("/v1/auth/guest").content("{\"consent_version\":\"2026-12-29\"}"), null, 201);
        if (member) db.update("UPDATE users SET account_type='apple' WHERE id=?", session.at("/account/user_id").asText());
        return session.get("access_token").asText();
    }

    JsonNode send(MockHttpServletRequestBuilder request, String token, int code) throws Exception {
        if (token != null) request.header("Authorization", "Bearer " + token);
        var response = mvc.perform(request.contentType("application/json").with(r -> {
            r.setRemoteAddr(UUID.randomUUID().toString());
            return r;
        })).andExpect(status().is(code)).andReturn().getResponse();
        if (code == 429) assertThat(response.getHeader("Retry-After")).isNotEmpty();
        return mapper.readTree(response.getContentAsByteArray());
    }

    void feedParking() throws Exception {
        feed.replace(mapper.writeValueAsBytes(java.util.List.of(java.util.Map.of(
                "place_id", place, "topic", "parking", "headline", "Garage listed",
                "summary", "The published guide lists a garage.", "source_name", "Demo guide",
                "retrieved_at", java.time.Instant.now().minusSeconds(60).toString()))));
    }

    @org.junit.jupiter.api.AfterEach
    void resetFeed() { feed.replace(new byte[0]); }

    void approve() {
        db.update("INSERT INTO places(id,name,address,category,location) VALUES(?,'Demo','Test','barber',ST_Point(-97,30,4326)::geography)", place);
        db.update("INSERT INTO live_places VALUES(?,true)", place);
    }

    JsonNode start(String token, String key, String topic, int status) throws Exception {
        return send(post(path).header("Idempotency-Key", key)
                .content("{\"place_id\":\"" + place + "\",\"topic\":\"" + topic + "\"}"), token, status);
    }

    @Test
    void trendsSuppressSparseHoursAndSeparateTopics() throws Exception {
        approve();
        String token = guest(false);
        String url = path + "/trends?place_id=" + place + "&topic=line";
        send(get(url), null, 401);
        send(get(path + "/trends?place_id=" + place + "&topic=open"), token, 400);
        for (int n = 1; n <= 3; n++) {
            var session = send(post("/v1/auth/guest").content("{\"consent_version\":\"2026-12-29\"}"), null, 201);
            String scout = session.at("/account/user_id").asText();
            String id = UUID.randomUUID().toString();
            db.update("INSERT INTO live_checks(id,requester,place_id,topic,started_at,expires_at) VALUES(?,?,?,'line',now(),now())",
                    id, scout, place);
            db.update("""
                    INSERT INTO scout_tasks(id,check_id,scout,invited_at,answered_at,reply,initials)
                    VALUES(?,?,?,now(),date_trunc('day',now(),'UTC') - ? * interval '1 day' + interval '14 hours',?,'AB')
                    """, id, id, scout, n, List.of("none","1-5","31+").get(n - 1));
            if (n < 3) assertThat(send(get(url), token, 200).get("hours").size()).isZero();
        }
        var result = send(get(url), token, 200);
        ContractSchemas.validate("PlaceTrends", result);
        assertThat(result.at("/hours/0/hour_utc").asInt()).isEqualTo(14);
        assertThat(result.at("/hours/0/option").asText()).isEqualTo("1-5");
        assertThat(send(get(url.replace("topic=line", "topic=busy")), token, 200).get("hours").size()).isZero();
        db.update("UPDATE scout_tasks SET canceled=true WHERE check_id IN (SELECT id FROM live_checks WHERE place_id=?)", place);
        assertThat(send(get(url), token, 200).get("hours").size()).isZero();
    }

    @Test
    void admissionsAndOwnership() throws Exception {
        String user = guest(false);
        String other = guest(false);
        String key = UUID.randomUUID().toString();
        start(user, key, "busy", 404);
        approve();
        var first = start(user, key, "busy", 201);
        ContractSchemas.validate("LiveCheck", first);
        String url = path + "/" + first.get("check_id").asText();
        send(get(url), other, 404);
        send(get("/v1/scout/tasks"), user, 403);
        start(user, UUID.randomUUID().toString(), "busy", 409);
        send(post(url + "/stop").header("Idempotency-Key", key), user, 200);
        for (String topic : new String[]{"line", "open", "parking"}) start(user, UUID.randomUUID().toString(), topic, 201);
        assertThat(start(user, key, "busy", 201)).isEqualTo(first);
        start(user, UUID.randomUUID().toString(), "busy", 429);
        start(other, key, "busy", 201);
    }

    @Test void scoutBatchHonorsCapsAndOpensOnce() throws Exception {
        approve();
        String scout = guest(true);
        send(put("/v1/scout/preferences").content("""
                {"enabled":true,"initials":"AB","latitude":30,"longitude":-97}
                """), scout, 200);
        for (int n = 0; n < 3; n++) {
            var check = start(guest(false), UUID.randomUUID().toString(), "busy", 201);
            assertThat(check.at("/progress/notified").asInt()).isEqualTo(n < 2 ? 1 : 0);
        }
        for (int read = 0; read < 2; read++) {
            var tasks = send(get("/v1/scout/tasks"), scout, 200).get("tasks");
            assertThat(tasks.size()).isEqualTo(2);
            for (var task : tasks) {
                assertThat(db.queryForObject("SELECT count(*) FROM live_events WHERE resource_id=? AND outcome='opened'",
                        Integer.class, task.get("task_id").asText())).isOne();
            }
        }
    }

    @Test void scoutBatchSkipsFullDailyQuotasAndStopsAtFive() throws Exception {
        approve();
        db.update("INSERT INTO users(id,account_type) SELECT 'usr_batch'||n,'phone' FROM generate_series(1,50)n");
        db.update("INSERT INTO scout_preferences(user_id,enabled,initials,available_until)"
                + " SELECT 'usr_batch'||n,true,'AB',now()+interval '1 hour' FROM generate_series(1,50)n");
        db.update("INSERT INTO scout_presence SELECT 'usr_batch'||n,?,now()+interval '1 hour' FROM generate_series(1,50)n", place);
        db.update("INSERT INTO live_checks(id,requester,place_id,topic,started_at,expires_at)"
                + " SELECT 'chk_batch'||n,'usr_batch1',?,'busy',now()-interval '3 hours',now()-interval '2 hours'"
                + " FROM generate_series(1,6)n", place);
        db.update("INSERT INTO scout_tasks(id,check_id,scout,invited_at)"
                + " SELECT 'tsk_'||gen_random_uuid(),'chk_batch'||n,'usr_batch'||m,now()-interval '3 hours'"
                + " FROM generate_series(1,6)n CROSS JOIN generate_series(1,50)m");
        for (int n = 0; n < 5; n++) {
            String requester = guest(false);
            long begin = System.nanoTime();
            var check = start(requester, UUID.randomUUID().toString(), "busy", 201);
            System.out.println("B9 quota micros=" + (System.nanoTime() - begin) / 1000);
            assertThat(check.at("/progress/notified").asInt()).isZero();
        }
        db.update("UPDATE scout_tasks SET invited_at=now()-interval '25 hours' WHERE check_id LIKE 'chk_batch%'");
        assertThat(start(guest(false), UUID.randomUUID().toString(), "busy", 201).at("/progress/notified").asInt()).isEqualTo(5);
    }

    @Test
    void assignmentReceiptAndEvidence() throws Exception {
        approve();
        String user = guest(false);
        String scout = guest(true);
        String key = UUID.randomUUID().toString();
        send(put("/v1/scout/preferences").content("{\"enabled\":true,\"initials\":\"AB\",\"latitude\":30,\"longitude\":-97}"), scout, 200);
        assertThat(send(get("/v1/scout/preferences"), scout, 200).get("available_until").isTextual()).isTrue();
        var check = start(user, key, "parking", 201);
        assertThat(check.at("/progress/notified").asInt()).isOne();
        var task = send(get("/v1/scout/tasks"), scout, 200).at("/tasks/0");
        ContractSchemas.validate("ScoutTask", task);
        String url = "/v1/scout/tasks/" + task.get("task_id").asText() + "/answer";
        String reply = "{\"topic\":\"parking\",\"option\":\"easy\"}";
        for (int i = 0; i < 2; i++) {
            var receipt = send(post(url).header("Idempotency-Key", key).content(reply), scout, 201);
            ContractSchemas.validate("ScoutReceipt", receipt);
            assertThat(receipt.get("credits_awarded").asInt()).isOne();
        }
        assertThat(db.queryForObject("SELECT count(*) FROM scout_credits WHERE task_id=?", Integer.class, task.get("task_id").asText())).isOne();
        send(post(url).header("Idempotency-Key", UUID.randomUUID()).content(reply), scout, 409);
        var result = send(get("/v1/now").param("place_id",place).param("topic","parking"), user, 200);
        ContractSchemas.validate("NowResult", result);
        assertThat(result.at("/answer/value").asText()).isEqualTo("Easy");
        feedParking();
        var reused = ask(user, "Is parking easy at Demo right now?");
        // The history row never contradicts the answer behind it.
        var listed = send(get("/v1/asks"), user, 200);
        ContractSchemas.validate("AskList", listed);
        assertThat(listed.at("/items/0/state")).isEqualTo(reused.get("status"));
        assertThat(listed.at("/items/0/state").asText()).isEqualTo("answered");
        assertThat(reused.get("web_answer").isNull()).isTrue();
        assertThat(reused.at("/answer/value").asText()).isEqualTo("Easy");
        assertThat(reused.at("/progress/notified").asInt()).isZero();
        assertThat(db.queryForObject("SELECT count(*) FROM live_checks WHERE place_id=?", Integer.class, place)).isOne();
        start(user, UUID.randomUUID().toString(), "busy", 201);
        send(put("/v1/scout/preferences").content("{\"enabled\":false}"), scout, 200);
        assertThat(send(get("/v1/scout/tasks"), scout, 200).get("tasks")).isEmpty();
        assertThat(send(get("/v1/scout/preferences"), scout, 200).get("available_until").isNull()).isTrue();
    }

    @Test
    void onlyNearbyScoutsGetInvitesAndHourlyCapIncludesSkippedTasks() throws Exception {
        approve();
        String user = guest(false);
        String farScout = guest(true);
        String scout = guest(true);
        String preference = "{\"enabled\":true,\"initials\":\"AB\",\"latitude\":30,\"longitude\":-97}";
        send(put("/v1/scout/preferences").content(preference.replace("-97", "-95")), farScout, 200);
        assertThat(start(user, UUID.randomUUID().toString(), "line", 201).at("/progress/notified").asInt()).isZero();
        send(put("/v1/scout/preferences").content(preference), scout, 200);
        for (String topic : new String[]{"busy","open"}) {
            var check = start(user, UUID.randomUUID().toString(), topic, 201);
            assertThat(check.at("/progress/notified").asInt()).isOne();
            var task = send(get("/v1/scout/tasks"), scout, 200).at("/tasks/0");
            var receipt = send(post("/v1/scout/tasks/" + task.get("task_id").asText() + "/answer")
                    .header("Idempotency-Key", UUID.randomUUID())
                    .content("{\"topic\":\"" + topic + "\",\"option\":\"skip\"}"), scout, 201);
            assertThat(receipt.get("credits_awarded").asInt()).isZero();
        }
        assertThat(start(user, UUID.randomUUID().toString(), "parking", 201).at("/progress/notified").asInt()).isZero();
        assertThat(send(get("/v1/now").param("place_id",place).param("topic","busy"), user, 200)
                .get("status").asText()).isEqualTo("unknown");
    }

    @Test
    void samePlaceSecondCreditDeniedAndExpiredCheckResolvesOnRead() throws Exception {
        approve();
        String user = guest(false);
        String scout = guest(true);
        send(put("/v1/scout/preferences").content("{\"enabled\":true,\"initials\":\"XY\",\"latitude\":30,\"longitude\":-97}"), scout, 200);
        for (int i = 0; i < 2; i++) {
            String topic = i == 0 ? "open" : "busy";
            var check = start(user, UUID.randomUUID().toString(), topic, 201);
            String id = check.get("check_id").asText();
            String task = send(get("/v1/scout/tasks"), scout, 200).at("/tasks/0/task_id").asText();
            var receipt = send(post("/v1/scout/tasks/" + task + "/answer").header("Idempotency-Key", UUID.randomUUID())
                    .content("{\"topic\":\"" + topic + "\",\"option\":\"" + topic + "\"}"), scout, 201);
            assertThat(receipt.get("credits_awarded").asInt()).isEqualTo(1 - i);
            db.update("UPDATE live_checks SET expires_at=now()-interval '1 second' WHERE id=?", id);
            var closed = send(get(path + "/" + id), user, 200);
            ContractSchemas.validate("LiveCheck", closed);
            assertThat(closed.at("/result/answer/truth_label").asText()).isEqualTo("confirmed");
            db.update("UPDATE scout_tasks SET answered_at=now()-interval '31 minutes' WHERE id=?", task);
            assertThat(send(get(path + "/" + id), user, 200).at("/result/status").asText()).isEqualTo("unknown");
        }
    }

    private JsonNode ask(String user, String text) throws Exception {
        var result = send(post("/v1/asks").header("Idempotency-Key", UUID.randomUUID()).content("""
                {"text":"%s","location":{"latitude":30,"longitude":-97,"precision":"coarse"},"time_zone":"America/Chicago"}
                """.formatted(text)), user, 201);
        ContractSchemas.validate("AskResult", result);
        return result.get("place_question");
    }

    @Test
    void askReadsOnlyApprovedUniquePlacesWithoutStartingChecks() throws Exception {
        String user = guest(false);
        String question = "Is parking easy at Demo right now?";
        assertThat(ask(user, question).has("live_context")).isFalse();
        approve();
        var matched = ask(user, question);
        assertThat(matched.at("/live_context/places/0/place_id").asText()).isEqualTo(place);
        assertThat(matched.at("/live_context/topic").asText()).isEqualTo("parking");
        String other = "plc_" + UUID.randomUUID();
        db.update("INSERT INTO places(id,name,address,category,location) VALUES(?,'Demo','Other','barber',ST_Point(-96,30,4326)::geography)", other);
        db.update("INSERT INTO live_places(place_id,approved) VALUES(?,true)", other);
        assertThat(ask(user, question).at("/live_context/places")).isEmpty();
        start(user, UUID.randomUUID().toString(), "parking", 404);
        db.update("UPDATE live_places SET branch_label='North' WHERE place_id=?", other);
        db.update("UPDATE live_places SET branch_label='South' WHERE place_id=?", place);
        var ambiguous = ask(user, question);
        assertThat(ambiguous.at("/live_context/places")).hasSize(2);
        assertThat(ambiguous.at("/live_context/places/0/name").asText()).isEqualTo("Demo · North");
        assertThat(ambiguous.get("answer").isNull()).isTrue();
        assertThat(db.queryForObject("SELECT count(*) FROM live_checks WHERE place_id IN (?,?)", Integer.class, place, other)).isZero();
    }

    @Test
    void onlyLatestReportFromEachScoutCountsAndDisagreementIsUnknown() throws Exception {
        approve();
        String user = guest(false);
        String scout = guest(true);
        String preference = "{\"enabled\":true,\"initials\":\"AB\",\"latitude\":30,\"longitude\":-97}";
        send(put("/v1/scout/preferences").content(preference), scout, 200);
        for (String option : new String[]{"easy", "full"}) {
            String check = start(user, UUID.randomUUID().toString(), "parking", 201).get("check_id").asText();
            String task = send(get("/v1/scout/tasks"), scout, 200).at("/tasks/0/task_id").asText();
            send(post("/v1/scout/tasks/" + task + "/answer").header("Idempotency-Key", UUID.randomUUID())
                    .content("{\"topic\":\"parking\",\"option\":\"" + option + "\"}"), scout, 201);
            send(post(path + "/" + check + "/stop").header("Idempotency-Key", UUID.randomUUID()), user, 200);
        }
        feedParking();
        var reader = new LivePlaceReader(db, feed);
        assertThat(feed.lookup(place, LiveCheckPolicy.Topic.parking, java.time.Instant.now())).isNotNull();
        var current = reader.evidence(place, LiveCheckPolicy.Topic.parking, java.time.Instant.now(), true);
        assertThat(current.answer().value()).isEqualTo("Full");
        assertThat(current.webAnswer()).isNull();
        var latest = ask(user, "Is parking easy at Demo?");
        assertThat(latest.at("/answer/value").asText()).isEqualTo("Full");
        assertThat(latest.at("/answer/sources")).hasSize(1);
        String second = guest(true);
        send(put("/v1/scout/preferences").content(preference.replace("AB", "CD")), second, 200);
        start(user, UUID.randomUUID().toString(), "parking", 201);
        String task = send(get("/v1/scout/tasks"), second, 200).at("/tasks/0/task_id").asText();
        send(post("/v1/scout/tasks/" + task + "/answer").header("Idempotency-Key", UUID.randomUUID())
                .content("{\"topic\":\"parking\",\"option\":\"easy\"}"), second, 201);
        var conflict = ask(user, "Is parking easy at Demo?");
        assertThat(conflict.get("status").asText()).isEqualTo("unknown");
        assertThat(conflict.get("answer").isNull()).isTrue();
        var unresolved = reader.evidence(place, LiveCheckPolicy.Topic.parking, java.time.Instant.now(), true);
        assertThat(unresolved.answer()).isNull();
        assertThat(unresolved.webAnswer()).isNull();
    }

    @Test
    void fallbackRequiresAnUnansweredClosedWindowAndNeverBecomesHuman() throws Exception {
        approve();
        feedParking();
        String user = guest(false);
        var check = start(user, UUID.randomUUID().toString(), "parking", 201);
        String id = check.get("check_id").asText();
        assertThat(check.get("result").isNull()).isTrue();
        assertThat(send(get("/v1/now").param("place_id", place).param("topic","parking"), user, 200)
                .get("web_answer").isNull()).isTrue();
        db.update("UPDATE live_checks SET expires_at=now()-interval '1 second' WHERE id=?", id);
        var closed = send(get(path + "/" + id), user, 200);
        ContractSchemas.validate("LiveCheck", closed);
        assertThat(closed.at("/result/status").asText()).isEqualTo("unknown");
        assertThat(closed.at("/result/answer").isNull()).isTrue();
        assertThat(closed.at("/result/web_answer/truth_label").asText()).isEqualTo("not_verified");
        assertThat(closed.at("/result/web_answer/verified").booleanValue()).isFalse();
        assertThat(closed.at("/result/web_answer/source_name").asText()).isEqualTo("Demo guide");
        var question = ask(user, "Is parking easy at Demo?");
        assertThat(question.get("web_answer").isNull()).isTrue();
        String questionId = question.get("question_id").asText();
        db.update("UPDATE place_questions SET created_at=now()-interval '11 minutes',expires_at=now()-interval '1 minute' WHERE id=?", questionId);
        String askId = db.queryForObject("SELECT id FROM asks WHERE place_question_id=?", String.class, questionId);
        var refreshed = send(get("/v1/asks/" + askId), user, 200);
        ContractSchemas.validate("AskResult", refreshed);
        assertThat(refreshed.at("/place_question/web_answer")).isEqualTo(closed.at("/result/web_answer"));
        feed.replace("unavailable".getBytes(java.nio.charset.StandardCharsets.UTF_8));
        var empty = send(get(path + "/" + id), user, 200);
        assertThat(empty.at("/result/status").asText()).isEqualTo("unknown");
        assertThat(empty.at("/result/web_answer").isNull()).isTrue();
    }

    @Test
    void scoutImpossibleTravelIsRejected() throws Exception {
        String scout = guest(true);
        send(put("/v1/scout/preferences")
                .content("{\"enabled\":true,\"initials\":\"TT\",\"latitude\":30.0,\"longitude\":-97.0}"), scout, 200);
        // Teleport ~200 km east in < 1 second -> must be rejected.
        var rejected = send(put("/v1/scout/preferences")
                .content("{\"enabled\":true,\"initials\":\"TT\",\"latitude\":30.0,\"longitude\":-95.0}"), scout, 400);
        assertThat(rejected.at("/error/details/0/code").asText()).isEqualTo("impossible_travel");
    }
}
