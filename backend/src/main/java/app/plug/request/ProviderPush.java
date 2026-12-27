package app.plug.request;

import app.plug.supply.sms.SupplierPhones;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

final class ProviderPush {
    record Device(String deviceId, String environment, Instant registeredAt) {}
    private record Claim(String device, String reservation, String match, String hash, byte[] sealed,
                         Instant deadline, Instant registered) {
        @Override public String toString() { return "Claim[redacted]"; }
    }
    interface Sender {
        int send(String token, String match, Instant deadline) throws Exception;
    }

    private final JdbcTemplate db;
    private final TransactionTemplate transaction;
    private final SupplierPhones vault;
    private final String environment;
    private final Sender sender;

    ProviderPush(JdbcTemplate db, PlatformTransactionManager manager, SupplierPhones vault,
                 String environment, Sender sender) {
        this.db = db;
        this.transaction = new TransactionTemplate(manager);
        this.vault = vault;
        this.environment = environment;
        this.sender = sender;
    }

    Device register(PlugPrincipal caller, String token, String target) {
        if (!environment.equals(target)) throw ApiException.dependencyUnavailable("Push environment unavailable.", 3600);
        String hash = vault.keyed("provider-push:" + environment + ":" + token);
        byte[] sealed = vault.encrypt(token, hash);
        return transaction.execute(status -> {
            var chains = db.queryForList("""
                    SELECT chain_id FROM sessions WHERE id=? AND user_id=? AND revoked_at IS NULL
                    AND refresh_expires_at>now() FOR UPDATE
                    """, String.class, caller.sessionId(), caller.userId());
            if (chains.isEmpty()) throw ApiException.unauthenticated("Sign in to continue.");
            String chain = chains.getFirst();
            // Remove a rotated APNs token, or a device reassigned to another account.
            db.update("""
                    DELETE FROM provider_push_devices WHERE environment=? AND
                    ((user_id=? AND chain_id=? AND token_hash<>?) OR
                    (token_hash=? AND (user_id<>? OR chain_id<>?)))
                    """, environment, caller.userId(), chain, hash, hash, caller.userId(), chain);
            return db.queryForObject("""
                    INSERT INTO provider_push_devices(id,environment,user_id,chain_id,token_hash,sealed_token)
                    VALUES(?,?,?,?,?,?) ON CONFLICT(environment,user_id,chain_id)
                    DO UPDATE SET sealed_token=excluded.sealed_token,registered_at=clock_timestamp()
                    RETURNING id,registered_at
                    """, (rs, row) -> new Device(rs.getString(1), environment, rs.getTimestamp(2).toInstant()),
                    "dev_" + UUID.randomUUID(), environment, caller.userId(), chain, hash, sealed);
        });
    }

    void sweep() {
        // Sessions are revoked on logout. Also age out devices whose login expired silently.
        db.update("""
                DELETE FROM provider_push_devices d WHERE id IN (
                  SELECT id FROM provider_push_devices p WHERE NOT EXISTS (
                    SELECT 1 FROM sessions s WHERE s.chain_id=p.chain_id AND s.user_id=p.user_id
                    AND s.revoked_at IS NULL AND s.refresh_expires_at>now()) LIMIT 100)
                """);
        db.update("""
                DELETE FROM provider_selection_push WHERE (reservation_id,device_id) IN (
                  SELECT reservation_id,device_id FROM provider_selection_push
                  WHERE claimed_at<now()-interval '1 day' LIMIT 200)
                """);
    }

    private static final String ELIGIBLE = """
            FROM request_reservations r
            JOIN request_matches m ON m.request_id=r.request_id AND m.provider_id=r.provider_id
            JOIN provider_push_devices d ON d.user_id=r.provider_id
            JOIN provider_profiles p ON p.user_id=d.user_id AND p.standing='active' AND p.retired_at IS NULL
            JOIN users u ON u.id=p.user_id AND u.status='active'
            JOIN account_settings a ON a.user_id=d.user_id AND a.kind='notifications'
                AND a.choices->>'provider_matches'='true'
            WHERE r.status='pending' AND r.confirm_by>now() AND d.environment=?
            AND EXISTS (SELECT 1 FROM sessions s WHERE s.chain_id=d.chain_id AND s.user_id=d.user_id
                AND s.revoked_at IS NULL AND s.refresh_expires_at>now())
            """;

    // Explicit claims are committed before talking to Apple. Unknown transport outcomes are
    // deliberately terminal. The Inbox remains authoritative after a failed or interrupted send.
    boolean deliverOne() {
        Claim next = transaction.execute(status -> {
            List<Claim> candidates = db.query("""
                    SELECT d.id,r.id,m.match_id,d.token_hash,d.sealed_token,r.confirm_by,d.registered_at
                    """ + ELIGIBLE + """
                    AND NOT EXISTS (SELECT 1 FROM provider_selection_push b
                                    WHERE b.reservation_id=r.id AND b.device_id=d.id)
                    AND (SELECT count(*) FROM provider_selection_push b WHERE b.device_id=d.id
                         AND b.claimed_at>now()-interval '1 hour') < ?
                    ORDER BY r.confirm_by,r.id,d.id LIMIT 1 FOR UPDATE OF d SKIP LOCKED
                    """, (rs, i) -> new Claim(rs.getString(1), rs.getString(2), rs.getString(3),
                    rs.getString(4), rs.getBytes(5), rs.getTimestamp(6).toInstant(), rs.getTimestamp(7).toInstant()),
                    environment, MatchService.NOTIFICATIONS_PER_HOUR);
            if (candidates.isEmpty()) return null;
            Claim c = candidates.getFirst();
            return db.update("""
                    INSERT INTO provider_selection_push(reservation_id,device_id)
                    VALUES(?,?) ON CONFLICT DO NOTHING
                    """, c.reservation(), c.device()) == 1 ? c : null;
        });
        if (next == null) return false;
        if (!Boolean.TRUE.equals(db.queryForObject("SELECT EXISTS(SELECT 1 " + ELIGIBLE
                + " AND r.id=? AND d.id=?)", Boolean.class, environment, next.reservation(), next.device()))) return true;
        int code;
        try {
            code = sender.send(vault.decrypt(next.sealed(), next.hash()), next.match(), next.deadline());
        } catch (Exception unavailable) {
            if (unavailable instanceof InterruptedException) Thread.currentThread().interrupt();
            return false;
        }
        db.update("UPDATE provider_selection_push SET outcome=? WHERE reservation_id=? AND device_id=?",
                code == 200 ? "accepted" : "rejected", next.reservation(), next.device());
        if (code == 410) {
            db.update("DELETE FROM provider_push_devices WHERE id=? AND registered_at=?",
                    next.device(), java.sql.Timestamp.from(next.registered()));
        }
        return true;
    }
}
