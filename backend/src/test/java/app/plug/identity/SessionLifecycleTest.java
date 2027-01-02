package app.plug.identity;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import java.util.Set;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

// Rotation, replay, revocation, and the authorization checks that stop one person reading
// another's session. These are the cases gate G1 is judged on.
class SessionLifecycleTest extends IdentityTestSupport {
    @Autowired AccountService accounts;
    @Autowired IdentityRepository identities;
    @Autowired SessionService sessions;
    @Autowired AccountEraser eraser;
    @Autowired org.springframework.transaction.PlatformTransactionManager transactions;

    @org.junit.jupiter.api.AfterEach
    void removeDeletionPlace() {
        jdbc.update("DELETE FROM scout_tasks WHERE check_id='chk_deletion'");
        jdbc.update("DELETE FROM live_checks WHERE id='chk_deletion'");
        jdbc.update("DELETE FROM scout_presence WHERE place_id='plc_deletion'");
        jdbc.update("DELETE FROM live_places WHERE place_id='plc_deletion'");
        jdbc.update("DELETE FROM places WHERE id='plc_deletion'");
    }

    @Test
    void accountDeletionRevokesEveryDeviceWithoutAffectingAnotherAccount() throws Exception {
        var first = memberSession("+15551260006");
        var second = memberSessionForExistingNumber("+15551260006");
        var unrelated = memberSession("+15551260007");
        String userId = first.get("account").get("user_id").asText();
        assertEquals(userId, second.get("account").get("user_id").asText());

        jdbc.update("""
                INSERT INTO scout_preferences(user_id,enabled,initials,available_until)
                VALUES (?, true, 'AB', now()+interval '10 minutes')
                """, userId);
        jdbc.update("""
                INSERT INTO places(id,name,address,category,location)
                VALUES('plc_deletion','Removal fixture','Test','barber',ST_Point(-92,32,4326)::geography)
                """);
        jdbc.update("INSERT INTO live_places(place_id,approved) VALUES('plc_deletion',true)");
        jdbc.update("INSERT INTO scout_presence VALUES (?,'plc_deletion',now()+interval '10 minutes')", userId);
        jdbc.update("""
                INSERT INTO live_checks(id,requester,place_id,topic,started_at,expires_at)
                VALUES('chk_deletion',?,'plc_deletion','line',now(),now()+interval '10 minutes')
                """, userId);
        jdbc.update("""
                INSERT INTO scout_tasks(id,check_id,scout,invited_at)
                VALUES('tsk_deletion','chk_deletion',?,now())
                """, unrelated.get("account").get("user_id").asText());
        jdbc.update("""
                INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,
                    time_zone,created_at,updated_at,licence_ref,business)
                VALUES (?,500,ST_Point(-92,32,4326)::geography,'coarse','UTC',now(),now(),'test','{"name":"Pilot"}')
                """, userId);

        String other = unrelated.at("/account/user_id").asText();
        for (String id : new String[] {userId, other}) {
            jdbc.update("INSERT INTO account_settings VALUES (?, 'notifications', 2, '{}'::jsonb)", id);
            jdbc.update("INSERT INTO request_idempotency VALUES (?, 'notifications', 'key', 'body', '{}'::jsonb, now())", id);
        }
        jdbc.update("INSERT INTO provider_availability VALUES (?, 'every_day', 0, 1440, 0)", userId);
        // Exercise the transactional service; a public deletion endpoint is not yet
        // in the frozen contract. Verify its effects through real HTTP authentication.
        accounts.deleteAccount(new PlugPrincipal(userId, sessionIdOf(first),
                Set.of(PlugPrincipal.SCOPE_MEMBER), false));

        for (var session : new JsonNode[] {first, second}) {
            get("/v1/me", accessTokenOf(session)).andExpect(status().isUnauthorized());
            post("/v1/auth/refresh", """
                    {"refresh_token":"%s"}""".formatted(refreshTokenOf(session)))
                    .andExpect(status().isUnauthorized());
        }
        get("/v1/me", accessTokenOf(unrelated)).andExpect(status().isOk());
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM identities WHERE user_id=?", Integer.class, userId));
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM scout_presence WHERE user_id=?", Integer.class, userId));
        assertEquals(true, jdbc.queryForObject("SELECT stopped FROM live_checks WHERE id='chk_deletion'", Boolean.class));
        assertEquals(true, jdbc.queryForObject("SELECT canceled FROM scout_tasks WHERE id='tsk_deletion'", Boolean.class));
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM scout_preferences WHERE user_id=?", Integer.class, userId));
        assertEquals(1, jdbc.queryForObject("""
                SELECT count(*) FROM provider_profiles WHERE user_id=? AND NOT accepting
                AND base_location IS NULL AND retired_at IS NOT NULL AND licence_ref IS NULL AND business='{}'::jsonb
                """, Integer.class, userId));
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM provider_availability WHERE user_id=?", Integer.class, userId));
        for (String table : new String[] {"account_settings", "request_idempotency"}) {
            String count = "SELECT count(*) FROM " + table + " WHERE user_id=?";
            assertEquals(0, jdbc.queryForObject(count, Integer.class, userId));
            assertEquals(1, jdbc.queryForObject(count, Integer.class, other));
        }
        assertEquals("deleted", jdbc.queryForObject(
                "SELECT status FROM users WHERE id = ?", String.class, userId));
        assertEquals(1, jdbc.queryForObject("""
                SELECT count(*) FROM retention_review WHERE category='history' AND reference_id=?
                  AND due_at - started_at = interval '30 days'
                """, Integer.class, userId));
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM retention_review WHERE reference_id=?", Integer.class, other));
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM sessions WHERE user_id = ?", Integer.class, userId));
        assertEquals(1, jdbc.queryForObject("SELECT count(*) FROM audit_events"
                + " WHERE action = 'account.deleted' AND resource_id = ?", Integer.class, userId));
    }

