package app.plug.foundation;

import static org.mockito.Mockito.when;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.security.SessionAuthenticator;
import java.util.Optional;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.dao.QueryTimeoutException;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.CannotCreateTransactionException;

@SpringBootTest
@AutoConfigureMockMvc
class SessionLookupFailureTest {
    @Autowired MockMvc mvc;
    @MockitoBean SessionAuthenticator sessions;

    @Test void infrastructureFailuresDoNotChallengeCredentialsOrContinueToControllers() throws Exception {
        when(sessions.authenticate("pat_test"))
                .thenThrow(new QueryTimeoutException("private query"))
                .thenThrow(new CannotCreateTransactionException("private pool"))
                .thenReturn(Optional.empty());
        for (int n = 0; n < 2; n++) {
            mvc.perform(get("/v1/me").header("Authorization", "Bearer pat_test"))
                    .andExpect(status().isInternalServerError())
                    .andExpect(header().doesNotExist("WWW-Authenticate"))
                    .andExpect(jsonPath("$.error.code").value("internal_error"))
                    .andExpect(jsonPath("$.error.message").value("The request could not be completed."))
                    .andExpect(jsonPath("$.error.request_id").isNotEmpty());
        }
        mvc.perform(get("/v1/me").header("Authorization", "Bearer pat_test"))
                .andExpect(status().isUnauthorized())
                .andExpect(header().string("WWW-Authenticate", "Bearer"));
    }
}
