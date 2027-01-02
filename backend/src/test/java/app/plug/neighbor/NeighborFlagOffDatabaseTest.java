package app.plug.neighbor;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.UUID;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.annotation.Transactional;

/// Contract 0.14.0: with plug.neighbors.enabled off (the default, set explicitly here) both
/// preference routes are 404 "whatever the caller sends", for a member and for a guest.
/// 0.15.0: the message routes too.
/// Anonymous callers get 404 too: while the flag is off the security gate lets everyone reach the missing handler.
@Tag("database")
@SpringBootTest(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.neighbors.enabled=false", "plug.identity.pepper=phase4-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Transactional
class NeighborFlagOffDatabaseTest {
    static final String PATH = "/v1/neighbors/me/preferences";
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate db;
    @Autowired org.springframework.context.ApplicationContext context;

    /// Flag off: no fan-out hook exists, so routing and the paid offer flow run exactly as before.
    @Test
    void noNeighborBeanExistsSoThePaidFlowIsUnchanged() {
        org.assertj.core.api.Assertions.assertThat(context.getBeanNamesForType(app.plug.request.RoutedRequestHook.class)).isEmpty();
        org.assertj.core.api.Assertions.assertThat(context.getBeanNamesForType(NeighborAskController.class)).isEmpty();
        org.assertj.core.api.Assertions.assertThat(context.getBeanNamesForType(NeighborMessageController.class)).isEmpty();
    }

    String token(String type) throws Exception {
        var session = mapper.readTree(mvc.perform(post("/v1/auth/guest").contentType("application/json")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .content("{\"consent_version\":\"2026-12-29\"}")).andExpect(status().isCreated()).andReturn().getResponse().getContentAsByteArray());
        if (!type.equals("guest")) db.update("UPDATE users SET account_type=? WHERE id=?", type, session.at("/account/user_id").asText());
        return session.get("access_token").asText();
    }

    @Test
    void anonymousCallersGet404WhileTheFlagIsOff() throws Exception {
        mvc.perform(get(PATH)).andExpect(status().isNotFound());
        mvc.perform(put(PATH).contentType("application/json").content("{\"help_requests\":false}")).andExpect(status().isNotFound());
    }

    @Test
    void bothRoutesAre404ForMemberAndGuestWhileTheFlagIsOff() throws Exception {
        for (String type : new String[] {"phone", "guest"}) {
            String bearer = "Bearer " + token(type);
            mvc.perform(get(PATH).header("Authorization", bearer).with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                    .andExpect(status().isNotFound()).andExpect(jsonPath("$.error.code").value("not_found"));
            mvc.perform(put(PATH).header("Authorization", bearer).contentType("application/json")
                    .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                    .content("{\"help_requests\":true,\"adult_confirmed\":true,\"latitude\":40.71,\"longitude\":-74.01}"))
                    .andExpect(status().isNotFound());
            mvc.perform(put(PATH).header("Authorization", bearer).contentType("application/json")
                    .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                    .content("{\"nonsense\":1}"))
                    .andExpect(status().isNotFound());
        }
    }

    @Test
    void askAndReplyRoutesAre404ForMemberGuestAndAnonymousWhileTheFlagIsOff() throws Exception {
        for (String type : new String[] {"phone", "guest", "anonymous"}) {
            String bearer = type.equals("anonymous") ? null : "Bearer " + token(type);
            for (var request : java.util.List.of(get("/v1/neighbors/me/asks"),
                    post("/v1/neighbors/me/asks/nbr_x/reply").content("{\"price_cents\":null}"),
                    get("/v1/requests/req_x/neighbor-replies"),
                    post("/v1/requests/req_x/neighbor-replies/nrp_x/accept"),
                    get("/v1/neighbors/replies/nrp_x/messages").param("after", "nmg_x"),
                    post("/v1/neighbors/replies/nrp_x/messages").content("{\"body\":\"hi\"}"),
                    post("/v1/neighbors/replies/nrp_x/messages/close"))) {
                if (bearer != null) request.header("Authorization", bearer);
                mvc.perform(request.contentType("application/json").header("Idempotency-Key", "flag-off-" + UUID.randomUUID())
                        .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                        .andExpect(status().isNotFound());
            }
        }
    }
}