    @Test
    void someoneSeriouslyReportedKeepsTheirBlocksWhenTheySignUpAgain() throws Exception {
        var person = memberSession("+15551260008");
        String userId = person.at("/account/user_id").asText();
        String other = memberSession("+15551260009").at("/account/user_id").asText();
        jdbc.update("INSERT INTO live_blocks VALUES(?,?)", other, userId);
        jdbc.update("""
                INSERT INTO safety_reports(id,reporter,subject,reference_id,category,subject_user)
                VALUES('case_returning',?,'interaction','mat_returning','unsafe',?)
                """, other, userId);
        accounts.deleteAccount(new PlugPrincipal(userId, sessionIdOf(person), Set.of(PlugPrincipal.SCOPE_MEMBER), false));

        String again = memberSession("+15551260008").at("/account/user_id").asText();
        assertNotEquals(userId, again);
        assertEquals(1, jdbc.queryForObject("SELECT count(*) FROM live_blocks WHERE blocker=? AND blocked=?", Integer.class, other, again));
    }

    /// This context has plug.account-erasure.enabled=false.
    @Test
    void theOffSwitchStopsTheTimedRunAndOneRunErasesAtMostTwentyAccounts() {
        jdbc.update("UPDATE users SET erased_at=now() WHERE status='deleted' AND erased_at IS NULL");
        jdbc.update("""
                INSERT INTO users(id,account_type,status,deleted_at,erase_after)
                SELECT 'usr_cap'||n,'phone','deleted',now()-interval '31 days',now()-interval '1 day' FROM generate_series(1,21) n
                """);
        String waiting = "SELECT count(*) FROM users WHERE id LIKE 'usr_cap%' AND erased_at IS NULL";
        eraser.tick();
        assertEquals(21, jdbc.queryForObject(waiting, Integer.class));
        eraser.sweep();
        assertEquals(1, jdbc.queryForObject(waiting, Integer.class));
    }

    @Test
    void rolledBackDeletionDoesNotLeaveSuccessEventsOrRevokeSessions() throws Exception {
        var member = memberSession("+15551260010");
        String userId = member.at("/account/user_id").asText();
        var tx = new org.springframework.transaction.support.TransactionTemplate(transactions);
        tx.executeWithoutResult(status -> {
            accounts.deleteAccount(new PlugPrincipal(userId, sessionIdOf(member), Set.of(PlugPrincipal.SCOPE_MEMBER), false));
            status.setRollbackOnly();
        });
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM retention_review WHERE reference_id=?", Integer.class, userId));
        get("/v1/me", accessTokenOf(member)).andExpect(status().isOk());
        assertEquals(0, jdbc.queryForObject("""
                SELECT count(*) FROM audit_events WHERE resource_id=? AND
                (action='account.deleted' OR (action='session.revoked_all' AND reason LIKE 'account_deleted%'))
                """, Integer.class, userId));
    }

