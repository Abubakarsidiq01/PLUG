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

    String token(String type) throws Exception {
        var session = mapper.readTree(mvc.perform(post("/v1/auth/guest").contentType("application/json")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .content("{\"consent_version\":\"2026-09-01\"}")).andExpect(status().isCreated()).andReturn().getResponse().getContentAsByteArray());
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
}
