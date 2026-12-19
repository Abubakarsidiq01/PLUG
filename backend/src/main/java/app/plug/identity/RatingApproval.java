package app.plug.identity;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import java.sql.Timestamp;
import java.time.Instant;
import org.springframework.jdbc.core.JdbcTemplate;

/// One short-lived approval per owner. The opaque proof is only sent through staff mail.
public final class RatingApproval {
    private final JdbcTemplate jdbc;
    private final StaffMailer mail;

    RatingApproval(JdbcTemplate jdbc, StaffMailer mail) {
        this.jdbc = jdbc;
        this.mail = mail;
    }

    public String owner(PlugPrincipal caller) {
        if (!caller.hasScope(PlugPrincipal.SCOPE_ADMIN) || !caller.multiFactorVerified())
            throw ApiException.forbidden("Owner verification required.");
        return jdbc.queryForList("SELECT email FROM staff_accounts WHERE user_id=? AND status='active'"
                + " AND role='owner' FOR UPDATE", String.class, caller.userId()).stream().findFirst()
                .orElseThrow(() -> ApiException.forbidden("Owner verification required."));
    }

    public void issue(PlugPrincipal caller, String binding, String action, Instant now) {
        issue(caller, binding, action, now, "approval_", "Confirm rating decision");
    }

    public void issueRecovery(PlugPrincipal caller, String binding, String id, Instant now) {
        issue(caller, binding, "Retry routing for " + id, now, "recovery_", "Confirm routing retry");
    }

    public void issueReport(PlugPrincipal caller, String binding, String action, Instant now) {
        issue(caller, binding, action, now, "report_", "Confirm safety report decision");
    }

    private void issue(PlugPrincipal caller, String binding, String action, Instant now, String prefix, String subject) {
        String email = owner(caller);
        if (!mail.isAvailable()) throw ApiException.dependencyUnavailable("Staff mail is unavailable.", 60);
        String proof = Secrets.token(prefix);
        int affected = jdbc.update("""
                INSERT INTO rating_challenges VALUES (?,?,?,?)
                ON CONFLICT (actor_id) DO UPDATE SET binding=excluded.binding,
                  token_hash=excluded.token_hash,issued_at=excluded.issued_at
                WHERE rating_challenges.issued_at <= excluded.issued_at - interval '60 seconds'
                """, caller.userId(), Secrets.hashToken(caller.sessionId() + ":" + binding),
                Secrets.hashToken(proof), Timestamp.from(now));
        if (affected == 0) throw ApiException.rateLimited(60);
        mail.send(email, subject, action + "\nValid for five minutes. Approval token: " + proof);
    }

    public void consume(PlugPrincipal caller, String binding, String proof, Instant now) {
        if (proof == null || proof.length() > 128 || jdbc.update("""
                DELETE FROM rating_challenges WHERE actor_id=? AND binding=? AND token_hash=?
                  AND issued_at<=? AND issued_at>?
                """, caller.userId(), Secrets.hashToken(caller.sessionId() + ":" + binding),
                Secrets.hashToken(proof), Timestamp.from(now), Timestamp.from(now.minusSeconds(300))) != 1)
            throw ApiException.forbidden("A fresh approval for this decision is required.");
    }
}