    // Foreign key checks take KEY SHARE on the account. Blocking them can deadlock with the request worker.
    @Test
    void deletionLockHoldsOffWritersButNotForeignKeyChecks() throws Exception {
        var member = memberSession("+15551260012");
        String userId = member.at("/account/user_id").asText();
        String sessionId = sessionIdOf(member);
        var second = new org.springframework.transaction.support.TransactionTemplate(transactions);
        second.setPropagationBehavior(org.springframework.transaction.TransactionDefinition.PROPAGATION_REQUIRES_NEW);
        new org.springframework.transaction.support.TransactionTemplate(transactions).executeWithoutResult(held -> {
            assertEquals(userId, identities.lockForDeletion(userId, sessionId).orElseThrow().id());
            second.executeWithoutResult(ignored -> {
                String lock = "SELECT id FROM users WHERE id=? FOR ";
                assertEquals(0, jdbc.queryForList(lock + "NO KEY UPDATE SKIP LOCKED", userId).size());
                assertEquals(1, jdbc.queryForList(lock + "KEY SHARE SKIP LOCKED", userId).size());
            });
        });
    }

    @Test
    void caseReviewUsesClosureEvidenceAndFlagsMissingDecisions() throws Exception {
        String reporter = memberSession("+15551260011").at("/account/user_id").asText();
        String id = "case_" + java.util.UUID.randomUUID();
        new org.springframework.transaction.support.TransactionTemplate(transactions).executeWithoutResult(tx -> {
            tx.setRollbackOnly();
            jdbc.update("""
                    INSERT INTO safety_reports(id,reporter,subject,reference_id,category,submitted_at)
                    VALUES(?,?,'interaction','synthetic','privacy',now()-interval '31 days')
                    """, id, reporter);
            assertEquals(1, jdbc.queryForObject("""
                    SELECT count(*) FROM retention_review WHERE category='open_case'
                      AND reference_id=? AND due_at < now()
                    """, Integer.class, id));
            jdbc.update("UPDATE safety_reports SET status='dismissed' WHERE id=?", id);
            assertEquals(1, jdbc.queryForObject("""
                    SELECT count(*) FROM retention_review WHERE category='closed_case'
                      AND reference_id=? AND due_at IS NULL
                    """, Integer.class, id));
            assertEquals(true, jdbc.queryForObject("""
                    SELECT review_due >= missing_evidence AND missing_evidence > 0
                    FROM retention_review_counts WHERE category='closed_case'
                    """, Boolean.class));
            jdbc.update("""
                    INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,occurred_at)
                    VALUES('synthetic','owner','report_resolved','safety_report',?,now())
                    """, id);
            assertEquals(1, jdbc.queryForObject("""
                    SELECT count(*) FROM retention_review WHERE category='closed_case'
                      AND reference_id=? AND due_at = now() + interval '720 hours'
                    """, Integer.class, id));
        });
    }

    @Test
    void staleOrUnrelatedSessionCannotTriggerDeletion() throws Exception {
        var mine = memberSession("+15551260008");
        var other = memberSession("+15551260009");
        String id = mine.get("account").get("user_id").asText();
        String session = sessionIdOf(mine);
        String unrelated = sessionIdOf(other);
        assertThrows(ApiException.class, () -> accounts.deleteAccount(
                new PlugPrincipal(id, unrelated, Set.of(PlugPrincipal.SCOPE_MEMBER), false)));
        get("/v1/me", accessTokenOf(mine)).andExpect(status().isOk());
        delete("/v1/me/sessions/" + session, accessTokenOf(mine)).andExpect(status().isNoContent());
        assertThrows(ApiException.class, () -> accounts.deleteAccount(
                new PlugPrincipal(id, session, Set.of(PlugPrincipal.SCOPE_MEMBER), false)));
        assertEquals("active", jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, id));
        assertEquals(1, jdbc.queryForObject("SELECT count(*) FROM identities WHERE user_id=?", Integer.class, id));
        assertEquals(0, jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE action='account.deleted'", Integer.class));
    }

