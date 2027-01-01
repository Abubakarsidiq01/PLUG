package app.plug.neighbor;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.request.IntentAdapter;
import app.plug.request.RequestPayloads.Constraints;
import app.plug.request.RequestPayloads.Location;
import app.plug.request.RequestPayloads.Resource;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.Arrays;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CopyOnWriteArrayList;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.context.annotation.Bean;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.transaction.annotation.Transactional;

/// Neighbor help step 5 (contract 0.15.0): messages after accept. R1-R10 of the step 5 brief. Each test rolls back.
@Tag("database")
@ExtendWith(OutputCaptureExtension.class)
@SpringBootTest(properties = {"logging.level.app.plug=DEBUG", "logging.level.org.springframework.web=DEBUG",
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.neighbors.enabled=true", "plug.identity.pepper=phase4-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Transactional
class NeighborMessageDatabaseTest {
    static final double LAT = 44.5;
    static final double LON = -103.5;
    static final List<String> MODEL_INPUT = new CopyOnWriteArrayList<>();

    @TestConfiguration
    static class RecordingModel {
        @Bean @org.springframework.context.annotation.Primary IntentAdapter.Provider recordingProvider() {
            return (text, now, zone, deadline) -> { MODEL_INPUT.add(text); return null; };
        }
    }

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate db;
    @Autowired NeighborFanOut fanOut;
    @Autowired NeighborAskController asks;

    record Who(String token, String userId) {}
    record Reply(JsonNode body, MvcResult raw) {}
    record Pair(Who asker, Who helper, String requestId, String replyId) {}

    Who account(String type) throws Exception {
        var session = send(post("/v1/auth/guest").content("{\"consent_version\":\"2026-12-29\"}"), null, 201).body();
        String id = session.at("/account/user_id").asText();
        if (!type.equals("guest")) db.update("UPDATE users SET account_type=? WHERE id=?", type, id);
        return new Who(session.get("access_token").asText(), id);
    }

    Who helper() throws Exception {
        var who = account("phone");
        db.update("INSERT INTO identities(id,user_id,provider,subject_hash) VALUES(?,?,'phone',?)",
                "idn_" + UUID.randomUUID(), who.userId(), UUID.randomUUID().toString());
        db.update("UPDATE users SET created_at=now() - interval '8 days' WHERE id=?", who.userId());
        db.update("""
                INSERT INTO neighbor_preferences(user_id,adult_confirmed_at,area,area_updated_at,last_area_change_at)
                VALUES(?,now(),ST_SetSRID(ST_MakePoint(?,?),4326)::geography,now(),now())
                """, who.userId(), LON, LAT);
        return who;
    }

    Reply send(MockHttpServletRequestBuilder request, String token, int code) throws Exception {
        if (token != null) request.header("Authorization", "Bearer " + token);
        var result = mvc.perform(request.contentType("application/json").with(r -> {
            r.setRemoteAddr(UUID.randomUUID().toString());
            return r;
        })).andExpect(status().is(code)).andReturn();
        if (code == 429) assertThat(result.getResponse().getHeader("Retry-After")).isNotEmpty();
        byte[] bytes = result.getResponse().getContentAsByteArray();
        return new Reply(bytes.length == 0 ? null : mapper.readTree(bytes), result);
    }

    String seeded(Who asker) {
        String id = "req_" + UUID.randomUUID();
        Instant now = Instant.now();
        db.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at) VALUES(?,?,?,'awaiting_responses',?,?,?)",
                id, asker.userId(), "Patch a hole in my wall", Timestamp.from(now), Timestamp.from(now), Timestamp.from(now.plusSeconds(1800)));
        db.update("""
                INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,budget_cents,
                currency,needed_by,max_distance_m,latitude,longitude,precision) VALUES(?,'handyman','Drywall patch',ARRAY['handyman'],false,NULL,'USD',NULL,4828,?,?,'coarse')
                """, id, LAT, LON);
        var constraints = new Constraints("handyman", "Drywall patch", List.of("handyman"), false, null, "USD", null, 4828,
                new Location(LAT, LON, "coarse"));
        fanOut.routed(new Resource(id, "routed", null, "Patch a hole in my wall", constraints, null, null, null, null, null,
                now, now, now.plusSeconds(1800)));
        return id;
    }

    String askId(Who helper, String requestId) {
        return db.queryForObject("SELECT id FROM neighbor_asks WHERE helper_id=? AND request_id=?", String.class, helper.userId(), requestId);
    }

    String replied(Who helper, String requestId) throws Exception {
        return send(post("/v1/neighbors/me/asks/" + askId(helper, requestId) + "/reply").header("Idempotency-Key", "reply-" + UUID.randomUUID())
                .content("{\"price_cents\":null}"), helper.token(), 201).body().get("reply_id").asText();
    }

    /// An accepted reply: the thread both parties may use.
    Pair accepted() throws Exception {
        var helper = helper();
        var asker = account("phone");
        String id = seeded(asker);
        String replyId = replied(helper, id);
        send(post("/v1/requests/" + id + "/neighbor-replies/" + replyId + "/accept").header("Idempotency-Key", "accept-" + UUID.randomUUID()),
                asker.token(), 200);
        return new Pair(asker, helper, id, replyId);
    }

    static String path(String replyId) { return "/v1/neighbors/replies/" + replyId + "/messages"; }

    Reply message(Who who, String replyId, String body, String key, int code) throws Exception {
        var request = post(path(replyId)).content(body);
        if (key != null) request.header("Idempotency-Key", key);
        var reply = send(request, who.token(), code);
        if (code == 201) {
            assertThat(reply.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
            ContractSchemas.validate("NeighborMessage", reply.body());
        }
        return reply;
    }
    JsonNode sent(Who who, String replyId, String text) throws Exception {
        return message(who, replyId, mapper.writeValueAsString(java.util.Map.of("body", text)), "msg-" + UUID.randomUUID(), 201).body();
    }
    JsonNode thread(Who who, String replyId, String after) throws Exception {
        var request = get(path(replyId));
        if (after != null) request.param("after", after);
        var reply = send(request, who.token(), 200);
        assertThat(reply.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
        ContractSchemas.validate("NeighborMessageList", reply.body());
        return reply.body();
    }
    Reply close(Who who, String replyId, int code) throws Exception {
        return send(post(path(replyId) + "/close"), who.token(), code);
    }
    void suspend(Who who) {
        db.update("""
                INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,created_at,updated_at,standing)
                VALUES(?,4828,ST_SetSRID(ST_MakePoint(?,?),4326)::geography,'coarse','America/Denver',now(),now(),'suspended')
                """, who.userId(), LON, LAT);
    }
    static void detail(Reply reply, String code, String field, String detail) {
        assertThat(reply.body().at("/error/code").asText()).isEqualTo(code);
        assertThat(reply.body().at("/error/details/0/field").asText()).isEqualTo(field);
        assertThat(reply.body().at("/error/details/0/code").asText()).isEqualTo(detail);
    }

    /// R1: a stranger, a reply not accepted, a blocked pair and a malformed id get byte-identical 404s on every route.
    @Test
    void strangerUnacceptedBlockedAndMalformedAreTheSameBytesOnEveryRoute() throws Exception {
        var pair = accepted();
        var stranger = account("phone");
        var other = helper();
        String unaccepted = replied(other, seeded(account("phone")));
        var blocked = accepted();
        db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", blocked.helper().userId(), blocked.asker().userId());
        record Case(Who who, String replyId) {}
        var cases = List.of(new Case(stranger, pair.replyId()), new Case(other, unaccepted), new Case(blocked.asker(), blocked.replyId()),
                new Case(blocked.helper(), blocked.replyId()), new Case(pair.asker(), "nrp_" + UUID.randomUUID()),
                new Case(pair.asker(), "bogus'--"), new Case(pair.asker(), "nmg_" + UUID.randomUUID()));
        byte[] first = null;
        for (var c : cases) {
            for (var request : List.of(get(path(c.replyId())),
                    post(path(c.replyId())).header("Idempotency-Key", "msg-" + UUID.randomUUID()).content("{\"body\":\"hi\"}"),
                    post(path(c.replyId()) + "/close"))) {
                var raw = send(request.header("X-Request-Id", "req_same404"), c.who().token(), 404).raw().getResponse().getContentAsByteArray();
                if (first == null) first = raw;
                assertThat(Arrays.equals(raw, first)).as(c.toString()).isTrue();
            }
        }
        assertThat(mapper.readTree(first).at("/error/code").asText()).isEqualTo("not_found");
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_messages", Integer.class)).isZero();
    }

    /// R1 order: guest 403, the rate limit and suspended-sender 403 all come before any id lookup; close stays allowed.
    @Test
    void guestSuspendedSenderAndRateLimitComeBeforeTheIdLookup() throws Exception {
        var guest = account("guest");
        send(get(path("nrp_x")), guest.token(), 403);
        send(post(path("nrp_x")).content("{\"body\":\"hi\"}"), guest.token(), 403);
        send(post(path("nrp_x") + "/close"), guest.token(), 403);
        send(get(path("nrp_x")), null, 401);
        var pair = accepted();
        suspend(pair.helper());
        var forbidden = message(pair.helper(), "nrp_" + UUID.randomUUID(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 403);
        assertThat(forbidden.body().at("/error/code").asText()).isEqualTo("forbidden");
        assertThat(forbidden.body().at("/error/message").asText()).isEqualTo("This account cannot do that.");
        message(pair.helper(), pair.replyId(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 403);
        assertThat(thread(pair.helper(), pair.replyId(), null).get("closed").asBoolean()).isTrue();
        close(pair.helper(), pair.replyId(), 204);
        var stranger = account("phone");
        for (int n = 0; n < 10; n++) message(stranger, "nrp_" + UUID.randomUUID(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 404);
        message(stranger, "nrp_" + UUID.randomUUID(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 429);
    }

    /// R2: `after` must be a message of this thread; paging uses its (created_at, id) row, not the id string.
    @Test
    void afterPagesByTheCursorRowAndRefusesAnotherThreadsMessage() throws Exception {
        var pair = accepted();
        var otherPair = accepted();
        String foreign = sent(otherPair.asker(), otherPair.replyId(), "secret of thread two").get("message_id").asText();
        // Ids sort opposite to time, so an id-string comparison would return the wrong page.
        Instant t = Instant.now().minusSeconds(60);
        db.update("INSERT INTO neighbor_messages(id,reply_id,sender_role,body,created_at) VALUES('nmg_zzz',?,'asker','first',?)", pair.replyId(), Timestamp.from(t));
        db.update("INSERT INTO neighbor_messages(id,reply_id,sender_role,body,created_at) VALUES('nmg_mmm',?,'helper','second',?)", pair.replyId(), Timestamp.from(t.plusSeconds(1)));
        db.update("INSERT INTO neighbor_messages(id,reply_id,sender_role,body,created_at) VALUES('nmg_aaa',?,'asker','third',?)", pair.replyId(), Timestamp.from(t.plusSeconds(2)));
        var all = thread(pair.helper(), pair.replyId(), null).get("items");
        assertThat(all.findValuesAsText("body")).containsExactly("first", "second", "third");
        assertThat(thread(pair.asker(), pair.replyId(), "nmg_zzz").get("items").findValuesAsText("body")).containsExactly("second", "third");
        assertThat(thread(pair.asker(), pair.replyId(), "nmg_aaa").get("items")).isEmpty();
        for (String bad : List.of(foreign, "nmg_" + UUID.randomUUID(), "msg_1", "nmg_'--")) {
            var reply = send(get(path(pair.replyId())).param("after", bad), pair.asker().token(), 400);
            detail(reply, "validation_failed", "after", "invalid");
            assertThat(reply.raw().getResponse().getContentAsString()).doesNotContain("secret of thread two");
        }
    }

    /// R3: same key and body replay the 201; a different body is 409 idempotency_key_reused; a replay after a block is 404.
    @Test
    void sameKeyReplaysDifferentBodyIsReusedAndReplayAfterBlockIs404() throws Exception {
        var pair = accepted();
        String key = "msg-" + UUID.randomUUID();
        var first = message(pair.helper(), pair.replyId(), "{\"body\":\"On my way\"}", key, 201).body();
        assertThat(message(pair.helper(), pair.replyId(), "{\"body\":\"On my way\"}", key, 201).body()).isEqualTo(first);
        detail(message(pair.helper(), pair.replyId(), "{\"body\":\"Different\"}", key, 409), "conflict", "Idempotency-Key", "idempotency_key_reused");
        detail(message(pair.helper(), pair.replyId(), "{\"body\":\"hi\"}", null, 400), "validation_failed", "Idempotency-Key", "invalid");
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_messages WHERE reply_id=?", Integer.class, pair.replyId())).isOne();
        db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", pair.asker().userId(), pair.helper().userId());
        message(pair.helper(), pair.replyId(), "{\"body\":\"On my way\"}", key, 404);
    }

    /// R4: 10 sends a minute per caller in its own bucket; the shared neighbor bucket is untouched.
    @Test
    void sendIsTenPerMinutePerCallerInItsOwnBucket() throws Exception {
        var pair = accepted();
        for (int n = 0; n < 10; n++) sent(pair.asker(), pair.replyId(), "Message number " + "abcdefghij".charAt(n));
        var limited = message(pair.asker(), pair.replyId(), "{\"body\":\"one more\"}", "msg-" + UUID.randomUUID(), 429);
        assertThat(limited.body().at("/error/code").asText()).isEqualTo("rate_limited");
        send(get("/v1/neighbors/me/preferences"), pair.asker().token(), 200);
        sent(pair.helper(), pair.replyId(), "The other party still can send");
    }

    /// R4: 50 per sender per thread per rolling 24 hours, counted from rows, then 429 with Retry-After 3600.
    @Test
    void fiftyPerSenderPerThreadPerRolling24HoursFromTheRows() throws Exception {
        var pair = accepted();
        for (int n = 0; n < 50; n++)
            db.update("INSERT INTO neighbor_messages(id,reply_id,sender_role,body,created_at) VALUES(?,?,'helper','earlier',now() - interval '23 hours')",
                    "nmg_" + UUID.randomUUID(), pair.replyId());
        var limited = message(pair.helper(), pair.replyId(), "{\"body\":\"one more\"}", "msg-" + UUID.randomUUID(), 429);
        assertThat(limited.raw().getResponse().getHeader("Retry-After")).isEqualTo("3600");
        assertThat(limited.body().at("/error/code").asText()).isEqualTo("rate_limited");
        sent(pair.asker(), pair.replyId(), "The asker has its own count");
        db.update("UPDATE neighbor_messages SET created_at=now() - interval '25 hours' WHERE reply_id=? AND sender_role='helper'", pair.replyId());
        sent(pair.helper(), pair.replyId(), "Older rows no longer count");
    }

    /// R4: 60 reads a minute per caller.
    @Test
    void readIsSixtyPerMinutePerCaller() throws Exception {
        var pair = accepted();
        for (int n = 0; n < 60; n++) thread(pair.asker(), pair.replyId(), null);
        send(get(path(pair.replyId())), pair.asker().token(), 429);
        thread(pair.helper(), pair.replyId(), null);
    }

    /// R5: the reply-note filter plus spelled-out numbers and split sends; body shape is field body, code invalid.
    @Test
    void contactDetailsAndInvalidBodiesAreRefused() throws Exception {
        var pair = accepted();
        for (String text : List.of("call ５５５１２３４５６７", "call ٥٥٥١٢٣٤٥٦٧", "5 5 5-1 2 3-4 5 6 7",
                "five five five one two three four", "jo.smith@mail.com", "ig: jo_smith", "www.example.com"))
            detail(message(pair.asker(), pair.replyId(), mapper.writeValueAsString(java.util.Map.of("body", text)), "msg-" + UUID.randomUUID(), 400),
                    "validation_failed", "body", "contact_details");
        // Asker and helper share the work: each caller has 10 sends a minute.
        sent(pair.helper(), pair.replyId(), "555");
        sent(pair.helper(), pair.replyId(), "123");
        detail(message(pair.helper(), pair.replyId(), "{\"body\":\"4567\"}", "msg-" + UUID.randomUUID(), 400), "validation_failed", "body", "contact_details");
        sent(pair.asker(), pair.replyId(), "see you at 5 by the gate");
        detail(message(pair.asker(), pair.replyId(), "{\"body\":\"hi\",\"extra\":1}", "msg-" + UUID.randomUUID(), 400), "validation_failed", "extra", "unknown_field");
    }

    /// R5: body 1..500 characters with a non-space character and no control (newlines too) or hidden characters.
    @Test
    void invalidBodiesAreFieldBodyCodeInvalid() throws Exception {
        var pair = accepted();
        for (String body : List.of("{\"body\":\"\"}", "{\"body\":\"   \"}", "{\"body\":\"" + "a".repeat(501) + "\"}",
                "{\"body\":\"bell\\u0007\"}", "{\"body\":\"zero\\u200Bwidth\"}", "{\"body\":\"two\\nlines\"}",
                "{\"body\":5}", "{}", "[]")) {
            var reply = message(pair.asker(), pair.replyId(), body, "msg-" + UUID.randomUUID(), 400);
            detail(reply, "validation_failed", "body", "invalid");
            assertThat(reply.body().at("/error/message").asText()).isEqualTo("Check the highlighted fields.");
        }
        // As the helper: the asker's 10 sends a minute are nearly used up.
        for (String body : List.of("{\"body\":\"two\\u2028lines\"}", "{\"body\":\"two\\u2029lines\"}")) {
            detail(message(pair.helper(), pair.replyId(), body, "msg-" + UUID.randomUUID(), 400), "validation_failed", "body", "invalid");
        }
        sent(pair.asker(), pair.replyId(), "a".repeat(500));
    }

    /// R5: the joiner inside one emoji is not a hidden character; the text comes back unchanged.
    @Test
    void joinedEmojiIsAccepted() throws Exception {
        var pair = accepted();
        String text = "On my way \uD83D\uDC69\u200D\uD83D\uDD27"; // woman mechanic
        assertThat(sent(pair.helper(), pair.replyId(), text).get("body").asText()).isEqualTo(text);
        assertThat(thread(pair.asker(), pair.replyId(), null).at("/items/0/body").asText()).isEqualTo(text);
    }

    /// R6: messages go with the ask in the 30-day purge.
    @Test
    void purgeRemovesMessagesWithTheAsk() throws Exception {
        var pair = accepted();
        sent(pair.asker(), pair.replyId(), "hello");
        db.update("UPDATE neighbor_asks SET created_at=now() - interval '31 days' WHERE request_id=?", pair.requestId());
        asks.purgeOld();
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_messages WHERE reply_id=?", Integer.class, pair.replyId())).isZero();
    }

    /// R6: deleting an account removes that person's messages and closes the thread; the other keeps their own.
    @Test
    void deletingTheAccountRemovesThatPersonsMessages() throws Exception {
        var pair = accepted();
        sent(pair.asker(), pair.replyId(), "hello");
        sent(pair.helper(), pair.replyId(), "on my way");
        send(delete("/v1/me"), pair.helper().token(), 204);
        assertThat(db.queryForList("SELECT body FROM neighbor_messages WHERE reply_id=?", String.class, pair.replyId())).containsExactly("hello");
        assertThat(thread(pair.asker(), pair.replyId(), null).path("closed").asBoolean()).isTrue();
    }

    /// R7: a sentinel body never reaches the log (DEBUG), the audit table or the model; the logged path is the template.
    @Test
    void bodiesNeverReachTheLogAuditOrModel(CapturedOutput output) throws Exception {
        var pair = accepted();
        String sentinel = "sentinel-body-qz8";
        sent(pair.asker(), pair.replyId(), sentinel);
        message(pair.asker(), pair.replyId(), "{\"body\":\"" + sentinel + " 555 123 4567\"}", "msg-" + UUID.randomUUID(), 400);
        thread(pair.helper(), pair.replyId(), null);
        close(pair.helper(), pair.replyId(), 204);
        assertThat(output.getAll()).doesNotContain(sentinel).contains("/v1/neighbors/replies/{reply_id}/messages");
        assertThat(db.queryForList("SELECT * FROM audit_events WHERE actor_id IN (?,?)", pair.asker().userId(), pair.helper().userId())
                .toString()).doesNotContain(sentinel).contains("neighbor.messages_closed");
        assertThat(MODEL_INPUT).noneMatch(text -> text.contains(sentinel));
    }

    /// R8: the helper's asks list keeps the accepted ask (with reply_id) after expiry, unless blocked or opted out.
    @Test
    void helperAsksListKeepsTheAcceptedAskWhileReadable() throws Exception {
        var pair = accepted();
        db.update("UPDATE requests SET created_at=now() - interval '2 hours', updated_at=now() - interval '2 hours', expires_at=now() - interval '1 hour' WHERE id=?", pair.requestId());
        var items = send(get("/v1/neighbors/me/asks"), pair.helper().token(), 200).body();
        ContractSchemas.validate("NeighborAskList", items);
        assertThat(items.get("items")).hasSize(1);
        assertThat(items.at("/items/0/reply_id").asText()).isEqualTo(pair.replyId());
        assertThat(items.at("/items/0/accepted").asBoolean()).isTrue();
        // Another helper's unaccepted reply to an expired ask is gone, and never shows this reply id.
        var other = helper();
        String id = seeded(account("phone"));
        replied(other, id);
        db.update("UPDATE requests SET created_at=now() - interval '2 hours', updated_at=now() - interval '2 hours', expires_at=now() - interval '1 hour' WHERE id=?", id);
        assertThat(send(get("/v1/neighbors/me/asks"), other.token(), 200).body().get("items")).isEmpty();
        db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", pair.asker().userId(), pair.helper().userId());
        assertThat(send(get("/v1/neighbors/me/asks"), pair.helper().token(), 200).body().get("items")).isEmpty();
        db.update("DELETE FROM live_blocks WHERE blocker=?", pair.asker().userId());
        db.update("UPDATE neighbor_preferences SET adult_confirmed_at=NULL WHERE user_id=?", pair.helper().userId());
        assertThat(send(get("/v1/neighbors/me/asks"), pair.helper().token(), 200).body().get("items")).isEmpty();
    }

    /// R9: close is permanent and repeatable; afterwards GET says closed and sending is 409 messages_closed.
    @Test
    void closeIsPermanentRepeatableAndReadingStaysAllowed() throws Exception {
        var pair = accepted();
        sent(pair.asker(), pair.replyId(), "thanks");
        assertThat(thread(pair.helper(), pair.replyId(), null).get("closed").asBoolean()).isFalse();
        assertThat(close(pair.asker(), pair.replyId(), 204).body()).isNull();
        close(pair.asker(), pair.replyId(), 204);
        close(pair.helper(), pair.replyId(), 204);
        var thread = thread(pair.helper(), pair.replyId(), null);
        assertThat(thread.get("closed").asBoolean()).isTrue();
        assertThat(thread.get("items")).hasSize(1);
        for (var who : List.of(pair.asker(), pair.helper()))
            detail(message(who, pair.replyId(), "{\"body\":\"again\"}", "msg-" + UUID.randomUUID(), 409), "conflict", "reply_id", "messages_closed");
        assertThat(db.queryForObject("SELECT count(*) FROM audit_events WHERE action='neighbor.messages_closed' AND resource_id=?",
                Integer.class, pair.replyId())).isOne();
    }

    /// The thread also counts as closed 7 days after accept, when the helper opts out, or when either party is suspended.
    @Test
    void sevenDaysOptOutAndSuspensionCloseTheThread() throws Exception {
        var old = accepted();
        db.update("UPDATE neighbor_replies SET accepted_at=now() - interval '7 days 1 minute' WHERE id=?", old.replyId());
        assertThat(thread(old.asker(), old.replyId(), null).get("closed").asBoolean()).isTrue();
        detail(message(old.asker(), old.replyId(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 409), "conflict", "reply_id", "messages_closed");
        var optedOut = accepted();
        db.update("UPDATE neighbor_preferences SET adult_confirmed_at=NULL WHERE user_id=?", optedOut.helper().userId());
        assertThat(thread(optedOut.asker(), optedOut.replyId(), null).get("closed").asBoolean()).isTrue();
        detail(message(optedOut.asker(), optedOut.replyId(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 409), "conflict", "reply_id", "messages_closed");
        var suspended = accepted();
        suspend(suspended.asker());
        assertThat(thread(suspended.helper(), suspended.replyId(), null).get("closed").asBoolean()).isTrue();
        detail(message(suspended.helper(), suspended.replyId(), "{\"body\":\"hi\"}", "msg-" + UUID.randomUUID(), 409), "conflict", "reply_id", "messages_closed");
        assertThat(thread(suspended.asker(), suspended.replyId(), null).get("closed").asBoolean()).isTrue();
    }
}
