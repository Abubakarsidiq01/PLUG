package app.plug.foundation;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.ApplicationContext;
import org.springframework.http.MediaType;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;

/// Staging with the fly.toml flags starts without PLUG_JWT_ISSUER and PLUG_JWT_AUDIENCE: only the old ask route used them.
@Tag("database")
@SpringBootTest(properties = {
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false", "plug.requests-v2.anthropic-api-key=not-a-real-key",
        "plug.provider-inbox.enabled=true", "plug.account-safety.enabled=true",
        "PLUG_IDENTITY_PEPPER=phase2-testing-pepper-not-used-in-production", "PLUG_APPLE_CLIENT_ID=app.plug.test",
        "PLUG_MIGRATION_DATABASE_URL=${PLUG_DATABASE_URL:jdbc:postgresql://127.0.0.1:5432/plug}",
        "PLUG_MIGRATION_DATABASE_USER=${PLUG_DATABASE_USER:plug}", "PLUG_MIGRATION_DATABASE_PASSWORD=${PLUG_DATABASE_PASSWORD}"})
@ActiveProfiles("staging")
@AutoConfigureMockMvc
class StagingStartDatabaseTest {
    @Autowired ApplicationContext context;
    @Autowired MockMvc mvc;

    @Test void startsWithoutTheOldTokenSettings() throws Exception {
        assertThat(context.getBeansOfType(JwtDecoder.class)).isEmpty();
        mvc.perform(post("/v1/requests").contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isUnauthorized());
    }
}
