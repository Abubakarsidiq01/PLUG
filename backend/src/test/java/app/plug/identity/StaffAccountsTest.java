package app.plug.identity;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ApiException;
import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.test.web.servlet.ResultActions;

/// Staff accounts (ADR-013): invited, never added in code; email, password and an emailed
/// code; only a session that finished both steps reaches /v1/admin; owners invite and
/// disable; nothing tells an outsider who is staff.
@ExtendWith(OutputCaptureExtension.class)
class StaffAccountsTest extends IdentityTestSupport {
    static final String PASSWORD = "correct horse battery staple";
    static final Pattern TOKEN = Pattern.compile("(sti_[A-Za-z0-9_-]+)");
    static final Pattern CODE = Pattern.compile("code is ([0-9]{6})");

    // Sign-in limits are counted per email in memory and outlive a test, as in production,
    // so each test's owner has an address of its own.
    private static final java.util.concurrent.atomic.AtomicInteger OWNERS = new java.util.concurrent.atomic.AtomicInteger();

    @Autowired StaffAccounts staff;
    @Autowired org.springframework.transaction.PlatformTransactionManager transactions;
    String ownerEmail;

    String inviteToken() {
        Matcher match = TOKEN.matcher(mail.latest().text());
        assertThat(match.find()).isTrue();
        return match.group(1);
    }

    void accept(String token, String password, int expected) throws Exception {
        post("/v1/staff/invites/accept", "{\"invite_token\":\"" + token + "\",\"password\":\"" + password + "\"}")
                .andExpect(status().is(expected));
    }

    ResultActions verify(JsonNode challenge, String code) throws Exception {
        return post("/v1/staff/login/verify", "{\"challenge_id\":\"" + challenge.get("challenge_id").asText()
                + "\",\"code\":\"" + code + "\"}");
    }

    String withoutRequestId(ResultActions answer) throws Exception {
        JsonNode body = body(answer);
        ((com.fasterxml.jackson.databind.node.ObjectNode) body.get("error")).remove("request_id");
        return body.toString();
    }

    String refusedCode(JsonNode challenge, String code) throws Exception {
        var answer = verify(challenge, code).andExpect(status().isBadRequest());
        FixtureBehaviourTest.assertSameError("staff.verify/invalid-code.json", body(answer));
        return withoutRequestId(answer);
    }