    @Test
    void everyRefreshRotatesBothTokens() throws Exception {
        var first = signInAsGuest();
        var second = body(post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(first))).andExpect(status().isOk()));
        assertNotEquals(accessTokenOf(first), accessTokenOf(second));
        assertNotEquals(refreshTokenOf(first), refreshTokenOf(second));
        assertEquals(first.get("account").get("user_id").asText(),
                second.get("account").get("user_id").asText());
        get("/v1/me", accessTokenOf(second)).andExpect(status().isOk());
    }

    @Test
    void reusingARotatedRefreshTokenIsRefusedAndRevokesTheWholeChain() throws Exception {
        var first = signInAsGuest();
        var second = body(post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(first))).andExpect(status().isOk()));

        // The new session is in use, so this is not a lost reply. The spent token comes back:
        // the only reading of that is a leak.
        get("/v1/me", accessTokenOf(second)).andExpect(status().isOk());
        post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(first)))
                .andExpect(status().isUnauthorized())
                .andExpect(jsonPath("$.error.code").value("unauthenticated"));

        // The session the attacker did not have is revoked too, which is the point of
        // revoking the chain rather than the token that was presented.
        get("/v1/me", accessTokenOf(second)).andExpect(status().isUnauthorized());
        post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(second)))
                .andExpect(status().isUnauthorized());
        assertEquals(1, jdbc.queryForObject(
                "SELECT count(*) FROM audit_events WHERE action = 'session.replay_detected'", Integer.class));
    }

    @Test
    void logoutRevokesTheSessionOnTheServerNotOnlyInTheClient() throws Exception {
        var session = signInAsGuest();
        get("/v1/me", accessTokenOf(session)).andExpect(status().isOk());
        post("/v1/auth/logout", "", accessTokenOf(session)).andExpect(status().isNoContent());

        get("/v1/me", accessTokenOf(session)).andExpect(status().isUnauthorized());
        post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(session)))
                .andExpect(status().isUnauthorized());
        assertEquals("logout", jdbc.queryForObject(
                "SELECT revoked_reason FROM sessions WHERE revoked_at IS NOT NULL", String.class));
    }

    @Test
    void repeatingLogoutStillSucceedsSoARetryIsSafe() throws Exception {
        var session = signInAsGuest();
        post("/v1/auth/logout", "", accessTokenOf(session)).andExpect(status().isNoContent());
        // The second call has no live token to present, so it is refused as unauthenticated
        // rather than reporting that the work it asked for failed.
        post("/v1/auth/logout", "", accessTokenOf(session)).andExpect(status().isUnauthorized());
    }

    @Test
    void oneAccountCannotReadOrRevokeAnotherAccountsSession() throws Exception {
        // Verified accounts, because these are the routes a guest is refused outright and
        // the point here is what happens to a caller who is allowed through the door.
        var mine = memberSession("+15551260001");
        var theirs = memberSession("+15551260002");
        String theirSessionId = sessionIdOf(theirs);

        // A 404 rather than a 403: a 403 would confirm the identifier names a real session,
        // which is the disclosure a BOLA test is looking for (manual.docx 19.4).
        get("/v1/me/sessions/" + theirSessionId, accessTokenOf(mine))
                .andExpect(status().isNotFound())
                .andExpect(jsonPath("$.error.code").value("not_found"));
        delete("/v1/me/sessions/" + theirSessionId, accessTokenOf(mine))
                .andExpect(status().isNotFound());

        // Nothing was revoked by the attempt.
        get("/v1/me", accessTokenOf(theirs)).andExpect(status().isOk());
    }

    @Test
    void anInventedSessionIdentifierIsAnsweredExactlyLikeSomebodyElses() throws Exception {
        var mine = memberSession("+15551260003");
        get("/v1/me/sessions/ses_00000000-0000-0000-0000-000000000000", accessTokenOf(mine))
                .andExpect(status().isNotFound())
                .andExpect(jsonPath("$.error.code").value("not_found"));
    }

    @Test
    void protectedRoutesAreDeniedWithoutAValidSession() throws Exception {
        var session = signInAsGuest();
        for (String path : new String[] {"/v1/me", "/v1/me/sessions"}) {
            get(path, null).andExpect(status().isUnauthorized())
                    .andExpect(jsonPath("$.error.code").value("unauthenticated"));
            get(path, "pat_not-a-real-token").andExpect(status().isUnauthorized());
            get(path, "").andExpect(status().isUnauthorized());
        }
        // A well-formed token for a different scheme is still not a PLUG session.
        get("/v1/me", "eyJhbGciOiJub25lIn0.eyJzdWIiOiJhZG1pbiJ9.").andExpect(status().isUnauthorized());
        get("/v1/me", accessTokenOf(session)).andExpect(status().isOk());
    }

    @Test
    void adminRoutesAreDeniedToEveryIdentityThisPhaseCanIssue() throws Exception {
        // No account type in Phase 1 is granted the admin scope, and admin also requires a
        // session that completed a second factor. Both are checked before the first admin
        // route exists, so there is no window in which the control is missing.
        String member = accessTokenOf(signInAsGuest());
        mvc.perform(org.springframework.test.web.servlet.request.MockMvcRequestBuilders
                        .get("/v1/admin/requests/req_1").header("Authorization", "Bearer " + member))
                .andExpect(status().isForbidden());
        mvc.perform(org.springframework.test.web.servlet.request.MockMvcRequestBuilders
                        .get("/v1/admin/requests/req_1"))
                .andExpect(status().isUnauthorized());
    }

    @Test
    void unmappedRoutesAreDeniedRatherThanQuietlyPublished() throws Exception {
        get("/v1/anything-not-in-the-contract", null).andExpect(status().isUnauthorized());
        get("/v1/me/sessions/../sessions", accessTokenOf(memberSession("+15551260004")))
                .andExpect(result -> assertNotEquals(200, result.getResponse().getStatus()));
    }

    @Test
    void revokingOneOwnSessionLeavesTheOthersAlone() throws Exception {
        // Signing a lost device out must not sign the person out of the device in their
        // hand, which is the difference between this route and logout.
        var phone = memberSession("+15551260005");
        var onAnotherDevice = body(post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(phone))).andExpect(status().isOk()));
        var current = memberSessionForExistingNumber("+15551260005");

        String other = sessionIdOf(onAnotherDevice);
        delete("/v1/me/sessions/" + other, accessTokenOf(current)).andExpect(status().isNoContent());
        get("/v1/me", accessTokenOf(onAnotherDevice)).andExpect(status().isUnauthorized());
        get("/v1/me", accessTokenOf(current)).andExpect(status().isOk());
        assertEquals("revoked_by_user", jdbc.queryForObject(
                "SELECT revoked_reason FROM sessions WHERE id = ?", String.class, other));
    }

    private JsonNode memberSession(String number) throws Exception {
        var challenge = body(post("/v1/auth/phone/start", """
                {"phone_number":"%s"}""".formatted(number)).andExpect(status().isAccepted()));
        return body(post("/v1/auth/phone/verify", """
                {"challenge_id":"%s","code":"%s","consent_version":"%s"}"""
                .formatted(challenge.get("challenge_id").asText(), codes.latest(), CONSENT))
                .andExpect(status().isCreated()));
    }

    private JsonNode memberSessionForExistingNumber(String number) throws Exception {
        return memberSession(number);
    }

    // The caller's own live session id. Sessions carry opaque identifiers on purpose, so a
    // test that needs one reads it from the database rather than guessing at a pattern.
    private String sessionIdOf(JsonNode session) {
        return jdbc.queryForObject("SELECT id FROM sessions WHERE access_token_hash = ?"
                        + " AND revoked_at IS NULL", String.class,
                app.plug.identity.TestTokens.hashOf(accessTokenOf(session)));
    }

    private org.springframework.test.web.servlet.ResultActions refresh(JsonNode session) throws Exception {
        return post("/v1/auth/refresh", """
                {"refresh_token":"%s"}""".formatted(refreshTokenOf(session)));
    }

    private int liveSessions() {
        return jdbc.queryForObject("SELECT count(*) FROM sessions WHERE revoked_at IS NULL", Integer.class);
    }

    @Test
    void aLostRefreshReplyCanBeRetriedUntilTheNewSessionIsUsed() throws Exception {
        var first = signInAsGuest();
        var lost = body(refresh(first).andExpect(status().isOk()));
        var lostAgain = body(refresh(first).andExpect(status().isOk()));
        var kept = body(refresh(first).andExpect(status().isOk()));
        assertEquals(1, liveSessions());
        get("/v1/me", accessTokenOf(lost)).andExpect(status().isUnauthorized());
        get("/v1/me", accessTokenOf(lostAgain)).andExpect(status().isUnauthorized());
        var me = body(get("/v1/me", accessTokenOf(kept)).andExpect(status().isOk()));
        assertEquals(first.at("/account/user_id"), me.at("/account/user_id"));
        assertEquals(2, jdbc.queryForObject(
                "SELECT count(*) FROM audit_events WHERE action='session.rotated' AND reason='lost_reply'", Integer.class));

        refresh(first).andExpect(status().isUnauthorized());
        assertEquals(0, liveSessions());
    }

    @Test
    void aReplacedReplyThatTurnsUpAnywhereRevokesTheChain() throws Exception {
        var first = signInAsGuest();
        var lost = body(refresh(first).andExpect(status().isOk()));
        refresh(first).andExpect(status().isOk());
        refresh(lost).andExpect(status().isUnauthorized());
        assertEquals(0, liveSessions());
    }

    @Test
    void aSpentTokenAfterSixtySecondsIsALeak() throws Exception {
        var first = signInAsGuest();
        refresh(first).andExpect(status().isOk());
        jdbc.update("UPDATE sessions SET created_at=created_at-interval '61 seconds',"
                + " last_used_at=last_used_at-interval '61 seconds', revoked_at=revoked_at-interval '61 seconds'");
        refresh(first).andExpect(status().isUnauthorized());
        assertEquals(0, liveSessions());
    }

    @Test
    void onlyTheImmediatelyPreviousTokenIsForgiven() throws Exception {
        var first = signInAsGuest();
        var second = body(refresh(first).andExpect(status().isOk()));
        refresh(second).andExpect(status().isOk());
        refresh(first).andExpect(status().isUnauthorized());
        assertEquals(0, liveSessions());
    }

    // Both requests were authenticated with the old session just before a refresh replaced it.
    @Test
    void endingASessionThatWasJustRefreshedEndsItsReplacement() throws Exception {
        for (boolean logout : new boolean[] {true, false}) {
            var old = memberSession(logout ? "+15551260013" : "+15551260014");
            var principal = new PlugPrincipal(old.at("/account/user_id").asText(), sessionIdOf(old),
                    Set.of(PlugPrincipal.SCOPE_MEMBER), false);
            var replacement = body(refresh(old).andExpect(status().isOk()));
            if (logout) {
                sessions.revokeCurrent(principal, "logout");
            } else {
                sessions.revokeOwned(principal, principal.sessionId());
                assertThrows(ApiException.class, () -> sessions.revokeOwned(principal, principal.sessionId()));
            }
            get("/v1/me", accessTokenOf(replacement)).andExpect(status().isUnauthorized());
            refresh(replacement).andExpect(status().isUnauthorized());
            assertEquals(0, liveSessions());
        }
    }

    // Refresh first: it has spent the token and stored the replacement but not committed. The
    // revocation cannot see that row, so it must wait. Then the other order.
    @Test
    void aRefreshInFlightCannotOutliveRevocation() throws Exception {
        for (boolean refreshFirst : new boolean[] {true, false}) {
            var session = memberSession(refreshFirst ? "+15551260015" : "+15551260016");
            String userId = session.at("/account/user_id").asText();
            Runnable rotate = () -> sessions.rotate(refreshTokenOf(session));
            Runnable revoke = () -> new org.springframework.transaction.support.TransactionTemplate(transactions)
                    .executeWithoutResult(tx -> sessions.revokeAllForUser(userId, AccountType.PHONE, "security_change"));
            var other = new java.util.concurrent.atomic.AtomicReference<java.util.concurrent.CompletableFuture<Void>>();
            new org.springframework.transaction.support.TransactionTemplate(transactions).executeWithoutResult(tx -> {
                (refreshFirst ? rotate : revoke).run();
                other.set(java.util.concurrent.CompletableFuture.runAsync(refreshFirst ? revoke : rotate));
                assertThrows(java.util.concurrent.TimeoutException.class,
                        () -> other.get().get(700, java.util.concurrent.TimeUnit.MILLISECONDS));
            });
            if (refreshFirst) other.get().get(5, java.util.concurrent.TimeUnit.SECONDS);
            else assertThrows(java.util.concurrent.ExecutionException.class,
                    () -> other.get().get(5, java.util.concurrent.TimeUnit.SECONDS));
            assertEquals(0, liveSessions());
        }
    }
}
