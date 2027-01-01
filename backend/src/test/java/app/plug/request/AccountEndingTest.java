package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import java.time.Duration;
import java.util.List;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;

/// Deleting an account ends its live work on both sides at once, and never harms the other person.
class AccountEndingTest extends AccountDeletionSupport {
    @Test void aCustomerWhoLeavesCancelsOpenAndBookedRequestsAndThePlannedVisit() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = confirmed(customer, provider);
        String open = ask(customer);
        var before = json(read(provider, "/v1/providers/me").andExpect(status().isOk())).path("score");

        deleteAccount(customer).andExpect(status().isNoContent());

        assertThat(List.of(requestStatus(booking.requestId()), requestStatus(open))).containsOnly("canceled");
        assertThat(reservation(booking.requestId())).isEqualTo("canceled");
        service.workOnce();
        assertThat(contacted(open)).as("a deleted customer's request reaches nobody").isEmpty();
        var item = json(read(provider, "/v1/providers/me/inbox").andExpect(status().isOk())).at("/items/0");
        assertThat(item.path("status").asText()).isEqualTo("closed");
        assertThat(item.at("/reservation/status").asText()).isEqualTo("canceled");
        assertThat(json(read(provider, "/v1/providers/me").andExpect(status().isOk())).path("score")).isEqualTo(before);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM customer_cancellations WHERE request_id=?", Integer.class,
                booking.requestId())).isZero();
    }

    @Test void aProviderWhoLeavesCancelsTheBookingAndTheCustomerIsNotPenalized() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = confirmed(customer, provider);

        deleteAccount(provider).andExpect(status().isNoContent());

        var resource = json(read(customer, "/v1/requests/" + booking.requestId()).andExpect(status().isOk()));
        ContractSchemas.validate("RequestResource", resource);
        assertThat(resource.path("status").asText()).isEqualTo("canceled");
        assertThat(resource.at("/reservation/status").asText()).isEqualTo("canceled");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM customer_cancellations WHERE user_id=?", Integer.class, userId(customer))).isZero();
    }

    @Test void aWaitingChoiceGoesBackToTheOtherOffers() throws Exception {
        var two = providers(2);
        var customer = guest();
        String id = waiting(customer);
        String gone = offer(two.get(0), id, "First");
        String stays = offer(two.get(1), id, "Second");
        service.workOnce();
        post(customer, "/v1/requests/" + id + "/select", "{\"offer_id\":\"" + gone + "\"}").andExpect(status().isOk());

        deleteAccount(two.get(0)).andExpect(status().isNoContent());

        assertThat(requestStatus(id)).isEqualTo("ranked");
        assertThat(reservation(id)).isEqualTo("released");
        assertThat(json(read(customer, "/v1/requests/" + id + "/offers").andExpect(status().isOk())).findValuesAsText("offer_id"))
                .containsExactly(stays);
    }

    @Test void anotherProvidersConfirmedBookingSurvivesTheLosingProvidersDeletion() throws Exception {
        var two = providers(2);
        var customer = guest();
        String id = waiting(customer);
        String chosen = offer(two.get(0), id, "First");
        offer(two.get(1), id, "Second");
        service.workOnce();
        post(customer, "/v1/requests/" + id + "/select", "{\"offer_id\":\"" + chosen + "\"}").andExpect(status().isOk());
        service.decide(userId(two.get(0)), matchId(id, two.get(0)), "confirm");

        deleteAccount(two.get(1)).andExpect(status().isNoContent());

        assertThat(requestStatus(id)).isEqualTo("confirmed");
        assertThat(reservation(id)).isEqualTo("confirmed");
    }

    @Test void aVisitWhoseTimeHasPassedIsLeftToSettleAndStillCompletes() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = confirmed(customer, provider);
        CLOCK.now = START.plus(Duration.ofMinutes(21));

        deleteAccount(provider).andExpect(status().isNoContent());
        assertThat(requestStatus(booking.requestId())).isEqualTo("confirmed");
        var refused = json(post(customer, "/v1/requests/" + booking.requestId() + "/messages", "{\"kind\":\"text\",\"body\":\"Hello\"}")
                .andExpect(status().isConflict()));
        assertThat(refused.at("/error/details/0/code").asText()).as("nobody can write to a deleted account").isEqualTo("messages_closed");

        // The provider answered nothing. The customer's "completed" settles alone after 48 hours, and
        // crediting a deleted provider must not fail the customer's request or write new scores.
        jdbc.update("DELETE FROM score_history WHERE provider_id=?", userId(provider));
        post(customer, "/v1/requests/" + booking.requestId() + "/outcome", "{\"response\":\"completed\"}").andExpect(status().isOk());
        CLOCK.now = CLOCK.now.plus(Duration.ofHours(49));
        service.workOnce();
        assertThat(requestStatus(booking.requestId())).isEqualTo("completed");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM score_history WHERE provider_id=?", Integer.class, userId(provider))).isZero();
        post(customer, "/v1/requests/" + booking.requestId() + "/rating", "{\"score\":80}");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM reputation_history WHERE provider_id=? AND cause='rating_flagged'",
                Integer.class, userId(provider))).isZero();
    }

    /// A is B's customer and B is A's: locking "my requests, then my bookings" would cross and deadlock.
    @Test void twoPeopleBookedWithEachOtherCanDeleteAtTheSameMoment() throws Exception {
        for (int round = 0; round < 4; round++) {
            var pair = providers(2);
            JsonNode a = pair.get(0);
            JsonNode b = pair.get(1);
            var first = confirmed(a, b);
            var second = confirmed(b, a);
            var together = new CyclicBarrier(2);
            var pool = Executors.newFixedThreadPool(2);
            try {
                var results = List.of(a, b).stream().map(who -> pool.submit(() -> {
                    together.await(10, TimeUnit.SECONDS);
                    return deleteAccount(who).andReturn().getResponse().getStatus();
                })).toList();
                for (var result : results) assertThat(result.get(20, TimeUnit.SECONDS)).isEqualTo(204);
            } finally { pool.shutdownNow(); }
            assertThat(List.of(requestStatus(first.requestId()), requestStatus(second.requestId()))).containsOnly("canceled");
        }
    }

    @Test void deletingNeedsASignInFromTheLastTenMinutesAndARefreshDoesNotRenewIt() throws Exception {
        var person = guest();
        // guest() already refreshed once, so the chain has two sessions. Age only the first.
        jdbc.update("UPDATE sessions SET created_at=now()-interval '11 minutes' WHERE user_id=? AND revoked_at IS NOT NULL", userId(person));
        var error = json(deleteAccount(person).andExpect(status().isForbidden()));
        ContractSchemas.validate("Error", error);
        assertThat(error.at("/error/details/0/code").asText()).isEqualTo("recent_sign_in_required");
        assertThat(jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, userId(person))).isEqualTo("active");
        read(person, "/v1/me").andExpect(status().isOk());
    }
}
