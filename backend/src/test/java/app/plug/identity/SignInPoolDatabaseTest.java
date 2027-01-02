package app.plug.identity;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.springframework.test.context.TestPropertySource;

// A sign-in that holds one connection while asking for a second stops the whole service once
// as many callers as the pool has connections do it together. Two connections make that easy.
@TestPropertySource(properties = {"spring.datasource.hikari.maximum-pool-size=2", "spring.datasource.hikari.minimum-idle=1"})
class SignInPoolDatabaseTest extends IdentityTestSupport {
    private static final int CALLERS = 8;

    @Test
    void parallelStaffSignInsAndRefreshesNeverWaitForASecondConnection() throws Exception {
        List<String> refreshTokens = new ArrayList<>();
        for (int i = 0; i < 4; i++) refreshTokens.add(refreshTokenOf(signInAsGuest()));

        assertThat(together(i -> post("/v1/staff/login", "{\"email\":\"pool" + i + "@example.com\",\"password\":\"wrong password\"}")
                .andReturn().getResponse().getStatus())).containsOnly(202);
        assertThat(together(i -> post("/v1/staff/login/verify", "{\"challenge_id\":\"slc_pool-" + i + "\",\"code\":\"123456\"}")
                .andReturn().getResponse().getStatus())).containsOnly(400);
        assertThat(together(i -> i >= refreshTokens.size() ? 200
                : post("/v1/auth/refresh", "{\"refresh_token\":\"" + refreshTokens.get(i) + "\"}")
                        .andReturn().getResponse().getStatus())).containsOnly(200);
    }

    // Ten sign-ins are inside the password check while an ordinary route is called again and again.
    // Holding a connection there would leave none, and the ordinary call would fail after the pool's 3 seconds.
    @Test
    void anOrdinaryRouteAnswersWhileTenStaffSignInsAreInProgress() throws Exception {
        String member = accessTokenOf(signInAsGuest());
        int signIns = 10;
        var start = new CyclicBarrier(signIns + 1);
        var finished = new java.util.concurrent.atomic.AtomicInteger();
        try (var pool = Executors.newFixedThreadPool(signIns)) {
            List<java.util.concurrent.Future<Integer>> logins = new ArrayList<>();
            for (int i = 0; i < signIns; i++) {
                String login = "{\"email\":\"busy" + i + "@example.com\",\"password\":\"wrong password\"}";
                logins.add(pool.submit(() -> {
                    start.await(10, TimeUnit.SECONDS);
                    int status = post("/v1/staff/login", login).andReturn().getResponse().getStatus();
                    finished.incrementAndGet();
                    return status;
                }));
            }
            start.await(10, TimeUnit.SECONDS);
            int whileAllTen = 0;
            while (finished.get() < signIns) {
                assertThat(get("/v1/me", member).andReturn().getResponse().getStatus()).isEqualTo(200);
                if (finished.get() == 0) whileAllTen++;
            }
            assertThat(whileAllTen).as("ordinary calls answered with all ten still in progress").isPositive();
            for (var login : logins) assertThat(login.get()).isEqualTo(202);
        }
    }

    @Test
    void mailThatHangsHoldsNoConnection() throws Exception {
        jdbc.update("INSERT INTO users (id, account_type) VALUES ('usr_pool','staff')");
        String hash = new org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder(4).encode("right password");
        jdbc.update("INSERT INTO staff_accounts (user_id, email, password_hash, role) VALUES ('usr_pool','hang@example.com',?,'owner')", hash);
        var release = new CountDownLatch(1);
        mail.onSend = () -> {
            try {
                release.await(20, TimeUnit.SECONDS);
            } catch (InterruptedException stopped) {
                Thread.currentThread().interrupt();
            }
        };
        try (var pool = Executors.newFixedThreadPool(3)) {
            for (int i = 0; i < 3; i++) {
                pool.submit(() -> post("/v1/staff/login", "{\"email\":\"hang@example.com\",\"password\":\"right password\"}"));
            }
            Thread.sleep(1500);
            assertThat(signInAsGuest().has("access_token")).isTrue();
            release.countDown();
        }
    }

    private interface Call {
        int status(int caller) throws Exception;
    }

    private static List<Integer> together(Call call) throws Exception {
        var start = new CyclicBarrier(CALLERS);
        List<Callable<Integer>> calls = new ArrayList<>();
        for (int i = 0; i < CALLERS; i++) {
            int caller = i;
            calls.add(() -> {
                start.await(10, TimeUnit.SECONDS);
                return call.status(caller);
            });
        }
        try (var pool = Executors.newFixedThreadPool(CALLERS)) {
            List<Integer> statuses = new ArrayList<>();
            for (var result : pool.invokeAll(calls)) statuses.add(result.get());
            return statuses;
        }
    }
}
