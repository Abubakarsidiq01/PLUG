package app.plug.identity;

import app.plug.identity.IdentityRecords.UserRow;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// Ends an account, locks its history away from every route, and erases it 30 days later.
///
/// locked_history is named in this class only (AccountEraserBoundaryTest). A legal hold keeps a whole
/// account; a safety report keeps only the records it is about. Both are checked after the account and
/// its requests are locked, so neither can lose a race with the eraser. The eraser never waits for a
/// lock: a busy account is left for the next run.
public class AccountEraser {
    private static final Logger log = LoggerFactory.getLogger(AccountEraser.class);

    /// How long a deleted account's history stays locked before it is erased.
    static final Duration LOCK = Duration.ofDays(30);
    /// How long the sign-in hash of a suspended or upheld-report account is kept.
    static final int SIGN_IN_MONTHS = 12;
    /// Most accounts erased, and most guests retired, in one run: a mistake cannot empty the database.
    static final int PER_RUN = 20;

    private static final String SERIOUS = "s.subject_user=%s AND s.category IN ('unsafe','harassment','fraud') AND s.status IN (%s)";

    private static final String IDLE_GUEST = """
            u.account_type='guest' AND u.status='active'
            AND NOT EXISTS (SELECT 1 FROM sessions s WHERE s.user_id=u.id AND s.revoked_at IS NULL AND s.refresh_expires_at>now())
            AND NOT EXISTS (SELECT 1 FROM requests r WHERE r.user_id=u.id AND r.expires_at>now() AND r.status IN
                ('draft','submitted','routed','awaiting_responses','ranked','user_selected'))
            AND NOT EXISTS (SELECT 1 FROM requests r JOIN request_reservations v ON v.request_id=r.id AND v.status='confirmed'
                JOIN request_offers o ON o.id=v.offer_id WHERE r.user_id=u.id AND r.status='confirmed' AND o.available_at>now())
            """;

    /// Requests this person took part in. An unanswered invitation counts: its distance is erased too.
    private static final String RELATED = """
            SELECT id FROM requests WHERE user_id=:user
            UNION SELECT request_id FROM request_matches WHERE provider_id=:user
            UNION SELECT request_id FROM request_offers WHERE provider_id=:user
            UNION SELECT request_id FROM request_reservations WHERE provider_id=:user
            UNION SELECT request_id FROM neighbor_asks WHERE asker_id=:user OR helper_id=:user
            """;

    private static final String OWN = "(SELECT id FROM requests WHERE user_id=:user AND id=ANY(:open))";

    private static final String MINE_IN_THREAD =
            "(a.asker_id=:user AND m.sender_role='asker' OR a.helper_id=:user AND m.sender_role='helper')";

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;
    private final TransactionTemplate transaction;
    private final SessionService sessions;
    private final IdentityRepository identities;
    private final AuditLog audit;
    private final ObjectProvider<LiveWork> liveWork;
    private final boolean enabled;

    AccountEraser(JdbcTemplate jdbc, PlatformTransactionManager transactions, SessionService sessions,
            IdentityRepository identities, AuditLog audit, ObjectProvider<LiveWork> liveWork, boolean enabled) {
        this.jdbc = jdbc;
        this.named = new NamedParameterJdbcTemplate(jdbc);
        this.transaction = new TransactionTemplate(transactions);
        this.sessions = sessions;
        this.identities = identities;
        this.audit = audit;
        this.liveWork = liveWork;
        this.enabled = enabled;
    }

    /// Runs inside the caller's transaction, after the account row is locked.
    void close(UserRow user, String actorId, String actorRole, String reason) {
        close(user, actorId, actorRole, reason, null);
    }

    private void close(UserRow user, String actorId, String actorRole, String reason, Instant deletedAt) {
        // Every request is locked first, in one id-ordered statement: two people deleting at once cannot deadlock.
        named.queryForList("SELECT id FROM requests WHERE id IN (" + RELATED + ") ORDER BY id FOR UPDATE",
                new MapSqlParameterSource("user", user.id()), String.class);
        liveWork.ifAvailable(work -> work.end(user.id()));
        // Before the history is locked, because the 12 months of a kept sign-in count from this date.
        identities.markDeleted(user.id(), deletedAt, LOCK);
        lockHistory(user.id());
        sessions.revokeAllForUser(user.id(), user.type(), "account_deleted");
        identities.clearLiveAccountData(user.id());
        audit.recordChange(actorId, actorRole, "account.deleted", "user", user.id(), reason);
    }