    int outcomes() {
        return jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE action IN ('staff.code_sent','staff.code_unsent','staff.login_failed')",
                Integer.class);
    }

    // The answer comes before the mail, so wait until the attempt has been recorded.
    JsonNode challenge(String email, String password) throws Exception {
        int before = outcomes();
        JsonNode body = body(post("/v1/staff/login", "{\"email\":\"" + email + "\",\"password\":\"" + password + "\"}")
                .andExpect(status().isAccepted()));
        ContractSchemas.validate("StaffLoginChallenge", body);
        org.assertj.core.api.Assertions.assertThatCode(() -> {
            for (int wait = 0; outcomes() == before; wait++) {
                if (wait == 200) throw new IllegalStateException("The sign-in attempt was never recorded.");
                Thread.sleep(25);
            }
        }).doesNotThrowAnyException();
        return body;
    }

    JsonNode signIn(String email, String password) throws Exception {
        JsonNode started = challenge(email, password);
        Matcher code = CODE.matcher(mail.latest().text());
        assertThat(code.find()).isTrue();
        JsonNode session = body(post("/v1/staff/login/verify", "{\"challenge_id\":\"" + started.get("challenge_id").asText()
                + "\",\"code\":\"" + code.group(1) + "\"}").andExpect(status().isCreated()));
        ContractSchemas.validate("Session", session);
        return session;
    }

    String owner() throws Exception {
        ownerEmail = "owner" + OWNERS.incrementAndGet() + "@example.com";
        assertThat(staff.bootstrap(ownerEmail.toUpperCase(java.util.Locale.ROOT))).isPresent();
        accept(inviteToken(), PASSWORD, 204);
        return accessTokenOf(signIn(ownerEmail, PASSWORD));
    }

    @Test
    void theFirstOwnerIsInvitedOnceFromConfigurationAndChoosesAPassword() throws Exception {
        assertThat(staff.bootstrap("owner@example.com")).isPresent();
        assertThat(mail.latest().to()).isEqualTo("owner@example.com");
        String token = inviteToken();
        assertThat(staff.bootstrap("owner@example.com")).as("an open invitation is not resent").isEmpty();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM staff_invites WHERE token_hash LIKE 'sti_%'", Integer.class))
                .as("only the hash is stored").isZero();

        for (String weak : new String[] {"short", "aaaaaaaaaaaaaaaa", "password12345", "owner-is-my-name"}) {
            accept(token, weak, 400);
        }
        accept(token, PASSWORD, 204);
        accept(token, PASSWORD, 400);
        assertThat(staff.bootstrap("someone.else@example.com")).as("never once staff exists").isEmpty();
    }

    @Test
    void signInNeedsThePasswordAndTheEmailedCodeAndRevealsNothing() throws Exception {
        String ownerToken = owner();
        var account = body(get("/v1/me", ownerToken).andExpect(status().isOk()));
        assertThat(account.at("/account/type").asText()).isEqualTo("staff");
        assertThat(account.at("/account/scopes").toString()).isEqualTo("[\"admin\"]");
        get("/v1/admin/staff", ownerToken).andExpect(status().isOk()).andExpect(header().string("Cache-Control", "no-store"));
        // A staff session is not a customer session.
        post("/v1/me/consent", "{\"version\":\"" + CONSENT + "\"}", null).andExpect(status().isUnauthorized());
        get("/v1/me/sessions", ownerToken).andExpect(status().isForbidden());

        // Wrong password, unknown email and the right pair all answer 202 with the same shape.
        int sent = mail.count();
        JsonNode wrong = challenge(ownerEmail, "not the right password");
        JsonNode unknown = challenge("nobody@example.com", PASSWORD);
        assertThat(mail.count()).as("no code without the right password").isEqualTo(sent);

        JsonNode real = challenge(ownerEmail, PASSWORD);
        Matcher code = CODE.matcher(mail.latest().text());
        assertThat(code.find()).isTrue();
        // Step two must not say it either: a wrong code gets one answer whichever password was typed.
        String wrongCode = code.group(1).equals("000000") ? "111111" : "000000";
        String refusal = refusedCode(real, wrongCode);
        assertThat(refusedCode(wrong, wrongCode)).isEqualTo(refusal);
        assertThat(refusedCode(unknown, wrongCode)).isEqualTo(refusal);
        verify(real, code.group(1)).andExpect(status().isCreated());
        assertThat(refusedCode(real, code.group(1))).as("a used code").isEqualTo(refusal);

        // A logout ends the staff session at once.
        post("/v1/auth/logout", "", ownerToken).andExpect(status().isNoContent());
        get("/v1/admin/staff", ownerToken).andExpect(status().isUnauthorized());
    }

    @Test
    void wrongCodesRunOutAndRepeatedPasswordsAreLimited() throws Exception {
        owner();
        JsonNode started = challenge(ownerEmail, PASSWORD);
        Matcher code = CODE.matcher(mail.latest().text());
        assertThat(code.find()).isTrue();
        String wrongCode = code.group(1).equals("000000") ? "111111" : "000000";
        // The sixth try is refused the same way for a real sign-in and for a wrong password.
        JsonNode invented = challenge(ownerEmail, "not the right password");
        List<String> answers = new ArrayList<>();
        for (JsonNode attempted : new JsonNode[] {started, invented}) {
            var seen = new StringBuilder();
            for (int attempt = 1; attempt <= StaffAccounts.CODE_ATTEMPTS; attempt++) seen.append(refusedCode(attempted, wrongCode));
            var last = verify(attempted, code.group(1)).andExpect(status().isTooManyRequests());
            answers.add(seen + withoutRequestId(last) + last.andReturn().getResponse().getHeader("Retry-After"));
        }
        assertThat(answers.get(1)).isEqualTo(answers.get(0));
        // The row keeps its own count for the day the limiter's counters are lost.
        jdbc.update("DELETE FROM rate_windows");
        refusedCode(started, code.group(1));

        for (int attempt = 0; attempt < 5; attempt++) challenge("limited@example.com", "guess number " + attempt);
        post("/v1/staff/login", "{\"email\":\"limited@example.com\",\"password\":\"x\"}").andExpect(status().isTooManyRequests());
    }

    @Test
    void ownersInviteAndDisableStaffAndStaffCannotManageStaff() throws Exception {
        String ownerToken = owner();
        String admin = "/v1/admin/staff/invites";
        JsonNode invite = body(post(admin, "{\"email\":\"Partner@Example.com\",\"role\":\"staff\"}", ownerToken)
                .andExpect(status().isCreated()));
        ContractSchemas.validate("StaffInvite", invite);
        assertThat(invite.toString()).doesNotContain("sti_");
        String first = inviteToken();
        post(admin, "{\"email\":\"partner@example.com\",\"role\":\"staff\"}", ownerToken).andExpect(status().isCreated());
        accept(first, PASSWORD, 400);
        accept(inviteToken(), "a different good passphrase", 204);
        post(admin, "{\"email\":\"partner@example.com\",\"role\":\"staff\"}", ownerToken).andExpect(status().isConflict());
        post(admin, "{\"email\":\"not-an-email\",\"role\":\"staff\"}", ownerToken).andExpect(status().isBadRequest());
        post(admin, "{\"email\":\"x@example.com\",\"role\":\"emperor\"}", ownerToken).andExpect(status().isBadRequest());

        String partnerToken = accessTokenOf(signIn("partner@example.com", "a different good passphrase"));
        JsonNode list = body(get("/v1/admin/staff", partnerToken).andExpect(status().isOk()));
        ContractSchemas.validate("StaffList", list);
        assertThat(list.get("staff").findValuesAsText("role")).containsExactly("owner", "staff");
        post(admin, "{\"email\":\"third@example.com\",\"role\":\"staff\"}", partnerToken).andExpect(status().isForbidden());
        String partnerId = list.get("staff").get(1).get("user_id").asText();
        String ownerId = list.get("staff").get(0).get("user_id").asText();
        post("/v1/admin/staff/" + ownerId + "/disable", "", partnerToken).andExpect(status().isForbidden());
        post("/v1/admin/staff/" + ownerId + "/disable", "", ownerToken).andExpect(status().isConflict());
        post("/v1/admin/staff/usr_00000000-0000-0000-0000-000000000000/disable", "", ownerToken).andExpect(status().isNotFound());

        post("/v1/admin/staff/" + partnerId + "/disable", "", ownerToken).andExpect(status().isNoContent());
        get("/v1/admin/staff", partnerToken).andExpect(status().isUnauthorized());
        int sent = mail.count();
        challenge("partner@example.com", "a different good passphrase");
        assertThat(mail.count()).as("a disabled account gets no code").isEqualTo(sent);
        assertThat(jdbc.queryForList("SELECT action FROM audit_events WHERE actor_id = ?", String.class, ownerId))
                .contains("staff.invited", "staff.disabled", "staff.signed_in");
    }

    @Test
    void customerSessionsAndUnverifiedCallersNeverReachStaffManagement() throws Exception {
        owner();
        String guest = accessTokenOf(signInAsGuest());
        get("/v1/admin/staff", guest).andExpect(status().isForbidden());
        get("/v1/admin/staff", null).andExpect(status().isUnauthorized());
        post("/v1/admin/staff/invites", "{\"email\":\"x@example.com\",\"role\":\"owner\"}", guest).andExpect(status().isForbidden());
    }

    @Test
    void passwordsAndEmailsAreCheckedBeforeAnythingIsStored() {
        assertThatThrownBy(() -> StaffAccounts.email("no-at-sign")).isInstanceOf(ApiException.class);
        assertThat(StaffAccounts.email("  Person@Example.COM ")).isEqualTo("person@example.com");
        assertThatThrownBy(() -> StaffAccounts.checkPassword("é".repeat(40), "a@example.com")).isInstanceOf(ApiException.class);
        StaffAccounts.checkPassword("a long and unusual phrase", "person@example.com");
    }

    @Test
    void aRightPasswordIsNotRevealedByMailThatIsSlowOrFails() throws Exception {
        owner();
        var release = new java.util.concurrent.CountDownLatch(1);
        var reached = new java.util.concurrent.CountDownLatch(1);
        mail.onSend = () -> {
            reached.countDown();
            try {
                release.await(10, java.util.concurrent.TimeUnit.SECONDS);
            } catch (InterruptedException stopped) {
                Thread.currentThread().interrupt();
            }
            throw new IllegalStateException("mail refused");
        };
        String right = "{\"email\":\"" + ownerEmail + "\",\"password\":\"" + PASSWORD + "\"}";
        long started = System.nanoTime();
        post("/v1/staff/login", right).andExpect(status().isAccepted());
        assertThat(java.time.Duration.ofNanos(System.nanoTime() - started)).isLessThan(java.time.Duration.ofSeconds(5));
        assertThat(reached.await(5, java.util.concurrent.TimeUnit.SECONDS)).isTrue();
        release.countDown();
    }

    @Test
    void refreshingAStaffSessionNeverMovesItsEnd() throws Exception {
        owner();
        JsonNode session = signIn(ownerEmail, PASSWORD);
        String end = "SELECT refresh_expires_at FROM sessions WHERE access_token_hash=?";
        jdbc.update("UPDATE sessions SET refresh_expires_at=now()+interval '5 minutes', access_expires_at=now()"
                + " WHERE access_token_hash=?", TestTokens.hashOf(accessTokenOf(session)));
        var original = jdbc.queryForObject(end, java.sql.Timestamp.class, TestTokens.hashOf(accessTokenOf(session)));
        String spent = "{\"refresh_token\":\"" + refreshTokenOf(session) + "\"}";
        JsonNode rotated = body(post("/v1/auth/refresh", spent).andExpect(status().isOk()));
        String hash = TestTokens.hashOf(accessTokenOf(rotated));
        assertThat(jdbc.queryForObject(end, java.sql.Timestamp.class, hash)).isEqualTo(original);
        assertThat(jdbc.queryForObject("SELECT access_expires_at FROM sessions WHERE access_token_hash=?",
                java.sql.Timestamp.class, hash)).isEqualTo(original);
        // Staff can sign in again, so a spent staff token is never forgiven as a lost reply.
        post("/v1/auth/refresh", spent).andExpect(status().isUnauthorized());
        get("/v1/admin/staff", accessTokenOf(rotated)).andExpect(status().isUnauthorized());
    }

    @Test
    void aCodeEnteredWhileTheAccountIsBeingDisabledOpensNothing() throws Exception {
        String ownerToken = owner();
        String admin = "/v1/admin/staff/invites";
        post(admin, "{\"email\":\"racer@example.com\",\"role\":\"staff\"}", ownerToken).andExpect(status().isCreated());
        accept(inviteToken(), PASSWORD, 204);
        JsonNode started = challenge("racer@example.com", PASSWORD);
        Matcher code = CODE.matcher(mail.latest().text());
        assertThat(code.find()).isTrue();
        String racer = jdbc.queryForObject("SELECT user_id FROM staff_accounts WHERE email='racer@example.com'", String.class);
        String ownerId = jdbc.queryForObject("SELECT user_id FROM staff_accounts WHERE email=?", String.class, ownerEmail);
        var caller = new app.plug.security.PlugPrincipal(ownerId, "ses_test",
                java.util.Set.of(app.plug.security.PlugPrincipal.SCOPE_ADMIN), true);
        var verify = new java.util.concurrent.atomic.AtomicReference<java.util.concurrent.CompletableFuture<Integer>>();
        new org.springframework.transaction.support.TransactionTemplate(transactions).executeWithoutResult(tx -> {
            staff.disable(caller, racer);
            verify.set(java.util.concurrent.CompletableFuture.supplyAsync(() -> {
                try {
                    return post("/v1/staff/login/verify", "{\"challenge_id\":\"" + started.get("challenge_id").asText()
                            + "\",\"code\":\"" + code.group(1) + "\"}").andReturn().getResponse().getStatus();
                } catch (Exception failure) {
                    throw new IllegalStateException(failure);
                }
            }));
            org.junit.jupiter.api.Assertions.assertThrows(java.util.concurrent.TimeoutException.class,
                    () -> verify.get().get(700, java.util.concurrent.TimeUnit.MILLISECONDS));
        });
        assertThat(verify.get().get(5, java.util.concurrent.TimeUnit.SECONDS)).isEqualTo(400);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM sessions WHERE user_id=? AND revoked_at IS NULL",
                Integer.class, racer)).isZero();
    }

    @Test
    void mailThatWasNotSentIsRecordedAsACategoryOnly(CapturedOutput output) throws Exception {
        owner();
        mail.onSend = () -> {
            throw new StaffMailer.Undelivered("refused_422", new IllegalStateException("private provider text"));
        };
        JsonNode started = challenge(ownerEmail, PASSWORD);
        assertThat(jdbc.queryForObject("SELECT reason FROM audit_events WHERE action='staff.code_unsent' AND resource_id=?",
                String.class, started.get("challenge_id").asText())).isEqualTo("refused_422");
        assertThat(output.getAll()).contains("staff_code_unsent reason=refused_422")
                .doesNotContain(ownerEmail, "private provider text", "sign-in code is");
    }

    @Test
    void anAddressOverItsOwnLimitCannotUseUpAnotherPersonsEmail() throws Exception {
        owner();
        jdbc.update("DELETE FROM rate_windows");
        for (int i = 0; i < 20; i++) challenge("someone" + i + "@example.com", "not the right password");
        String login = "{\"email\":\"" + ownerEmail + "\",\"password\":\"" + PASSWORD + "\"}";
        for (int i = 0; i < 6; i++) post("/v1/staff/login", login).andExpect(status().isTooManyRequests());
        mvc.perform(org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post("/v1/staff/login")
                .with(request -> { request.setRemoteAddr("203.0.113.77"); return request; })
                .contentType("application/json").content(login)).andExpect(status().isAccepted());
    }
}
