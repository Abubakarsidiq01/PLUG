package app.plug.neighbor;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.request.IntentAdapter;
import app.plug.request.RequestPayloads.Constraints;
import app.plug.request.RequestPayloads.Location;
import app.plug.request.RequestPayloads.Resource;
import app.plug.request.RequestService;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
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

/// Neighbor help steps 3-4 (contract 0.14.0, docs/design/neighbor-help-v1.md "Must before the flag
/// turns on"): fan-out, helper inbox and reply, asker list and accept. Each test rolls back.
@Tag("database")
@ExtendWith(OutputCaptureExtension.class)
@SpringBootTest(properties = {"logging.level.app.plug=DEBUG", "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.neighbors.enabled=true", "plug.identity.pepper=phase4-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Transactional
class NeighborAskDatabaseTest {
    static final double LAT = 44.5;
    static final double LON = -103.5;
    static final String ASKS = "/v1/neighbors/me/asks";
    static final String SERVICE = "Drywall patch zq7";
    static final String NOTE = "I have a ladder and tools xq9";
    /// Every text the model was asked to read.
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
    @Autowired NeighborAskController controller;
    @Autowired RequestService requests;

    record Who(String token, String userId) {}
    record Reply(JsonNode body, MvcResult raw) {}

    Who account(String type) throws Exception {
        var session = send(post("/v1/auth/guest").content("{\"consent_version\":\"2026-12-29\"}"), null, 201).body();
        String id = session.at("/account/user_id").asText();
        if (!type.equals("guest")) db.update("UPDATE users SET account_type=? WHERE id=?", type, id);
        return new Who(session.get("access_token").asText(), id);
    }

    /// An eligible helper: verified phone, 8 days old, opted in with a fresh area dLat north of the ask.
    Who helper(double dLat) throws Exception {
        var who = account("phone");
        db.update("INSERT INTO identities(id,user_id,provider,subject_hash) VALUES(?,?,'phone',?)",
                "idn_" + UUID.randomUUID(), who.userId(), UUID.randomUUID().toString());
        db.update("UPDATE users SET created_at=now() - interval '8 days' WHERE id=?", who.userId());
        db.update("""
                INSERT INTO neighbor_preferences(user_id,adult_confirmed_at,area,area_updated_at,last_area_change_at)
                VALUES(?,now(),ST_SetSRID(ST_MakePoint(?,?),4326)::geography,now(),now())
                """, who.userId(), LON, LAT + dLat);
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

    /// A live request written straight to the tables, then fanned out as the worker would.
    String seeded(Who asker, String category, boolean licence, String text) {
        String id = "req_" + UUID.randomUUID();
        Instant now = Instant.now();
        db.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at) VALUES(?,?,?,'awaiting_responses',?,?,?)",
                id, asker.userId(), text, Timestamp.from(now), Timestamp.from(now), Timestamp.from(now.plusSeconds(1800)));
        db.update("""
                INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,budget_cents,
                currency,needed_by,max_distance_m,latitude,longitude,precision) VALUES(?,?,?,ARRAY[?],?,NULL,'USD',NULL,4828,?,?,'coarse')
                """, id, category, SERVICE, category, licence, LAT, LON);
        var constraints = new Constraints(category, SERVICE, List.of(category), licence, null, "USD", null, 4828,
                new Location(LAT, LON, "coarse"));
        fanOut.routed(new Resource(id, "routed", null, text, constraints, null, null, null, null, null,
                now, now, now.plusSeconds(1800)));
        return id;
    }
    String seeded(Who asker, String category, boolean licence) { return seeded(asker, category, licence, "Patch a hole in my wall"); }
    String seeded(Who asker) { return seeded(asker, "handyman", false); }

    void suspend(Who who) {
        db.update("""
                INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,created_at,updated_at,standing)
                VALUES(?,4828,ST_SetSRID(ST_MakePoint(?,?),4326)::geography,'coarse','America/Denver',now(),now(),'suspended')
                """, who.userId(), LON, LAT);
    }

    List<String> reached(String requestId) {
        return db.queryForList("SELECT helper_id FROM neighbor_asks WHERE request_id=? ORDER BY distance_m, helper_id", String.class, requestId);
    }
    JsonNode inbox(Who helper) throws Exception {
        var reply = send(get(ASKS), helper.token(), 200);
        assertThat(reply.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
        ContractSchemas.validate("NeighborAskList", reply.body());
        return reply.body().get("items");
    }
    String askId(Who helper, String requestId) {
        return db.queryForObject("SELECT id FROM neighbor_asks WHERE helper_id=? AND request_id=?", String.class, helper.userId(), requestId);
    }
    Reply answer(Who helper, String askId, String body, String key, int code) throws Exception {
        var request = post(ASKS + "/" + askId + "/reply").content(body);
        if (key != null) request.header("Idempotency-Key", key);
        return send(request, helper.token(), code);
    }
    JsonNode answered(Who helper, String askId, String body) throws Exception {
        var reply = answer(helper, askId, body, "reply-" + UUID.randomUUID(), 201);
        assertThat(reply.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
        ContractSchemas.validate("NeighborReply", reply.body());
        return reply.body();
    }
    Reply list(Who asker, String requestId, int code) throws Exception {
        return send(get("/v1/requests/" + requestId + "/neighbor-replies"), asker.token(), code);
    }
    Reply accept(Who asker, String requestId, String replyId, String key, int code) throws Exception {
        var request = post("/v1/requests/" + requestId + "/neighbor-replies/" + replyId + "/accept");
        if (key != null) request.header("Idempotency-Key", key);
        return send(request, asker.token(), code);
    }
    static void sameNotFound(JsonNode a, JsonNode b) {
        assertThat(a.at("/error/code").asText()).isEqualTo("not_found");
        assertThat(a.at("/error/code")).isEqualTo(b.at("/error/code"));
        assertThat(a.at("/error/message")).isEqualTo(b.at("/error/message"));
        assertThat(a.at("/error").has("details")).isEqualTo(b.at("/error").has("details"));
    }

    @Test
    void fanOutReachesTheFiveNearestOptedInHelpersWithinOneMile() throws Exception {
        List<Who> near = new ArrayList<>();
        for (int n = 0; n < 6; n++) near.add(helper(n * 0.0025));
        var outside = helper(0.015); // about 1668 m
        var asker = account("phone");
        String id = seeded(asker);
        assertThat(reached(id)).hasSize(5).doesNotContain(near.get(5).userId(), outside.userId(), asker.userId());
        assertThat(Set.copyOf(reached(id))).isEqualTo(Set.copyOf(near.subList(0, 5).stream().map(Who::userId).toList()));
        var items = inbox(near.get(4));
        assertThat(items).hasSize(1);
        var item = items.get(0);
        List<String> keys = new ArrayList<>();
        item.fieldNames().forEachRemaining(keys::add);
        assertThat(keys).containsExactlyInAnyOrder("ask_id", "service_name", "category", "distance_m", "expires_at", "replied");
        assertThat(item.get("category").asText()).isEqualTo("handyman");
        assertThat(item.get("replied").asBoolean()).isFalse();
        // 1000 m true distance plus at most 250 m, rounded up to 500 m.
        assertThat(item.get("distance_m").asInt()).isIn(1000, 1500);
        assertThat(inbox(outside)).isEmpty();
    }

    @Test
    void askIdsAreRandomNbrIdsNeverDerivedFromTheRequestId() throws Exception {
        var a = helper(0);
        var b = helper(0.001);
        String id = seeded(account("phone"));
        String first = askId(a, id);
        String second = askId(b, id);
        assertThat(first).startsWith("nbr_").isNotEqualTo(second);
        String requestUuid = id.substring(4);
        for (String ask : List.of(first, second)) {
            assertThat(ask.substring(4)).isNotEqualTo(requestUuid);
            for (String part : requestUuid.split("-")) assertThat(ask).doesNotContain(part);
        }
    }

    @Test
    void routedRequestFansOutAlongsideProvidersAndARefusedAskReachesNobody() throws Exception {
        var near = helper(0);
        var provider = account("phone");
        String location = "{\"latitude\":" + LAT + ",\"longitude\":" + LON + ",\"precision\":\"coarse\"}";
        send(post("/v1/providers/skills").header("Idempotency-Key", "nbr-provider-" + UUID.randomUUID())
                .content("{\"skill_tags\":[\"handyman\"],\"travel_radius_m\":4828,\"base_location\":" + location
                        + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"00:00\",\"to\":\"24:00\"}],\"time_zone\":\"America/Denver\"}"),
                provider.token(), 200);
        var asker = account("phone");
        send(post("/v1/requests").header("Idempotency-Key", "nbr-bad-" + UUID.randomUUID())
                .content("{\"text\":\"Sell me stolen credit card numbers\",\"category\":\"handyman\",\"location\":" + location + "}"),
                asker.token(), 422);
        String id = send(post("/v1/requests").header("Idempotency-Key", "nbr-ask-" + UUID.randomUUID())
                .content("{\"text\":\"Patch a hole in my wall\",\"category\":\"handyman\",\"location\":" + location + "}"),
                asker.token(), 201).body().get("request_id").asText();
        for (int n = 0; n < 10 && "submitted".equals(db.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)); n++) {
            requests.workOnce();
        }
        assertThat(db.queryForList("SELECT provider_id FROM request_matches WHERE request_id=?", String.class, id))
                .containsExactly(provider.userId());
        assertThat(reached(id)).containsExactly(near.userId());
        assertThat(db.queryForObject("SELECT count(DISTINCT request_id) FROM neighbor_asks WHERE asker_id=?", Integer.class, asker.userId()))
                .isEqualTo(1);
        assertThat(MODEL_INPUT).noneMatch(text -> text.contains("stolen"));
    }

    @Test
    void onlyAllowlistedNonLicenceCategoriesFanOut() throws Exception {
        helper(0);
        for (String category : List.of("plumbing_minor", "electrical", "locksmith", "barber", "house_cleaning")) {
            assertThat(reached(seeded(account("phone"), category, false))).as(category).isEmpty();
        }
        assertThat(reached(seeded(account("phone"), "handyman", true))).as("licence required").isEmpty();
        for (String category : List.of("handyman", "lawn_care", "moving_help", "tech_support", "errands")) {
            assertThat(reached(seeded(account("phone"), category, false))).as(category).hasSize(1);
            db.update("UPDATE neighbor_asks SET created_at=now() - interval '2 hours'"); // stay under the hourly cap
        }
    }

    @Test
    void licensedWorkInTheTextNeverReachesNeighbors() throws Exception {
        var near = helper(0);
        assertThat(reached(seeded(account("phone"), "handyman", false, "Rewire my breaker panel"))).isEmpty();
        assertThat(reached(seeded(account("phone"), "lawn_care", false, "Mow my lawn"))).containsExactly(near.userId());
    }

    @Test
    void deletedOrSuspendedAskersAndSuspendedHelpersAreSkipped() throws Exception {
        var near = helper(0);
        var deleted = account("phone");
        db.update("UPDATE users SET status='deleted', deleted_at=now() WHERE id=?", deleted.userId());
        assertThat(reached(seeded(deleted))).as("deleted asker").isEmpty();
        var suspended = account("phone");
        suspend(suspended);
        assertThat(reached(seeded(suspended))).as("suspended asker").isEmpty();
        suspend(near);
        assertThat(reached(seeded(account("phone")))).as("suspended helper").isEmpty();
        // The same helper and profile, active again: only the standing kept the ask away.
        db.update("UPDATE provider_profiles SET standing='active' WHERE user_id=?", near.userId());
        assertThat(reached(seeded(account("phone")))).as("active control").containsExactly(near.userId());
        // The helper's earlier account was suspended and deleted. They came back without a provider profile.
        db.update("DELETE FROM provider_profiles WHERE user_id=?", near.userId());
        var earlier = account("phone");
        suspend(earlier);
        db.update("INSERT INTO retained_sign_ins(provider,subject_hash,user_id,expires_at)"
                + " SELECT provider,subject_hash,?,now()+interval '1 day' FROM identities WHERE user_id=?", earlier.userId(), near.userId());
        assertThat(reached(seeded(account("phone")))).as("returned suspended helper").isEmpty();
        send(put("/v1/neighbors/me/preferences").header("Idempotency-Key", "pref-" + UUID.randomUUID()).content(
                "{\"help_requests\":true,\"adult_confirmed\":true,\"latitude\":" + LAT + ",\"longitude\":" + LON + "}"), near.token(), 403);
    }

    @Test
    void helperNeedsAVerifiedPhoneASevenDayOldAccountAFreshAreaAndNoGuestOnEitherSide() throws Exception {
        var noPhone = helper(0);
        db.update("DELETE FROM identities WHERE user_id=?", noPhone.userId());
        var young = helper(0);
        db.update("UPDATE users SET created_at=now() - interval '6 days' WHERE id=?", young.userId());
        var guest = helper(0);
        db.update("UPDATE users SET account_type='guest' WHERE id=?", guest.userId());
        var stale = helper(0);
        db.update("UPDATE neighbor_preferences SET area_updated_at=now() - interval '15 days' WHERE user_id=?", stale.userId());
        var optedOut = helper(0);
        db.update("UPDATE neighbor_preferences SET adult_confirmed_at=NULL WHERE user_id=?", optedOut.userId());
        assertThat(reached(seeded(account("phone")))).isEmpty();
        var ok = helper(0);
        assertThat(reached(seeded(account("guest")))).isEmpty();
        assertThat(reached(seeded(account("phone")))).containsExactly(ok.userId());
    }

    @Test
    void blocksInEitherDirectionAreSkippedSilentlyAndRecheckedAtReplyAndAccept() throws Exception {
        var blockedByAsker = helper(0);
        var blockedAsker = helper(0);
        var later = helper(0);
        var asker = account("phone");
        db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", asker.userId(), blockedByAsker.userId());
        db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", blockedAsker.userId(), asker.userId());
        String id = seeded(asker);
        assertThat(reached(id)).containsExactly(later.userId());
        String ask = askId(later, id);
        String replyId = answered(later, ask, "{\"price_cents\":null}").get("reply_id").asText();
        db.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", later.userId(), asker.userId());
        assertThat(inbox(later)).isEmpty();
        answer(later, ask, "{\"price_cents\":100}", "reply-" + UUID.randomUUID(), 404);
        assertThat(list(asker, id, 200).body().get("items")).isEmpty();
        accept(asker, id, replyId, "accept-" + UUID.randomUUID(), 404);
    }

    @Test
    void aHelperWhoOptsOutLosesOpenAsksAndCannotReply() throws Exception {
        var helper = helper(0);
        String ask = askId(helper, seeded(account("phone")));
        assertThat(inbox(helper)).hasSize(1);
        send(put("/v1/neighbors/me/preferences").header("Idempotency-Key", "pref-" + UUID.randomUUID())
                .content("{\"help_requests\":false}"), helper.token(), 200);
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_preferences WHERE user_id=? AND area IS NOT NULL",
                Integer.class, helper.userId())).isZero();
        assertThat(inbox(helper)).isEmpty();
        answer(helper, ask, "{\"price_cents\":null}", "reply-" + UUID.randomUUID(), 404);
    }

    @Test
    void repliesFromOptedOutOrSuspendedHelpersAreHiddenAndCannotBeAccepted() throws Exception {
        var optedOut = helper(0);
        var suspended = helper(0.001);
        var asker = account("phone");
        String id = seeded(asker);
        String first = answered(optedOut, askId(optedOut, id), "{\"price_cents\":null}").get("reply_id").asText();
        String second = answered(suspended, askId(suspended, id), "{\"price_cents\":null}").get("reply_id").asText();
        assertThat(list(asker, id, 200).body().get("items")).hasSize(2);
        db.update("UPDATE neighbor_preferences SET adult_confirmed_at=NULL WHERE user_id=?", optedOut.userId());
        // Suspension sets standing; the opt-in stays here to prove standing alone hides the reply.
        suspend(suspended);
        assertThat(list(asker, id, 200).body().get("items")).isEmpty();
        var notFound = accept(asker, id, first, "accept-" + UUID.randomUUID(), 404).body();
        sameNotFound(notFound, accept(asker, id, second, "accept-" + UUID.randomUUID(), 404).body());
        sameNotFound(notFound, accept(asker, id, "nrp_" + UUID.randomUUID(), "accept-" + UUID.randomUUID(), 404).body());
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_replies WHERE request_id=? AND accepted_at IS NOT NULL",
                Integer.class, id)).isZero();
    }

    @Test
    void dedupeSkipsTheSameAskerHelperAndServiceWithin24Hours() throws Exception {
        var near = helper(0);
        var asker = account("phone");
        assertThat(reached(seeded(asker))).containsExactly(near.userId());
        assertThat(reached(seeded(asker))).isEmpty();
        assertThat(reached(seeded(asker, "lawn_care", false))).containsExactly(near.userId());
    }

    @Test
    void eachHelperGetsAtMostThreeAnHourAndTenADay() throws Exception {
        var hourly = helper(0);
        for (int n = 0; n < 3; n++) assertThat(reached(seeded(account("phone")))).containsExactly(hourly.userId());
        assertThat(reached(seeded(account("phone")))).isEmpty();
        var daily = helper(0.001);
        db.update("UPDATE neighbor_preferences SET adult_confirmed_at=NULL WHERE user_id=?", hourly.userId());
        for (int n = 0; n < 10; n++) {
            String old = seeded(account("phone"), "errands", false);
            db.update("UPDATE neighbor_asks SET created_at=now() - interval '2 hours' WHERE request_id=?", old);
        }
        assertThat(reached(seeded(account("phone")))).isEmpty();
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_asks WHERE helper_id=?", Integer.class, daily.userId())).isEqualTo(10);
    }

    @Test
    void eachAskerCausesAtMostThreeFanOutsADayEvenAfterCanceling() throws Exception {
        helper(0);
        var asker = account("phone");
        String first = seeded(asker, "handyman", false);
        db.update("UPDATE requests SET status='canceled' WHERE id=?", first);
        assertThat(reached(seeded(asker, "lawn_care", false))).hasSize(1);
        assertThat(reached(seeded(asker, "errands", false))).hasSize(1);
        assertThat(reached(seeded(asker, "tech_support", false))).isEmpty();
    }

    @Test
    void helperRepliesFreeOrPricedOnceAndTheSameKeyReplays() throws Exception {
        var helper = helper(0);
        db.update("INSERT INTO scout_preferences(user_id,enabled,initials,available_until) VALUES(?,true,'AB',now()+interval '1 hour')", helper.userId());
        var other = helper(0.001);
        var asker = account("phone");
        String id = seeded(asker);
        String ask = askId(helper, id);
        String key = "reply-" + UUID.randomUUID();
        String body = "{\"price_cents\":4500,\"note\":\"" + NOTE + "\"}";
        var first = answer(helper, ask, body, key, 201).body();
        ContractSchemas.validate("NeighborReply", first);
        assertThat(first.get("reply_id").asText()).startsWith("nrp_");
        assertThat(first.get("price_cents").asInt()).isEqualTo(4500);
        assertThat(first.get("currency").asText()).isEqualTo("USD");
        assertThat(first.get("note").asText()).isEqualTo(NOTE);
        assertThat(first.get("accepted").asBoolean()).isFalse();
        assertThat(answer(helper, ask, body, key, 201).body()).isEqualTo(first);
        assertThat(answer(helper, ask, "{\"price_cents\":1}", key, 409).body().at("/error/details/0/code").asText())
                .isEqualTo("idempotency_key_reused");
        var again = answer(helper, ask, "{\"price_cents\":null}", "reply-" + UUID.randomUUID(), 409).body();
        ContractSchemas.validate("Error", again);
        assertThat(again.at("/error/details/0/code").asText()).isEqualTo("already_replied");
        assertThat(inbox(helper).get(0).get("replied").asBoolean()).isTrue();
        var free = answered(other, askId(other, id), "{\"price_cents\":null}");
        assertThat(free.get("price_cents").isNull()).isTrue();
        assertThat(free.has("note")).isFalse();
        assertThat(MODEL_INPUT).noneMatch(text -> text.contains("xq9"));
    }

    @Test
    void replyValidationIs400AndNeedsAnIdempotencyKey() throws Exception {
        var helper = helper(0);
        String ask = askId(helper, seeded(account("phone")));
        String key = "reply-" + UUID.randomUUID();
        assertThat(answer(helper, ask, "{\"price_cents\":null}", null, 400).body().at("/error/details/0/field").asText())
                .isEqualTo("Idempotency-Key");
        record Case(String body, String field, String code) {}
        for (var c : List.of(
                new Case("{\"price_cents\":500001}", "price_cents", "too_large"),
                new Case("{\"price_cents\":0}", "price_cents", "invalid"),
                new Case("{\"price_cents\":\"12\"}", "price_cents", "invalid"),
                new Case("{\"price_cents\":12.5}", "price_cents", "invalid"),
                new Case("{}", "price_cents", "required"),
                new Case("{\"price_cents\":null,\"extra\":1}", "extra", "unknown_field"),
                new Case("{\"price_cents\":null,\"note\":\"" + "a".repeat(201) + "\"}", "note", "invalid"),
                new Case("{\"price_cents\":null,\"note\":\"two\\u2028lines\"}", "note", "invalid"),
                new Case("{\"price_cents\":null,\"note\":\"two\\u2029lines\"}", "note", "invalid"),
                new Case("{\"price_cents\":null,\"note\":\"call 555 123 4567\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"see https://example.com\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"mail jo@example.com\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"dm me @jo_smith\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"dm me @ jo_smith\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"ig: jo_smith\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"Instagram @josmith\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"SNAP: josmith\"}", "note", "contact_details"),
                new Case("{\"price_cents\":null,\"note\":\"x: jo_smith\"}", "note", "contact_details"))) {
            var error = answer(helper, ask, c.body(), key, 400).body();
            ContractSchemas.validate("Error", error);
            assertThat(error.at("/error/code").asText()).as(c.body()).isEqualTo("validation_failed");
            assertThat(error.at("/error/details/0/field").asText()).as(c.body()).isEqualTo(c.field());
            assertThat(error.at("/error/details/0/code").asText()).as(c.body()).isEqualTo(c.code());
        }
        assertThat(answered(helper, ask, "{\"price_cents\":500000}").get("price_cents").asInt()).isEqualTo(500000);
    }

    @Test
    void joinedEmojiIsAccepted() throws Exception {
        var helper = helper(0);
        var asker = account("phone");
        String id = seeded(asker);
        String note = "I can fix it \uD83D\uDC69\u200D\uD83D\uDD27"; // woman mechanic
        assertThat(answered(helper, askId(helper, id), "{\"price_cents\":null,\"note\":\"" + note + "\"}").get("note").asText()).isEqualTo(note);
        assertThat(list(asker, id, 200).body().at("/items/0/note").asText()).isEqualTo(note);
    }

    @Test
    void ordinaryNotesAreNotMistakenForHandles() {
        for (String text : List.of("I can be there at 5", "I can be there @ 5", "fix the x: axis", "Bring a tt kit", "wa: shelf"))
            assertThat(ContactFilter.hasContactDetails(text)).as(text).isFalse();
        for (String text : List.of("@ jo_smith", "ig: jo_smith", "TikTok:jo", "tg @jo", "x: jo_smith", "wa: jo_smith", "wa: +1 555 010 0199", "whatsapp: jo"))
            assertThat(ContactFilter.hasContactDetails(text)).as(text).isTrue();
    }

    @Test
    void replyToAClosedAskIs409RequestClosed() throws Exception {
        var helper = helper(0);
        String canceled = seeded(account("phone"));
        String expired = seeded(account("phone"), "lawn_care", false);
        db.update("UPDATE requests SET status='canceled' WHERE id=?", canceled);
        db.update("UPDATE requests SET created_at=now() - interval '1 hour', updated_at=now() - interval '1 hour', expires_at=now() - interval '1 minute' WHERE id=?", expired);
        for (String id : List.of(canceled, expired)) {
            var error = answer(helper, askId(helper, id), "{\"price_cents\":null}", "reply-" + UUID.randomUUID(), 409).body();
            assertThat(error.at("/error/code").asText()).isEqualTo("conflict");
            assertThat(error.at("/error/details/0/code").asText()).isEqualTo("request_closed");
        }
        assertThat(inbox(helper)).isEmpty();
    }

    @Test
    void notYoursAndMalformedIdsAreTheSame404OnEveryRoute() throws Exception {
        var helper = helper(0);
        var stranger = helper(0.001);
        var asker = account("phone");
        String id = seeded(asker);
        String ask = askId(helper, id);
        String body = "{\"price_cents\":null}";
        var notYours = answer(stranger, ask, body, "reply-" + UUID.randomUUID(), 404).body();
        sameNotFound(notYours, answer(stranger, "nbr_" + UUID.randomUUID(), body, "reply-" + UUID.randomUUID(), 404).body());
        sameNotFound(notYours, answer(stranger, "nbr_bad!id", body, "reply-" + UUID.randomUUID(), 404).body());
        sameNotFound(notYours, answer(stranger, id, body, "reply-" + UUID.randomUUID(), 404).body());
        // Not yours with a bad body is still 404, never a 400 that confirms the id exists.
        sameNotFound(notYours, answer(stranger, ask, "{\"bad\":1}", null, 404).body());
        String replyId = answered(helper, ask, body).get("reply_id").asText();
        var other = account("phone");
        sameNotFound(notYours, list(other, id, 404).body());
        sameNotFound(notYours, list(other, "req_" + UUID.randomUUID(), 404).body());
        sameNotFound(notYours, list(asker, "req_bad!", 404).body());
        sameNotFound(notYours, accept(other, id, replyId, "accept-" + UUID.randomUUID(), 404).body());
        sameNotFound(notYours, accept(asker, id, "nrp_" + UUID.randomUUID(), "accept-" + UUID.randomUUID(), 404).body());
        sameNotFound(notYours, accept(asker, id, "nrp_bad!", "accept-" + UUID.randomUUID(), 404).body());
        String ownOther = seeded(asker, "lawn_care", false);
        assertThat(reached(ownOther)).isNotEmpty();
        sameNotFound(notYours, accept(asker, ownOther, replyId, "accept-" + UUID.randomUUID(), 404).body());
        sameNotFound(notYours, list(asker, seededWithoutFanOut(asker), 404).body());
    }

    String seededWithoutFanOut(Who asker) {
        db.update("UPDATE neighbor_preferences SET adult_confirmed_at=NULL");
        return seeded(asker, "moving_help", false);
    }

    @Test
    void guestsAre403AndAnonymousCallersAre401() throws Exception {
        var guest = account("guest");
        send(get(ASKS), guest.token(), 403);
        send(post(ASKS + "/nbr_x/reply").header("Idempotency-Key", "reply-" + UUID.randomUUID()).content("{\"price_cents\":null}"), guest.token(), 403);
        send(get("/v1/requests/req_x/neighbor-replies"), guest.token(), 403);
        send(post("/v1/requests/req_x/neighbor-replies/nrp_x/accept").header("Idempotency-Key", "accept-" + UUID.randomUUID()), guest.token(), 403);
        send(get(ASKS), null, 401);
        send(get("/v1/requests/req_x/neighbor-replies"), null, 401);
    }

    @Test
    void askerSeesRepliesWithoutInitialsUntilAcceptAndOneAcceptWins() throws Exception {
        var a = helper(0);
        var b = helper(0.001);
        for (var h : List.of(a, b)) {
            db.update("INSERT INTO scout_preferences(user_id,enabled,initials,available_until) VALUES(?,true,'AB',now()+interval '1 hour')", h.userId());
        }
        var asker = account("phone");
        String id = seeded(asker);
        String status = db.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id);
        String first = answered(a, askId(a, id), "{\"price_cents\":4500,\"note\":\"" + NOTE + "\"}").get("reply_id").asText();
        String second = answered(b, askId(b, id), "{\"price_cents\":null}").get("reply_id").asText();
        var before = list(asker, id, 200);
        assertThat(before.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
        ContractSchemas.validate("NeighborReplyList", before.body());
        assertThat(before.body().get("items")).hasSize(2).allMatch(item -> !item.has("initials") && !item.get("accepted").asBoolean());
        assertThat(before.body().at("/items/0/reply_id").asText()).isEqualTo(first);
        accept(asker, id, first, null, 400);
        String key = "accept-" + UUID.randomUUID();
        var accepted = accept(asker, id, first, key, 200);
        ContractSchemas.validate("NeighborReply", accepted.body());
        assertThat(accepted.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
        assertThat(accepted.body().get("accepted").asBoolean()).isTrue();
        assertThat(accepted.body().get("initials").asText()).isEqualTo("AB");
        assertThat(accept(asker, id, first, key, 200).body()).isEqualTo(accepted.body());
        assertThat(accept(asker, id, first, "accept-" + UUID.randomUUID(), 200).body()).isEqualTo(accepted.body());
        var conflict = accept(asker, id, second, "accept-" + UUID.randomUUID(), 409).body();
        ContractSchemas.validate("Error", conflict);
        assertThat(conflict.at("/error/details/0/code").asText()).isEqualTo("already_accepted");
        var after = list(asker, id, 200).body().get("items");
        assertThat(after.get(0).get("initials").asText()).isEqualTo("AB");
        assertThat(after.get(1).has("initials")).isFalse();
        assertThat(db.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)).isEqualTo(status);
        assertThat(db.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='neighbor.accepted'", Integer.class,
                asker.userId())).isEqualTo(1);
    }

    @Test
    void acceptOnAClosedRequestIs409RequestClosed() throws Exception {
        var helper = helper(0);
        var asker = account("phone");
        String id = seeded(asker);
        String replyId = answered(helper, askId(helper, id), "{\"price_cents\":null}").get("reply_id").asText();
        db.update("UPDATE requests SET status='canceled' WHERE id=?", id);
        var error = accept(asker, id, replyId, "accept-" + UUID.randomUUID(), 409).body();
        assertThat(error.at("/error/details/0/code").asText()).isEqualTo("request_closed");
        assertThat(error.at("/error/details/0/field").asText()).isEqualTo("request_id");
    }

    @Test
    void thePartialUniqueIndexAllowsOnlyOneAcceptedReplyPerRequest() throws Exception {
        var a = helper(0);
        var b = helper(0.001);
        String id = seeded(account("phone"));
        answered(a, askId(a, id), "{\"price_cents\":null}");
        answered(b, askId(b, id), "{\"price_cents\":null}");
        db.update("UPDATE neighbor_replies SET accepted_at=now() WHERE id=(SELECT min(id) FROM neighbor_replies WHERE request_id=?)", id);
        org.junit.jupiter.api.Assertions.assertThrows(org.springframework.dao.DataIntegrityViolationException.class, () ->
                db.update("UPDATE neighbor_replies SET accepted_at=now() WHERE request_id=? AND accepted_at IS NULL", id));
    }

    @Test
    void purgeRemovesNeighborRowsAfter30Days() throws Exception {
        var helper = helper(0);
        String old = seeded(account("phone"));
        answered(helper, askId(helper, old), "{\"price_cents\":null,\"note\":\"" + NOTE + "\"}");
        db.update("UPDATE neighbor_asks SET created_at=now() - interval '31 days' WHERE request_id=?", old);
        String fresh = seeded(account("phone"), "lawn_care", false);
        controller.purgeOld();
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_asks WHERE request_id=?", Integer.class, old)).isZero();
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_replies WHERE request_id=?", Integer.class, old)).isZero();
        assertThat(reached(fresh)).hasSize(1);
    }

    @Test
    void deletingTheAccountDeletesTheAreaAndHidesTheReply() throws Exception {
        var helper = helper(0);
        String id = seeded(account("phone"));
        answered(helper, askId(helper, id), "{\"price_cents\":null,\"note\":\"" + NOTE + "\"}");
        send(delete("/v1/me"), helper.token(), 204);
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_preferences WHERE user_id=?", Integer.class, helper.userId())).isZero();
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_replies WHERE request_id=? AND note IS NULL AND closed_at IS NOT NULL",
                Integer.class, id)).isEqualTo(1);
    }

    @Test
    void neverLogsCoordinatesServiceNameNoteOrDistance(CapturedOutput output) throws Exception {
        var helper = helper(0.0025);
        var asker = account("phone");
        String id = seeded(asker);
        var item = inbox(helper).get(0);
        String replyId = answered(helper, item.get("ask_id").asText(), "{\"price_cents\":4500,\"note\":\"" + NOTE + "\"}")
                .get("reply_id").asText();
        answer(helper, item.get("ask_id").asText(), "{\"price_cents\":null,\"note\":\"call 555 123 4567 xq9\"}", "reply-" + UUID.randomUUID(), 400);
        list(asker, id, 200);
        accept(asker, id, replyId, "accept-" + UUID.randomUUID(), 200);
        // "44.5" also occurs in log timestamps (":44.512"), so the latitude check skips a preceding digit or colon.
        assertThat(NeighborPreferenceDatabaseTest.withoutClockValues(output.getAll())).doesNotContain("xq9").doesNotContain("zq7").doesNotContain("103.5")
                .doesNotContainPattern("(?<![\\d:])44\\.5").doesNotContain("\"distance_m\"");
        var audit = db.queryForList("SELECT * FROM audit_events WHERE action LIKE 'neighbor.%' AND actor_id IN (?,?)",
                helper.userId(), asker.userId()).toString();
        assertThat(audit).doesNotContain("xq9").doesNotContain("zq7").doesNotContain("44.5");
    }

    @Test
    void aFailingFanOutStillLeavesTheRequestRouted() throws Exception {
        helper(0);
        var asker = account("phone");
        String location = "{\"latitude\":" + LAT + ",\"longitude\":" + LON + ",\"precision\":\"coarse\"}";
        var provider = account("phone");
        send(post("/v1/providers/skills").header("Idempotency-Key", "nbr-provider-" + UUID.randomUUID())
                .content("{\"skill_tags\":[\"handyman\"],\"travel_radius_m\":4828,\"base_location\":" + location
                        + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"00:00\",\"to\":\"24:00\"}],\"time_zone\":\"America/Denver\"}"),
                provider.token(), 200);
        String id = send(post("/v1/requests").header("Idempotency-Key", "nbr-ask-" + UUID.randomUUID())
                .content("{\"text\":\"Patch a hole in my wall\",\"category\":\"handyman\",\"location\":" + location + "}"),
                asker.token(), 201).body().get("request_id").asText();
        // Any statement error inside the fan-out aborts it; routing must survive.
        db.execute("ALTER TABLE neighbor_asks ADD CONSTRAINT neighbor_test_fail CHECK (false) NOT VALID");
        for (int n = 0; n < 10 && "submitted".equals(db.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)); n++) {
            requests.workOnce();
        }
        assertThat(db.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id)).isIn("routed", "awaiting_responses");
        assertThat(db.queryForList("SELECT provider_id FROM request_matches WHERE request_id=?", String.class, id))
                .containsExactly(provider.userId());
        assertThat(reached(id)).isEmpty();
    }

    @Test
    void fuzzAddsUpTo250MetersAndRoundsUpTo500() {
        assertThat(NeighborFanOut.fuzz(0, 0)).isEqualTo(500);
        assertThat(NeighborFanOut.fuzz(0, 250)).isEqualTo(500);
        assertThat(NeighborFanOut.fuzz(400, 250)).isEqualTo(1000);
        assertThat(NeighborFanOut.fuzz(1000, 0)).isEqualTo(1000);
        assertThat(NeighborFanOut.fuzz(1609, 250)).isEqualTo(2000);
    }
}
