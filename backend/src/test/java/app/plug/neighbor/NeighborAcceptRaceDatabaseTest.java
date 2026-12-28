package app.plug.neighbor;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;

/// Accept race (Must before the flag turns on): two accepts of different replies to one request at
/// the same instant, committed for real. Exactly one wins; the other is 409 already_accepted.
@Tag("database")
@SpringBootTest(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.neighbors.enabled=true", "plug.identity.pepper=phase4-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
class NeighborAcceptRaceDatabaseTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate db;
    final List<String> users = new ArrayList<>();

    @AfterEach void removeOnlyThisTestsRecords() {
        for (String user : users) {
            db.update("DELETE FROM request_idempotency WHERE user_id=?", user);
            db.update("DELETE FROM requests WHERE user_id=?", user);
        }
        for (String user : users) db.update("DELETE FROM users WHERE id=?", user);
    }

    String token() throws Exception {
        var session = mapper.readTree(mvc.perform(post("/v1/auth/guest").contentType("application/json")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .content("{\"consent_version\":\"2026-09-01\"}")).andReturn().getResponse().getContentAsByteArray());
        String id = session.at("/account/user_id").asText();
        users.add(id);
        db.update("UPDATE users SET account_type='phone' WHERE id=?", id);
        return session.get("access_token").asText();
    }

    @Test
    void twoConcurrentAcceptsLeaveExactlyOneAcceptedReply() throws Exception {
        String bearer = "Bearer " + token();
        String asker = users.getLast();
        String request = "req_" + UUID.randomUUID();
        Timestamp now = Timestamp.from(Instant.now());
        db.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at) VALUES(?,?,?,'awaiting_responses',?,?,?)",
                request, asker, "Patch a wall", now, now, Timestamp.from(Instant.now().plusSeconds(1800)));
        List<String> replies = new ArrayList<>();
        for (int n = 0; n < 2; n++) {
            token();
            String ask = "nbr_" + UUID.randomUUID();
            String reply = "nrp_" + UUID.randomUUID();
            // Only a still-opted-in helper's reply can be accepted.
            db.update("INSERT INTO neighbor_preferences(user_id,adult_confirmed_at) VALUES(?,now())", users.getLast());
            db.update("INSERT INTO neighbor_asks(id,request_id,asker_id,helper_id,distance_m,created_at) VALUES(?,?,?,?,500,?)",
                    ask, request, asker, users.getLast(), now);
            db.update("INSERT INTO neighbor_replies(id,ask_id,request_id,price_cents,note,replied_at) VALUES(?,?,?,NULL,NULL,?)",
                    reply, ask, request, now);
            replies.add(reply);
        }
        var barrier = new CyclicBarrier(2);
        var pool = Executors.newFixedThreadPool(2);
        try {
            List<Future<Integer>> results = new ArrayList<>();
            for (String reply : replies) {
                results.add(pool.submit(() -> {
                    barrier.await(10, TimeUnit.SECONDS);
                    return mvc.perform(post("/v1/requests/" + request + "/neighbor-replies/" + reply + "/accept")
                            .header("Authorization", bearer).header("Idempotency-Key", "accept-" + UUID.randomUUID())
                            .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                            .andReturn().getResponse().getStatus();
                }));
            }
            List<Integer> codes = new ArrayList<>();
            for (var result : results) codes.add(result.get(30, TimeUnit.SECONDS));
            assertThat(codes).containsExactlyInAnyOrder(200, 409);
        } finally {
            pool.shutdownNow();
        }
        assertThat(db.queryForObject("SELECT count(*) FROM neighbor_replies WHERE request_id=? AND accepted_at IS NOT NULL",
                Integer.class, request)).isEqualTo(1);
    }
}