    /// For ReappliedDeletions: the 30 days still count from the first deletion.
    /// False when the account is already closed or is not in this database.
    boolean closeAgain(String user, Instant deletedAt) {
        return Boolean.TRUE.equals(transaction.execute(ignored -> {
            if (jdbc.queryForList("SELECT id FROM users WHERE id=? AND status='active' AND account_type<>'staff' FOR NO KEY UPDATE",
                    user).isEmpty()) return false;
            close(identities.findUser(user).orElseThrow(), "system", "system", "restore_reapplied", deletedAt);
            return true;
        }));
    }

    private void lockHistory(String user) {
        var all = named.queryForList(RELATED, new MapSqlParameterSource("user", user), String.class);
        var params = params(user, all);
        keep(params, "identities", "NULL", "to_jsonb(t)", "identities t WHERE t.user_id=:user");
        keep(params, "provider_profiles", "NULL", "to_jsonb(t) - 'base_location' - 'location_precision'",
                "provider_profiles t WHERE t.user_id=:user");
        for (String table : List.of("provider_skills", "provider_custom_skills", "provider_availability"))
            keep(params, table, "NULL", "to_jsonb(t)", table + " t WHERE t.user_id=:user");
        keep(params, "requests", "t.id", "to_jsonb(t)", "requests t WHERE t.user_id=:user");
        keep(params, "request_constraints", "t.request_id", "to_jsonb(t)", "request_constraints t WHERE t.request_id IN " + OWN);
        keep(params, "asks", "t.request_id", "to_jsonb(t)", "asks t WHERE t.user_id=:user");
        keep(params, "place_questions", "NULL", "to_jsonb(t)", "place_questions t WHERE t.user_id=:user");
        keep(params, "booking_messages", "t.request_id", "to_jsonb(t)", "booking_messages t WHERE t.sender_id=:user");
        keep(params, "request_offers", "t.request_id", "to_jsonb(t)", "request_offers t WHERE t.provider_id=:user AND t.note IS NOT NULL");
        keep(params, "job_ratings", "t.request_id", "to_jsonb(t) - 'dispute_reason'",
                "job_ratings t WHERE t.request_id IN " + OWN + " AND t.review IS NOT NULL");
        keep(params, "rating_disputes", "t.request_id", "to_jsonb(t) - 'review'",
                "job_ratings t WHERE t.dispute_reason IS NOT NULL AND EXISTS (SELECT 1 FROM request_reservations v"
                + " WHERE v.request_id=t.request_id AND v.provider_id=:user AND v.status='confirmed')");
        keep(params, "sms_outbox", "t.request_id", "to_jsonb(t)", "sms_outbox t WHERE t.request_id IN " + OWN + " AND t.params<>'{}'");
        keep(params, "neighbor_replies", "t.request_id", "to_jsonb(t)",
                "neighbor_replies t JOIN neighbor_asks a ON a.id=t.ask_id WHERE a.helper_id=:user");
        keep(params, "neighbor_messages", "a.request_id", "to_jsonb(m)", "neighbor_messages m JOIN neighbor_replies n ON n.id=m.reply_id"
                + " JOIN neighbor_asks a ON a.id=n.ask_id WHERE " + MINE_IN_THREAD);
        keep(params, "scout_tasks", "NULL", "to_jsonb(t)", "scout_tasks t WHERE t.scout=:user");
        // Tokens are credentials, not evidence, so they are never copied.
        keep(params, "provider_location", "NULL", "jsonb_build_object('point',ST_AsText(t.base_location),'precision',t.location_precision)",
                "provider_profiles t WHERE t.user_id=:user");
        keep(params, "sessions", "NULL", "to_jsonb(t) - 'access_token_hash' - 'refresh_token_hash'", "sessions t WHERE t.user_id=:user");
        keep(params, "neighbor_preferences", "NULL", "to_jsonb(t) - 'area' || jsonb_build_object('area',ST_AsText(t.area))",
                "neighbor_preferences t WHERE t.user_id=:user");
        keep(params, "provider_push_devices", "NULL", "to_jsonb(t) - 'sealed_token' - 'token_hash'",
                "provider_push_devices t WHERE t.user_id=:user");
        for (String table : List.of("scout_preferences", "scout_presence", "account_settings"))
            keep(params, table, "NULL", "to_jsonb(t)", table + " t WHERE t.user_id=:user");
        hideWords(params);
        retainSignIns(user);
    }

