package app.plug.foundation;

import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.security.PlugPrincipal;
import java.util.List;
import java.util.Set;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.web.servlet.MockMvc;

@SpringBootTest
@AutoConfigureMockMvc
class AdminRouteSecurityTest {
    @Autowired MockMvc mvc;

    private UsernamePasswordAuthenticationToken session(String scope, boolean mfa) {
        return new UsernamePasswordAuthenticationToken(
                new PlugPrincipal("test", "session", Set.of(scope), mfa), null, List.of());
    }

    @Test
    void evenVerifiedStaffCannotUseDraftOperationsOrChangeMethods() throws Exception {
        var admin = authentication(session("admin", true));
        mvc.perform(get("/v1/admin/flags/test").with(admin)).andExpect(status().isForbidden());
        mvc.perform(post("/v1/admin/requests/r1/recovery").with(admin)).andExpect(status().isForbidden());
        mvc.perform(delete("/v1/admin/suppliers/s1").with(admin)).andExpect(status().isForbidden());
        mvc.perform(post("/v1/admin/skills").with(admin)).andExpect(status().isForbidden());
    }

    @Test
    void reviewedPathsRequireAuthenticatedAdminAndMfa() throws Exception {
        String path = "/v1/admin/requests/r1/matches";
        var unverified = session("admin", true);
        unverified.setAuthenticated(false);
        for (var denied : List.of(unverified, session("admin", false), session("member", true))) {
            mvc.perform(get(path).with(authentication(denied))).andExpect(status().isForbidden());
        }
        // Without requests-v2 the authorized request reaches MVC but has no controller.
        mvc.perform(get(path).with(authentication(session("admin", true)))).andExpect(status().isNotFound());
    }
}
