package app.plug.neighbor;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.UUID;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors;
import app.plug.security.PlugPrincipal;
import java.util.List;
import java.util.Set;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.transaction.annotation.Transactional;

/// Neighbor help step 2 (contract 0.14.0, docs/design/neighbor-help-v1.md): GET and PUT
/// /v1/neighbors/me/preferences with plug.neighbors.enabled=true. Written before the
/// implementation: every test here fails until migration V41 and the controller exist.
/// Assumptions the implementation must meet or the owner must correct: table
/// neighbor_preferences(user_id, adult_confirmed_at, area_updated_at) and audit actions
/// prefixed "neighbor.".
@Tag("database")
@ExtendWith(OutputCaptureExtension.class)
@SpringBootTest(properties = {"logging.level.app.plug=DEBUG", "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.neighbors.enabled=true", "plug.identity.pepper=phase4-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Transactional
class NeighborPreferenceDatabaseTest {
    static final String PATH = "/v1/neighbors/me/preferences";
    static final String ON = "{\"help_requests\":true,\"adult_confirmed\":true,\"latitude\":40.7128,\"longitude\":-74.0060}";

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate db;
    @Autowired NeighborPreferenceController controller;

    record Who(String token, String userId) {}

    Who account(String type) throws Exception {
        var session = send(post("/v1/auth/guest").content("{\"consent_version\":\"2026-12-29\"}"), null, 201).body();
        String id = session.at("/account/user_id").asText();
        if (!type.equals("guest")) db.update("UPDATE users SET account_type=? WHERE id=?", type, id);
        return new Who(session.get("access_token").asText(), id);
    }

    record Reply(JsonNode body, MvcResult raw) {}

    Reply send(MockHttpServletRequestBuilder request, String token, int code) throws Exception {
        if (token != null) request.header("Authorization", "Bearer " + token);
        var result = mvc.perform(request.contentType("application/json").with(r -> {
            r.setRemoteAddr(UUID.randomUUID().toString());
            return r;
        })).andExpect(status().is(code)).andReturn();
        if (code == 429) assertThat(result.getResponse().getHeader("Retry-After")).isNotEmpty();
        return new Reply(mapper.readTree(result.getResponse().getContentAsByteArray()), result);
    }

    JsonNode putPref(Who who, String body, int code) throws Exception { return send(put(PATH).content(body), who.token(), code).body(); }
    JsonNode saved(Who who, String body) throws Exception {
        var out = putPref(who, body, 200);
        ContractSchemas.validate("NeighborPreference", out);
        return out;
    }

    @Test
    void unauthenticatedIs401AndGuestIs403OnBothRoutes() throws Exception {
        var guest = account("guest");
        send(get(PATH), null, 401);
        send(put(PATH).content(ON), null, 401);
        send(get(PATH), guest.token(), 403);
        send(put(PATH).content(ON), guest.token(), 403);
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_preferences WHERE user_id=?", Integer.class, guest.userId())).isZero();
    }

    @Test
    void neverSetReadsOffWithoutAreaAndIsNotCached() throws Exception {
        var member = account("phone");
        var reply = send(get(PATH), member.token(), 200);
        ContractSchemas.validate("NeighborPreference", reply.body());
        assertThat(reply.body().get("help_requests").asBoolean()).isFalse();
        assertThat(reply.body().get("area_updated_at").isNull()).isTrue();
        assertThat(reply.body().has("latitude")).isFalse();
        assertThat(reply.body().has("longitude")).isFalse();
        var headers = reply.raw().getResponse();
        assertThat(headers.getHeader("Cache-Control")).isEqualTo("no-store");
        assertThat(headers.getHeader("X-Request-Id")).isNotBlank();
    }

    @Test
    void turningOnRoundsAreaToTwoDecimalsAndReadsBack() throws Exception {
        var member = account("phone");
        var reply = send(put(PATH).content(ON), member.token(), 200);
        var out = reply.body();
        ContractSchemas.validate("NeighborPreference", out);
        assertThat(out.get("help_requests").asBoolean()).isTrue();
        assertThat(out.get("latitude").asDouble()).isEqualTo(40.71);
        assertThat(out.get("longitude").asDouble()).isEqualTo(-74.01);
        assertThat(out.get("area_updated_at").asText()).isNotBlank();
        assertThat(reply.raw().getResponse().getHeader("Cache-Control")).isEqualTo("no-store");
        assertThat(reply.raw().getResponse().getHeader("X-Request-Id")).isNotBlank();
        assertThat(send(get(PATH), member.token(), 200).body()).isEqualTo(out);
    }

    @Test
    void turningOnStoresTheAdultAttestationWithATimestamp() throws Exception {
        var member = account("phone");
        saved(member, ON);
        assertThat(db.queryForObject("SELECT adult_confirmed_at IS NOT NULL FROM neighbor_preferences WHERE user_id=?",
                Boolean.class, member.userId())).isTrue();
    }

    @Test
    void turningOnNeedsAdultConfirmedTrue() throws Exception {
        var member = account("phone");
        var missing = putPref(member, "{\"help_requests\":true,\"latitude\":40.71,\"longitude\":-74.01}", 400);
        assertThat(missing.at("/error/code").asText()).isEqualTo("validation_failed");
        assertThat(missing.at("/error/details/0/field").asText()).isEqualTo("adult_confirmed");
        var no = putPref(member, ON.replace("\"adult_confirmed\":true", "\"adult_confirmed\":false"), 400);
        assertThat(no.at("/error/details/0/field").asText()).isEqualTo("adult_confirmed");
        assertThat(send(get(PATH), member.token(), 200).body().get("help_requests").asBoolean()).isFalse();
    }

    @Test
    void turningOnNeedsAnInRangeAreaAndRejectsZeroZero() throws Exception {
        var member = account("phone");
        String head = "{\"help_requests\":true,\"adult_confirmed\":true,";
        for (String area : new String[] {"\"longitude\":-74.01}", "\"latitude\":40.71}",
                "\"latitude\":91,\"longitude\":-74.01}", "\"latitude\":40.71,\"longitude\":181}",
                "\"latitude\":0,\"longitude\":0}", "\"latitude\":0.0,\"longitude\":0.0}"}) {
            var error = putPref(member, head + area, 400);
            assertThat(error.at("/error/code").asText()).as(area).isEqualTo("validation_failed");
            assertThat(error.at("/error/details/0/field").asText()).as(area).isIn("latitude", "longitude");
        }
        var zero = putPref(member, head + "\"latitude\":0,\"longitude\":0}", 400);
        assertThat(zero.at("/error/details/0/field").asText()).isEqualTo("latitude");
    }

    @Test
    void unknownPropertiesAreRejected() throws Exception {
        var member = account("phone");
        putPref(member, ON.replace("}", ",\"extra\":1}"), 400);
        putPref(member, "{\"help_requests\":true,\"adult_confirmed\":true,\"latitude\":40.71,\"longitude\":-74.01,\"radius\":5}", 400);
        putPref(member, "{}", 400);
    }

    @Test
    void sameAreaOnOpenIsAcceptedAndRepeatingAPutIsIdempotent() throws Exception {
        var member = account("phone");
        var first = saved(member, ON);
        var again = saved(member, ON);
        // A same-area PUT refreshes area_updated_at, so only the area itself is compared.
        assertThat(again.get("help_requests")).isEqualTo(first.get("help_requests"));
        assertThat(again.get("latitude")).isEqualTo(first.get("latitude"));
        assertThat(again.get("longitude")).isEqualTo(first.get("longitude"));
    }

    @Test
    void areaChangeWithinADayIsRateLimited() throws Exception {
        var member = account("phone");
        saved(member, ON);
        var error = putPref(member, ON.replace("40.7128", "40.7500"), 429);
        assertThat(error.at("/error/code").asText()).isEqualTo("rate_limited");
        assertThat(error.at("/error/details/0/code").asText()).isEqualTo("area_change_limited");
        assertThat(error.at("/error/details/0/field").asText()).isEqualTo("latitude");
        ContractSchemas.validate("Error", error);
        assertThat(send(get(PATH), member.token(), 200).body().get("latitude").asDouble()).isEqualTo(40.71);
    }

    @Test
    void areaChangeAfterADayIsAllowedUnder50kmAndRefusedOver() throws Exception {
        var member = account("phone");
        saved(member, ON);
        db.update("UPDATE neighbor_preferences SET area_updated_at = now() - interval '25 hours', last_area_change_at = now() - interval '25 hours' WHERE user_id=?", member.userId());
        // about 11 km north: allowed
        var near = saved(member, ON.replace("40.7128", "40.8128"));
        assertThat(near.get("latitude").asDouble()).isEqualTo(40.81);
        db.update("UPDATE neighbor_preferences SET area_updated_at = now() - interval '25 hours', last_area_change_at = now() - interval '25 hours' WHERE user_id=?", member.userId());
        // about 111 km north: refused even after a day
        var far = putPref(member, ON.replace("40.7128", "41.8128"), 429);
        assertThat(far.at("/error/details/0/code").asText()).isEqualTo("area_change_limited");
        assertThat(send(get(PATH), member.token(), 200).body().get("latitude").asDouble()).isEqualTo(40.81);
    }

    @Test
    void turningOffDeletesTheStoredAreaAndRejectsExtras() throws Exception {
        var member = account("phone");
        saved(member, ON);
        putPref(member, "{\"help_requests\":false,\"latitude\":40.71}", 400);
        putPref(member, "{\"help_requests\":false,\"adult_confirmed\":true}", 400);
        assertThat(send(get(PATH), member.token(), 200).body().get("help_requests").asBoolean()).isTrue();
        var off = saved(member, "{\"help_requests\":false}");
        assertThat(off.get("help_requests").asBoolean()).isFalse();
        assertThat(off.get("area_updated_at").isNull()).isTrue();
        assertThat(off.has("latitude")).isFalse();
        assertThat(off.has("longitude")).isFalse();
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_preferences WHERE user_id=? AND (area IS NOT NULL OR area_updated_at IS NOT NULL)",
                Integer.class, member.userId())).isZero();
        assertThat(send(get(PATH), member.token(), 200).body()).isEqualTo(off);
    }

    @Test
    void offThenOnWithADifferentAreaWithinADayIsRateLimited() throws Exception {
        var member = account("phone");
        saved(member, ON);
        saved(member, "{\"help_requests\":false}");
        var error = putPref(member, ON.replace("40.7128", "40.7500"), 429);
        assertThat(error.at("/error/details/0/code").asText()).isEqualTo("area_change_limited");
        assertThat(send(get(PATH), member.token(), 200).body().get("help_requests").asBoolean()).isFalse();
    }

    @Test
    void optInAndOptOutAreAuditedWithoutCoordinates() throws Exception {
        var member = account("phone");
        saved(member, ON);
        saved(member, "{\"help_requests\":false}");
        var rows = db.queryForList("SELECT action, resource, resource_id, coalesce(reason,'') AS reason FROM audit_events WHERE actor_id=? AND action LIKE 'neighbor.%'",
                member.userId());
        assertThat(rows).hasSize(2);
        assertThat(rows.stream().map(Object::toString).reduce("", String::concat))
                .doesNotContain("40.7").doesNotContain("74.0");
    }

    @Test
    void anotherAccountNeverSeesThisAccountsArea() throws Exception {
        var a = account("phone");
        var b = account("phone");
        saved(a, ON);
        var other = send(get(PATH), b.token(), 200).body();
        assertThat(other.get("help_requests").asBoolean()).isFalse();
        assertThat(other.has("latitude")).isFalse();
    }

    @Test
    void stalePurgeClearsOnlyTheAreaAndKeepsTheOptIn() throws Exception {
        var stale = account("phone");
        var fresh = account("phone");
        saved(stale, ON);
        saved(fresh, ON);
        db.update("UPDATE neighbor_preferences SET area_updated_at = now() - interval '15 days' WHERE user_id=?", stale.userId());
        db.update("INSERT INTO account_holds(user_id,reference,placed_by) VALUES(?,'Case 1','owner')", stale.userId());
        controller.purgeStale();
        assertThat(db.queryForObject("SELECT area IS NOT NULL FROM neighbor_preferences WHERE user_id=?", Boolean.class, stale.userId()))
                .as("a legal hold keeps the area").isTrue();
        db.update("DELETE FROM account_holds WHERE user_id=?", stale.userId());
        controller.purgeStale();
        assertThat(db.queryForObject("SELECT area IS NULL AND area_updated_at IS NULL AND adult_confirmed_at IS NOT NULL FROM neighbor_preferences WHERE user_id=?",
                Boolean.class, stale.userId())).isTrue();
        var after = send(get(PATH), stale.token(), 200).body();
        assertThat(after.get("help_requests").asBoolean()).isTrue();
        assertThat(after.has("latitude")).isFalse();
        assertThat(after.get("area_updated_at").isNull()).isTrue();
        assertThat(db.queryForObject("SELECT area IS NOT NULL FROM neighbor_preferences WHERE user_id=?", Boolean.class, fresh.userId())).isTrue();
    }

    @Test
    void suspendingAProviderDeletesTheRowAndBlocksTurningOn() throws Exception {
        var member = account("phone");
        saved(member, ON);
        db.update("""
                INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,created_at,updated_at)
                VALUES(?,4828,ST_SetSRID(ST_MakePoint(-74.01,40.71),4326)::geography,'coarse','America/New_York',now(),now())
                """, member.userId());
        String staff = "usr_staff-" + UUID.randomUUID();
        db.update("INSERT INTO users(id,account_type) VALUES(?,'staff')", staff);
        db.update("INSERT INTO staff_accounts(user_id,email,password_hash,role) VALUES(?,?,'not-a-real-hash','owner')", staff,
                staff.substring(4, 24).toLowerCase() + "@example.com");
        var owner = new PlugPrincipal(staff, "ses_staff", Set.of(PlugPrincipal.SCOPE_ADMIN), true);
        mvc.perform(post("/v1/admin/providers/" + member.userId() + "/standing").contentType("application/json")
                .content("{\"standing\":\"suspended\",\"reason\":\"Safety review\"}")
                .with(SecurityMockMvcRequestPostProcessors.authentication(new UsernamePasswordAuthenticationToken(owner, null, List.of()))))
                .andExpect(status().isOk());
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_preferences WHERE user_id=? AND (area IS NOT NULL OR area_updated_at IS NOT NULL OR adult_confirmed_at IS NOT NULL)", Integer.class, member.userId())).isZero();
        assertThat(send(get(PATH), member.token(), 200).body().get("help_requests").asBoolean()).isFalse();
        assertThat(putPref(member, ON, 403).at("/error/code").asText()).isEqualTo("forbidden");
    }

    @Test
    void coordinatesNeverReachTheLogs(CapturedOutput output) throws Exception {
        var member = account("phone");
        saved(member, ON);
        send(get(PATH), member.token(), 200);
        putPref(member, ON.replace("40.7128", "40.7500"), 429);
        assertThat(withoutClockValues(output.getAll())).doesNotContain("40.71").doesNotContain("40.75").doesNotContain("-74.0");
    }

    /// Log times (23:00:40.754), duration_ms and Spring's startup seconds can contain the digits of a test coordinate.
    static String withoutClockValues(String log) {
        return log.replaceAll("\\d{2}:\\d{2}:\\d{2}\\.\\d+|duration_ms=\\d+(\\.\\d+)?|in \\d+(\\.\\d+)? seconds \\(process running for \\d+(\\.\\d+)?\\)", "");
    }
}
