package app.plug.request;

import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import java.sql.Timestamp;
import java.time.Duration;
import java.time.Instant;
import java.util.Base64;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.transaction.PlatformTransactionManager;

/// Provider APNs device registration and durable selection-push delivery (V37).
@Tag("database")
@SpringBootTest(properties = {
        "plug.requests-v2.enabled=true",
        "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
class ProviderPushTest {
    private static final String KEY = Base64.getEncoder().encodeToString(new byte[32]);
    private static final String PEPPER = "phase2-testing-pepper-not-used-in-production";

    @Autowired JdbcTemplate jdbc;
    @Autowired PlatformTransactionManager manager;
    private final java.util.List<String> users = new java.util.ArrayList<>();

    @AfterEach void cleanup() {
        for (String user : users) {
            jdbc.update("DELETE FROM request_reservations WHERE provider_id=?", user);
            jdbc.update("DELETE FROM request_offers WHERE provider_id=?", user);
            jdbc.update("DELETE FROM request_matches WHERE provider_id=?", user);
            jdbc.update("DELETE FROM requests WHERE user_id=?", user);
            jdbc.update("DELETE FROM account_settings WHERE user_id=?", user);
            jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
            jdbc.update("DELETE FROM provider_push_devices WHERE user_id=?", user);
            jdbc.update("DELETE FROM sessions WHERE user_id=?", user);
            jdbc.update("DELETE FROM users WHERE id=?", user);
        }
        users.clear();
    }

    private PlugPrincipal createSession(String prefix) {
        String userId = "usr_" + prefix + "_" + UUID.randomUUID();
        String sessionId = "ses_" + UUID.randomUUID();
        String chainId = "chn_" + UUID.randomUUID();
        users.add(userId);
        jdbc.update("INSERT INTO users(id,account_type,status) VALUES(?,'guest','active')", userId);
        jdbc.update("INSERT INTO sessions(id,user_id,chain_id,access_token_hash,refresh_token_hash,"
                + "access_expires_at,refresh_expires_at) VALUES(?,?,?,?,?,now()+interval '1 hour',now()+interval '7 days')",
                sessionId, userId, chainId, "ah_" + UUID.randomUUID(), "rh_" + UUID.randomUUID());
        return new PlugPrincipal(userId, sessionId, java.util.Set.of(PlugPrincipal.SCOPE_GUEST), false);
    }

    private String pendingReservation(String customerId, String providerId) {
        String reqId = "req_" + UUID.randomUUID();
        String offerId = "off_" + UUID.randomUUID();
        String matchId = "mat_" + UUID.randomUUID();
        String rsvId = "rsv_" + UUID.randomUUID();
        Instant now = Instant.now();
        jdbc.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at)"
                + " VALUES(?,?,'Haircut','user_selected',now(),now(),now()+interval '2 hours')", reqId, customerId);
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,wave,notified_at,replied_at)"
                + " VALUES(?,?,'app',?,500,0.9,1,now(),now())", matchId, reqId, providerId);
        jdbc.update("INSERT INTO request_offers(id,request_id,provider_id,service_name,price_cents,currency,"
                + "available_at,expires_at,observed_at,truth_label,source,distance_m)"
                + " VALUES(?,?,?,'Haircut',3000,'USD',now()+interval '1 hour',now()+interval '75 minutes',now(),'confirmed','portal',500)",
                offerId, reqId, providerId);
        jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at)"
                + " VALUES(?,?,?,?,'pending','K7QM',?,now())", rsvId, reqId, offerId, providerId,
                Timestamp.from(now.plus(Duration.ofMinutes(15))));
        return matchId;
    }

    @Test
    void registersRotatesReassignsAndForgetsOnLogout() {
        ProviderPush push = new ProviderPush(jdbc, manager, new SupplierPhones(PEPPER, KEY), "sandbox",
                (t, m, d) -> 200);
        PlugPrincipal first = createSession("p1");
        PlugPrincipal second = createSession("p2");

        String tokenA = "a".repeat(64);
        String tokenB = "b".repeat(64);
        assertThatThrownBy(() -> push.register(first, tokenA, "production"))
                .isInstanceOf(ApiException.class);

        var d1 = push.register(first, tokenA, "sandbox");
        assertThat(d1.deviceId()).startsWith("dev_");
        // Rotating token for the same chain replaces the old token.
        push.register(first, tokenB, "sandbox");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM provider_push_devices WHERE user_id=?",
                Integer.class, first.userId())).isEqualTo(1);
        // Reassigning the same device token to another account removes it from the first.
        push.register(second, tokenB, "sandbox");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM provider_push_devices WHERE user_id=?",
                Integer.class, first.userId())).isZero();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM provider_push_devices WHERE user_id=?",
                Integer.class, second.userId())).isEqualTo(1);
        // Logout trigger removes the device row immediately.
        jdbc.update("UPDATE sessions SET revoked_at=now(),revoked_reason='logout' WHERE id=?", second.sessionId());
        assertThat(jdbc.queryForObject("SELECT count(*) FROM provider_push_devices WHERE user_id=?",
                Integer.class, second.userId())).isZero();
    }

    @Test
    void deliversOnceClaimsBeforeIoStopsOnUnknownErrorAndRemoves410() {
        AtomicInteger calls = new AtomicInteger();
        AtomicReference<String> seenMatch = new AtomicReference<>();
        AtomicInteger status = new AtomicInteger(200);
        ProviderPush push = new ProviderPush(jdbc, manager, new SupplierPhones(PEPPER, KEY), "sandbox", (token, match, deadline) -> {
            calls.incrementAndGet();
            seenMatch.set(match);
            if (status.get() == -1) throw new RuntimeException("transport lost");
            return status.get();
        });

        PlugPrincipal customer = createSession("cust");
        PlugPrincipal provider = createSession("prov");
        jdbc.update("INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,accepting,created_at,updated_at)"
                + " VALUES(?,8000,ST_SetSRID(ST_MakePoint(-92.714,32.528),4326)::geography,'coarse','UTC',true,now(),now())", provider.userId());
        jdbc.update("INSERT INTO account_settings(user_id,kind,revision,choices)"
                + " VALUES(?,'notifications',1,'{\"provider_matches\":true}'::jsonb)", provider.userId());
        String token = "c".repeat(64);
        push.register(provider, token, "sandbox");
        String matchId = pendingReservation(customer.userId(), provider.userId());

        assertThat(push.deliverOne()).isTrue();
        assertThat(calls.get()).isEqualTo(1);
        assertThat(seenMatch.get()).isEqualTo(matchId);
        // Second call never resends the already-claimed reservation.
        assertThat(push.deliverOne()).isFalse();
        assertThat(calls.get()).isEqualTo(1);

        // Unknown transport error leaves claim terminal (no blind retry).
        status.set(-1);
        pendingReservation(customer.userId(), provider.userId());
        assertThat(push.deliverOne()).isFalse();
        assertThat(calls.get()).isEqualTo(2);
        assertThat(push.deliverOne()).isFalse();
        assertThat(calls.get()).isEqualTo(2);

        // 410 from APNs removes the dead token.
        status.set(410);
        pendingReservation(customer.userId(), provider.userId());
        assertThat(push.deliverOne()).isTrue();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM provider_push_devices WHERE user_id=?",
                Integer.class, provider.userId())).isZero();

        // Sweep removes expired-session devices cleanly.
        push.register(provider, "d".repeat(64), "sandbox");
        jdbc.update("UPDATE sessions SET access_expires_at=now()-interval '2 minutes', refresh_expires_at=now()-interval '1 minute' WHERE id=?", provider.sessionId());
        push.sweep();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM provider_push_devices WHERE user_id=?",
                Integer.class, provider.userId())).isZero();
    }
}
