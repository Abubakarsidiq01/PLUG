package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.JsonNode;
import java.time.Duration;
import java.time.Instant;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// Two people with a real booking between them, for the account deletion tests.
@Tag("database")
@SpringBootTest(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true", "plug.account-safety.enabled=true", "plug.ratings.enabled=true",
        "plug.neighbors.enabled=true", "plug.live-checks.enabled=true",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(AccountDeletionSupport.TimeConfiguration.class)
abstract class AccountDeletionSupport extends FanOutSupport {
    static final Instant START = ReservationTest.START;
    static final ReservationTest.MutableClock CLOCK = new ReservationTest.MutableClock();

    @TestConfiguration static class TimeConfiguration {
        @Bean @Primary RequestClock mutableRequestClock() { return new RequestClock(CLOCK); }
    }

    record Booking(JsonNode customer, JsonNode provider, String requestId, String matchId, String offerId) {}

    @BeforeEach void resetClock() { CLOCK.now = START; }

    /// Runs before the shared cleanup: these tables have no cascade from users.
    @AfterEach void removeBlocksAndChecks() {
        for (String user : users) {
            jdbc.update("DELETE FROM live_blocks WHERE blocker=? OR blocked=?", user, user);
            jdbc.update("DELETE FROM place_questions WHERE user_id=? AND NOT EXISTS (SELECT 1 FROM asks WHERE place_question_id=place_questions.id)", user);
        }
    }

    ResultActions read(JsonNode who, String path) throws Exception {
        return mvc.perform(MockMvcRequestBuilders.get(path).with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .header("Authorization", "Bearer " + who.get("access_token").asText()));
    }
    ResultActions deleteAccount(JsonNode who) throws Exception {
        return mvc.perform(MockMvcRequestBuilders.delete("/v1/me").with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .header("Authorization", "Bearer " + who.get("access_token").asText()).contentType(MediaType.APPLICATION_JSON));
    }
    JsonNode json(ResultActions result) throws Exception {
        return mapper.readTree(result.andReturn().getResponse().getContentAsString());
    }
    String matchId(String requestId, JsonNode provider) {
        return jdbc.queryForObject("SELECT match_id FROM request_matches WHERE request_id=? AND provider_id=?", String.class,
                requestId, userId(provider));
    }
    String waiting(JsonNode customer) throws Exception {
        String id = ask(customer);
        for (int n = 0; n < 3; n++) service.workOnce();
        assertThat(requestStatus(id)).isEqualTo("awaiting_responses");
        return id;
    }
    String offer(JsonNode provider, String requestId, String note) throws Exception {
        return json(post(provider, "/v1/requests/" + requestId + "/offers", "{\"price_cents\":3000,\"currency\":\"USD\",\"available_at\":\""
                + START.plus(Duration.ofMinutes(20)) + "\",\"note\":\"" + note + "\"}").andExpect(status().isCreated())).path("offer_id").asText();
    }
    Booking pending(JsonNode customer, JsonNode provider) throws Exception {
        String id = waiting(customer);
        String offer = offer(provider, id, "Two chairs free");
        service.workOnce();
        post(customer, "/v1/requests/" + id + "/select", "{\"offer_id\":\"" + offer + "\"}").andExpect(status().isOk());
        return new Booking(customer, provider, id, matchId(id, provider), offer);
    }
    Booking confirmed(JsonNode customer, JsonNode provider) throws Exception {
        var booking = pending(customer, provider);
        service.decide(userId(provider), booking.matchId(), "confirm");
        assertThat(requestStatus(booking.requestId())).isEqualTo("confirmed");
        return booking;
    }
    String reservation(String requestId) {
        return jdbc.queryForObject("SELECT status FROM request_reservations WHERE request_id=? ORDER BY created_at DESC LIMIT 1",
                String.class, requestId);
    }
}
