package app.plug.identity;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import org.springframework.test.context.TestPropertySource;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// A guest who creates an account keeps the searches they already made.
@TestPropertySource(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false"})
class GuestAskHistoryTest extends IdentityTestSupport {
    @Test
    void creatingAnAccountKeepsTheGuestsAsks() throws Exception {
        String guest = accessTokenOf(signInAsGuest());
        var ask = body(mvc.perform(MockMvcRequestBuilders.post("/v1/asks").header("Authorization", "Bearer " + guest)
                .header("Idempotency-Key", "guest-history-" + UUID.randomUUID()).contentType(MediaType.APPLICATION_JSON).content("""
                        {"text":"How long is the line at Walmart?","location":{"latitude":32.528,"longitude":-92.714,"precision":"coarse"}}"""))
                .andExpect(status().isCreated()));
        var before = body(get("/v1/asks", guest).andExpect(status().isOk()));
        assertEquals(ask.get("ask_id"), before.at("/items/0/ask_id"));

        var challenge = body(post("/v1/auth/phone/start", """
                {"phone_number":"+15551230031"}""").andExpect(status().isAccepted()));
        String member = accessTokenOf(body(post("/v1/auth/phone/verify", """
                {"challenge_id":"%s","code":"%s","consent_version":"%s"}"""
                .formatted(challenge.get("challenge_id").asText(), codes.latest(), CONSENT), guest).andExpect(status().isCreated())));

        assertEquals(before, body(get("/v1/asks", member).andExpect(status().isOk())));
        get("/v1/asks", guest).andExpect(status().isUnauthorized());
    }
}