    /// The arguments are constants from this class; the only value from outside is the :user parameter.
    private void keep(MapSqlParameterSource params, String source, String request, String payload, String from) {
        named.update("INSERT INTO locked_history(user_id,source,request_id,payload) SELECT :user,'" + source + "'," + request
                + "," + payload + " FROM " + from, params);
    }

    /// Removes this person's words from the tables the app reads, on the requests in :open.
    private void hideWords(MapSqlParameterSource params) {
        named.update("DELETE FROM booking_messages WHERE sender_id=:user AND request_id=ANY(:open)", params);
        named.update("UPDATE request_offers SET note=NULL WHERE provider_id=:user AND request_id=ANY(:open)", params);
        named.update("UPDATE job_ratings SET review=NULL WHERE request_id IN " + OWN, params);
        named.update("""
                UPDATE job_ratings t SET dispute_reason='Deleted' WHERE t.dispute_reason IS NOT NULL AND t.request_id=ANY(:open)
                AND EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=t.request_id AND v.provider_id=:user
                            AND v.status='confirmed')
                """, params);
        // A service named in the customer's own words becomes its category's listed name.
        named.update("""
                UPDATE request_constraints c SET service_name=(SELECT display FROM skill_vocabulary WHERE tag=c.category)
                WHERE c.request_id IN\s""" + OWN, params);
        named.update("""
                UPDATE request_offers o SET service_name=c.service_name FROM request_constraints c
                WHERE c.request_id=o.request_id AND c.service_name IS NOT NULL AND o.source<>'seed' AND o.request_id IN\s""" + OWN, params);
        named.update("UPDATE requests SET text='Deleted' WHERE id IN " + OWN, params);
        named.update("UPDATE asks SET text='Deleted' WHERE user_id=:user AND (request_id IS NULL OR request_id=ANY(:open))", params);
        named.update("UPDATE place_questions SET text='Deleted',place_name=NULL WHERE user_id=:user", params);
        // A queued cancellation text still needs its booking reference.
        named.update("UPDATE sms_outbox SET params='{}' WHERE status<>'queued' AND request_id IN " + OWN, params);
        named.update("DELETE FROM neighbor_messages m USING neighbor_replies n, neighbor_asks a WHERE n.id=m.reply_id"
                + " AND a.id=n.ask_id AND a.request_id=ANY(:open) AND " + MINE_IN_THREAD, params);
        named.update("""
                UPDATE neighbor_replies n SET closed_at=COALESCE(n.closed_at,now()),
                       note=CASE WHEN a.helper_id=:user THEN NULL ELSE n.note END
                FROM neighbor_asks a WHERE a.id=n.ask_id AND a.request_id=ANY(:open) AND (a.asker_id=:user OR a.helper_id=:user)
                """, params);
    }

    /// Keeps the sign-in hash of a suspended account, or one a serious report is about. Never refuses a sign-in.
    private void retainSignIns(String user) {
        named.update("""
                INSERT INTO retained_sign_ins(provider,subject_hash,user_id,expires_at)
                SELECT h.payload->>'provider', h.payload->>'subject_hash', h.user_id,
                       CASE WHEN k.suspended OR k.upheld THEN COALESCE(u.deleted_at,now()) + make_interval(months => :months) END
                FROM locked_history h JOIN users u ON u.id=h.user_id
                CROSS JOIN LATERAL (SELECT
                    EXISTS (SELECT 1 FROM provider_profiles p WHERE p.user_id=u.id AND p.standing='suspended') AS suspended,
                    EXISTS (SELECT 1 FROM safety_reports s WHERE\s""" + SERIOUS.formatted("u.id", "'substantiated'") + """
                    ) AS upheld,
                    EXISTS (SELECT 1 FROM safety_reports s WHERE\s""" + SERIOUS.formatted("u.id", "'received','reviewing'") + """
                    ) AS undecided) k
                WHERE h.source='identities' AND (CAST(:user AS text) IS NULL OR h.user_id=:user)
                  AND (k.suspended OR k.upheld OR k.undecided)
                  AND COALESCE(u.deleted_at,now()) > now() - make_interval(months => :months)
                ON CONFLICT DO NOTHING
                """, new MapSqlParameterSource("user", user).addValue("months", SIGN_IN_MONTHS));
    }

    private boolean held(String user) {
        return !jdbc.queryForList("SELECT 1 FROM held_accounts WHERE user_id=?", user).isEmpty();
    }

    private static MapSqlParameterSource params(String user, List<String> open) {
        return new MapSqlParameterSource("user", user).addValue("open", open.toArray(String[]::new));
    }

    @Scheduled(fixedDelay = 3_600_000, initialDelay = 60_000)
    void tick() {
        if (!enabled) return;
        try { sweep(); }
        catch (RuntimeException failure) {
            log.warn("account_erase_sweep_failed exception_type={}", failure.getClass().getSimpleName());
        }
    }

    /// One pass. Safe to run again at once, and on several servers together.
    public void sweep() {
        // Accounts deleted before V44, or by a server still running the old version.
        step("dates", () -> jdbc.update("UPDATE users SET erase_after=deleted_at + make_interval(secs => ?) WHERE status='deleted'"
                + " AND erase_after IS NULL AND account_type<>'staff'", LOCK.toSeconds()));
        step("guests", this::retireGuests);
        step("sign_ins", this::settleSignIns);
        // A decided report goes 30 days after its decision, once one of its two people has left and their 30 days are over,
        // unless the other has left too and is still locked.
        step("reports", () -> jdbc.update("""
                DELETE FROM safety_reports s WHERE NOT EXISTS (SELECT 1 FROM open_cases c WHERE c.id=s.id)
                AND EXISTS (SELECT 1 FROM users u WHERE u.id IN (s.reporter,s.subject_user) AND u.status='deleted'
                            AND u.erase_after<=now())
                AND NOT EXISTS (SELECT 1 FROM users u WHERE u.id IN (s.reporter,s.subject_user) AND u.status='deleted'
                                AND u.erase_after>now())
                AND NOT EXISTS (SELECT 1 FROM held_accounts h WHERE h.user_id IN (s.reporter,s.subject_user))
                """));
        step("accounts", this::eraseDue);
        step("blocks", this::dropBlocks);
        step("warnings", this::warnIfOverdue);
    }

    /// One failing step must not stop the others.
    private void step(String name, Runnable work) {
        try { work.run(); }
        catch (RuntimeException failure) {
            log.warn("account_erase_step_failed step={} exception_type={}", name, failure.getClass().getSimpleName());
        }
    }

    private void eraseDue() {
        // shortcut: 200 candidates a run, raise it if more than 200 accounts are ever frozen at once.
        int erased = 0;
        for (String user : jdbc.queryForList("SELECT id FROM users WHERE status='deleted' AND erased_at IS NULL AND erase_after<=now()"
                + " ORDER BY erase_checked_at NULLS FIRST, erase_after, id LIMIT 200", String.class)) {
            if (erased == PER_RUN) break;
            if (attempt(() -> erase(user))) erased++;
        }
    }

    private void dropBlocks() {
        for (String table : List.of("live_blocks b", "block_revisions b")) {
            String[] sides = table.startsWith("live") ? new String[] {"blocker", "blocked"} : new String[] {"actor", "counterpart"};
            jdbc.update("DELETE FROM " + table + " USING users u WHERE u.id IN (b." + sides[0] + ",b." + sides[1] + ")"
                    + " AND u.erased_at IS NOT NULL AND NOT EXISTS (SELECT 1 FROM retained_sign_ins k WHERE k.user_id=u.id)");
        }
    }

    private boolean attempt(java.util.function.BooleanSupplier work) {
        try { return Boolean.TRUE.equals(transaction.execute(ignored -> work.getAsBoolean())); }
        catch (RuntimeException failure) {
            log.warn("account_erase_failed exception_type={}", failure.getClass().getSimpleName());
            return false;
        }
    }

    /// A guest who can no longer sign back in is treated as deleted from that moment.
    private void retireGuests() {
        for (String guest : jdbc.queryForList("SELECT u.id FROM users u WHERE " + IDLE_GUEST + " ORDER BY u.erase_checked_at NULLS FIRST,u.created_at,u.id LIMIT ?",
                String.class, PER_RUN)) {
            boolean retired = attempt(() -> {
                if (jdbc.queryForList("SELECT u.id FROM users u WHERE u.id=? AND " + IDLE_GUEST
                        + " FOR NO KEY UPDATE OF u SKIP LOCKED", guest).isEmpty()) return false;
                close(identities.findUser(guest).orElseThrow(), "system", "system", "guest_inactive");
                return true;
            });
            // A guest that fails goes to the back, so it cannot block the queue.
            if (!retired) jdbc.update("UPDATE users SET erase_checked_at=now() WHERE id=(SELECT id FROM users WHERE id=?"
                    + " AND status='active' FOR NO KEY UPDATE SKIP LOCKED)", guest);
        }
    }

    private void settleSignIns() {
        retainSignIns(null);
        jdbc.update("UPDATE retained_sign_ins k SET expires_at=now() + make_interval(months => ?) WHERE k.expires_at IS NULL"
                + " AND EXISTS (SELECT 1 FROM safety_reports s WHERE " + SERIOUS.formatted("k.user_id", "'substantiated'") + ")", SIGN_IN_MONTHS);
        jdbc.update("DELETE FROM retained_sign_ins k WHERE k.expires_at<=now() OR (k.expires_at IS NULL AND NOT EXISTS"
                + " (SELECT 1 FROM safety_reports s WHERE " + SERIOUS.formatted("k.user_id", "'received','reviewing'") + "))");
    }

    /// True when the account is fully erased. False when it is held, partly kept, or busy.
    private boolean erase(String user) {
        // FOR UPDATE also stops a new hold or report about this account until the erase is decided.
        if (jdbc.queryForList("SELECT id FROM users WHERE id=? AND status='deleted' AND erased_at IS NULL AND erase_after<=now()"
                + " FOR UPDATE SKIP LOCKED", user).isEmpty()) return false;
        if (held(user)) return checked(user);
        var self = new MapSqlParameterSource("user", user);
        var related = named.queryForList(RELATED, self, String.class);
        // The runbook locks an account before it places a hold, so a hold being placed on anyone these records are shared with wins.
        String others = """
                SELECT id FROM users WHERE id<>:user AND id IN (SELECT user_id FROM requests WHERE id=ANY(:open)
                    UNION SELECT provider_id FROM request_matches WHERE request_id=ANY(:open)
                    UNION SELECT helper_id FROM neighbor_asks WHERE request_id=ANY(:open)
                    UNION SELECT c.requester FROM live_checks c JOIN scout_tasks t ON t.check_id=c.id WHERE t.scout=:user
                    UNION SELECT t.scout FROM scout_tasks t JOIN live_checks c ON c.id=t.check_id WHERE c.requester=:user)
                """;
        int shared = named.queryForList(others, params(user, related), String.class).size();
        if (named.queryForList(others + " ORDER BY id FOR UPDATE SKIP LOCKED", params(user, related), String.class).size() < shared) return false;
        var locked = named.queryForList("SELECT id FROM requests WHERE id=ANY(:open) ORDER BY id FOR UPDATE SKIP LOCKED",
                params(user, related), String.class);
        if (locked.size() < related.size()) return false;
        // A report locks the check row it is about before it is filed, so lock those before reading what is kept.
        String checks = "SELECT id FROM live_checks WHERE requester=:user OR id IN (SELECT check_id FROM scout_tasks WHERE scout=:user)";
        int found = named.queryForList(checks, self, String.class).size();
        if (named.queryForList(checks + " ORDER BY id FOR UPDATE SKIP LOCKED", self, String.class).size() < found) return false;

        var kept = named.queryForList("SELECT request_id FROM kept_requests WHERE request_id=ANY(:open)", params(user, related), String.class);
        var open = new ArrayList<>(related);
        open.removeAll(kept);
        boolean checksKept = !named.queryForList("SELECT 1 FROM kept_checks WHERE check_id IN (" + checks + ") LIMIT 1", self).isEmpty();
        eraseShared(params(user, open));
        // What proves who a kept record belongs to stays with it.
        if (!kept.isEmpty() || checksKept) return checked(user);
        jdbc.update("DELETE FROM locked_history WHERE user_id=?", user);
        jdbc.update("UPDATE users SET erased_at=now(),updated_at=now() WHERE id=?", user);
        audit.recordChange("system", "system", "account.erased", "user", user, null);
        return true;
    }

    private boolean checked(String user) {
        jdbc.update("UPDATE users SET erase_checked_at=now() WHERE id=?", user);
        return false;
    }

    private void eraseShared(MapSqlParameterSource params) {
        hideWords(params);
        // The other person's side of the chat goes too, but never a chat with a later provider.
        named.update("DELETE FROM booking_messages m WHERE m.request_id IN " + OWN, params);
        named.update("""
                DELETE FROM booking_messages m WHERE m.request_id=ANY(:open) AND EXISTS (SELECT 1 FROM request_reservations v
                    WHERE v.request_id=m.request_id AND v.provider_id=:user AND v.status IN ('confirmed','canceled'))
                AND NOT EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=m.request_id
                    AND v.provider_id<>:user AND v.status='confirmed')
                """, params);
        named.update("""
                UPDATE job_ratings t SET review=NULL,dispute_reason=CASE WHEN dispute_reason IS NOT NULL THEN 'Deleted' END
                WHERE t.request_id=ANY(:open) AND (t.request_id IN\s""" + OWN + """
                 OR EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=t.request_id AND v.provider_id=:user
                            AND v.status='confirmed'))
                """, params);
        named.update("DELETE FROM neighbor_asks WHERE request_id=ANY(:open) AND (asker_id=:user OR helper_id=:user)", params);
        named.update("DELETE FROM asks WHERE user_id=:user AND (request_id IS NULL OR request_id=ANY(:open))", params);
        named.update("DELETE FROM place_questions q WHERE q.user_id=:user"
                + " AND NOT EXISTS (SELECT 1 FROM asks a WHERE a.place_question_id=q.id)", params);
        named.update("DELETE FROM customer_cancellations WHERE user_id=:user AND request_id=ANY(:open)", params);
        named.update("DELETE FROM request_seed_work WHERE request_id IN " + OWN, params);
        named.update("DELETE FROM request_match_skips WHERE recipient_id=:user OR request_id IN " + OWN, params);
        // Several exact distances can place a person. Five kilometres cannot.
        for (String table : List.of("request_matches", "request_offers"))
            named.update("UPDATE " + table + " SET distance_m=round(distance_m/5000.0)*5000 WHERE request_id=ANY(:open)"
                    + " AND (provider_id=:user OR request_id IN " + OWN + ")", params);
        // The other person keeps a booking row; a request nobody else is part of goes entirely.
        named.update("DELETE FROM requests r WHERE r.id IN " + OWN + """
                 AND NOT EXISTS (SELECT 1 FROM request_matches m WHERE m.request_id=r.id)
                 AND NOT EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=r.id AND v.provider_id IS NOT NULL)
                """, params);
        named.update("UPDATE requests SET clarification_id=NULL,clarification_options=NULL WHERE id IN " + OWN, params);
        named.update("UPDATE request_constraints SET latitude=NULL,longitude=NULL,budget_cents=NULL,needed_by=NULL,search_terms='{}'"
                + " WHERE request_id IN " + OWN, params);
        named.update("UPDATE live_checks SET requester=NULL WHERE requester=:user AND id NOT IN (SELECT check_id FROM kept_checks)", params);
        named.update("UPDATE scout_tasks SET scout=NULL,initials=NULL WHERE scout=:user"
                + " AND check_id NOT IN (SELECT check_id FROM kept_checks)", params);
        for (String table : List.of("consents WHERE user_id", "sessions WHERE user_id", "provider_scores WHERE user_id",
                "score_history WHERE provider_id", "reputation_evidence WHERE provider_id", "reputation_history WHERE provider_id",
                "rating_challenges WHERE actor_id"))
            named.update("DELETE FROM " + table + "=:user", params);
        named.update("DELETE FROM locked_history WHERE user_id=:user AND (request_id=ANY(:open)"
                + " OR request_id IS NULL AND source IN ('asks','place_questions','provider_location','sessions','neighbor_preferences',"
                + "'provider_push_devices','scout_preferences','scout_presence','account_settings')"
                + " OR source='scout_tasks' AND payload->>'check_id' NOT IN (SELECT check_id FROM kept_checks))", params);
    }

    private void warnIfOverdue() {
        int late = jdbc.queryForObject("SELECT count(*) FROM users WHERE status='deleted' AND erased_at IS NULL"
                + " AND erase_after<now() - interval '2 days'"
                + " AND (erase_checked_at IS NULL OR erase_checked_at<now() - interval '2 days')", Integer.class);
        if (late > 0) log.warn("account_erase_overdue count={}", late);
        // Held, kept by a report nobody decided, or failing: the owner should look at all three.
        int kept = jdbc.queryForObject("SELECT count(*) FROM users WHERE status='deleted' AND erased_at IS NULL"
                + " AND erase_after<now() - interval '30 days'", Integer.class);
        if (kept > 0) log.warn("account_kept_past_30_days count={}", kept);
        int review = jdbc.queryForObject("SELECT count(*) FROM account_holds WHERE released_at IS NULL AND review_at<now()", Integer.class);
        if (review > 0) log.warn("account_hold_review_due count={}", review);
    }
}
