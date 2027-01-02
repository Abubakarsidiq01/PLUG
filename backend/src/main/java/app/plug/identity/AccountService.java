package app.plug.identity;

import app.plug.foundation.ApiException;
import app.plug.identity.IdentityRecords.UserRow;
import app.plug.identity.SessionService.IssuedSession;
import app.plug.security.PlugPrincipal;
import java.time.Duration;
import java.time.Instant;
import java.util.Optional;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

// Where an account comes into existence, and where a guest becomes a real one.
//
// The rule the whole phase rests on: one person has one user id, for the life of the
// account. Signing in with Apple on top of a guest session keeps that id, which is why the
// request a guest started is still theirs afterwards, and why Phase 2 can key everything
// to the same identifier without inventing a second one (manual.docx 27.2).
public class AccountService {
    private static final Logger log = LoggerFactory.getLogger(AccountService.class);

    /// Deleting needs a sign-in this recent, so a phone left unlocked cannot end someone's account.
    static final Duration RECENT_SIGN_IN = Duration.ofMinutes(10);

    private final IdentityRepository identities;
    private final SessionService sessions;
    private final AppleIdentityVerifier apple;
    private final GoogleIdentityVerifier google;
    private final PhoneVerificationService phones;
    private final AuditLog audit;
    private final Secrets secrets;
    private final IdentitySettings settings;
    private final TransactionTemplate transaction;
    private final AccountEraser eraser;

    AccountService(IdentityRepository identities, SessionService sessions, AppleIdentityVerifier apple, GoogleIdentityVerifier google,
            PhoneVerificationService phones, AuditLog audit, Secrets secrets, IdentitySettings settings,
            PlatformTransactionManager transactionManager, AccountEraser eraser) {
        this.identities = identities;
        this.sessions = sessions;
        this.apple = apple;
        this.google = google;
        this.phones = phones;
        this.audit = audit;
        this.secrets = secrets;
        this.settings = settings;
        this.transaction = new TransactionTemplate(transactionManager);
        this.eraser = eraser;
    }

    record SignIn(IssuedSession session, UserRow user, ConsentState consent) {}

    record ConsentState(String currentVersion, String acceptedVersion, Instant acceptedAt) {}

    @Transactional
    public SignIn signInAsGuest(String consentVersion, String requestId) {
        requirePublishedConsent(consentVersion);
        UserRow user = identities.createUser(AccountType.GUEST);
        identities.recordConsent(user.id(), consentVersion, requestId);
        audit.recordChange(user.id(), AccountType.GUEST.storage(), "account.created", "user", user.id(), "guest");
        return issueFor(user, false);
    }

    public SignIn signInWithApple(String identityToken, String nonce, String consentVersion,
            PlugPrincipal caller, String requestId, String intent) {
        requirePublishedConsent(consentVersion);
        String subjectHash = secrets.hashSubject(apple.verify(identityToken, nonce).subject());
        return transaction.execute(status -> completeSignIn(AccountType.APPLE, subjectHash,
                consentVersion, caller, requestId, intent));
    }

    public SignIn signInWithGoogle(String identityToken, String nonce, String consentVersion,
            PlugPrincipal caller, String requestId, String intent) {
        requirePublishedConsent(consentVersion);
        String subjectHash = secrets.hashSubject(google.verify(identityToken, nonce).subject());
        return transaction.execute(status -> completeSignIn(AccountType.GOOGLE, subjectHash,
                consentVersion, caller, requestId, intent));
    }

    public SignIn verifyPhone(String challengeId, String code, String consentVersion,
            PlugPrincipal caller, String addressPrefix, String requestId, String intent) {
        requirePublishedConsent(consentVersion);
        return phones.verifyAndSignIn(challengeId, code, addressPrefix,
                phoneHash -> completeSignIn(AccountType.PHONE, phoneHash, consentVersion, caller, requestId, intent));
    }

    // The three-way decision every verified sign-in makes. Written once so the Apple path
    // and the phone path cannot drift into behaving differently about the same question.
    private SignIn completeSignIn(AccountType type, String subjectHash, String consentVersion,
            PlugPrincipal caller, String requestId, String intent) {
        Optional<UserRow> existing = identities.findUserByIdentity(type.storage(), subjectHash);
        // Intent is checked after ownership verification and before issuing any session.
        // Missing intent preserves compatibility with earlier clients' combined flow.
        if ("sign_up".equals(intent) && existing.isPresent()) {
            throw alreadyRegistered();
        }
        if ("sign_in".equals(intent) && existing.isEmpty()) {
            throw ApiException.authIntentConflict("account_not_found",
                    "No PLUG account exists for this sign-in method. Create an account first.");
        }
        UserRow guest = callerGuest(caller);

        if (guest != null) {
            if (existing.isPresent() && !existing.get().id().equals(guest.id())) {
                // The person already has an account under this identity. Merging two
                // accounts is a decision with consequences nobody can undo from a sign-in
                // screen, so it is refused here and the client offers the real account.
                audit.record(guest.id(), guest.type().storage(), "account.link_conflict",
                        "identity", type.storage(), "already_linked");
                throw ApiException.conflict("That sign-in is already connected to another PLUG account."
                        + " Sign in to that account instead.");
            }
            if (existing.isEmpty() && !identities.attachIdentity(guest.id(), type.storage(), subjectHash)) {
                if ("sign_up".equals(intent)) { throw alreadyRegistered(); }
                // The unique constraint refused it, which means another request attached
                // the same subject while this one was deciding.
                throw ApiException.conflict("That sign-in is already connected to another PLUG account."
                        + " Sign in to that account instead.");
            }
            identities.promoteAccountType(guest.id(), type);
            identities.recordConsent(guest.id(), consentVersion, requestId);
            // Upgrading is a change to how the account is secured, so everything issued
            // under the weaker guest identity stops working (manual.docx 25.2). The user
            // id does not change, so nothing the guest started is lost.
            sessions.revokeAllForUser(guest.id(), AccountType.GUEST, "security_change");
            audit.recordChange(guest.id(), type.storage(), "account.upgraded", "user", guest.id(), type.storage());
            log.info("account_upgraded user={} to={}", PlugPrincipal.hashForLogging(guest.id()), type.storage());
            return issueFor(identities.findUser(guest.id()).orElseThrow(), false);
        }

        UserRow user = existing.orElse(null);
        if (user == null) {
            user = identities.createUser(type);
            if (!identities.attachIdentity(user.id(), type.storage(), subjectHash)) {
                if ("sign_up".equals(intent)) { throw alreadyRegistered(); }
                throw ApiException.conflict("That sign-in is already connected to another PLUG account.");
            }
            audit.recordChange(user.id(), type.storage(), "account.created", "user", user.id(), type.storage());
        } else {
            audit.recordChange(user.id(), type.storage(), "account.signed_in", "user", user.id(), type.storage());
        }
        identities.recordConsent(user.id(), consentVersion, requestId);
        return issueFor(user, false);
    }

    private static ApiException alreadyRegistered() {
        return ApiException.authIntentConflict("account_exists",
                "You already have a PLUG account. Sign in instead.");
    }

    @Transactional
    public ConsentState acceptConsent(PlugPrincipal principal, String version, String requestId) {
        requirePublishedConsent(version);
        UserRow user = requireActive(principal.userId());
        identities.recordConsent(user.id(), version, requestId);
        audit.recordChange(user.id(), user.type().storage(), "consent.accepted", "consent", version, null);
        return consentFor(user.id());
    }

    // Rotation returns the same shape as a sign-in, because that is what the client has
    // to store: a client that handles refresh differently from sign-in is a client with two
    // ways to end up holding a stale token. A refused refresh commits: it may have revoked a chain.
    @Transactional(noRollbackFor = ApiException.class)
    public SignIn refresh(String refreshToken) {
        IssuedSession rotated = sessions.rotate(refreshToken);
        UserRow user = requireActive(rotated.userId());
        return new SignIn(rotated, user, consentFor(user.id()));
    }

    @Transactional(readOnly = true)
    public SignIn describe(PlugPrincipal principal) {
        UserRow user = requireActive(principal.userId());
        return new SignIn(null, user, consentFor(user.id()));
    }

    // Deleting an account revokes every session it has, in the same transaction. Doing only
    // one of the two leaves a live credential pointing at a deleted account.
    @Transactional
    public void deleteAccount(PlugPrincipal principal) {
        if (!principal.hasScope(PlugPrincipal.SCOPE_MEMBER)) throw ApiException.forbidden("Member session required.");
        UserRow user = identities.lockForDeletion(principal.userId(), principal.sessionId()).orElseThrow(
                () -> ApiException.unauthenticated("Your session has ended. Sign in again."));
        if (!identities.signedInWithin(principal.sessionId(), RECENT_SIGN_IN)) {
            throw ApiException.requestError(403, "forbidden", "session", "recent_sign_in_required",
                    "Sign out, sign in again, then delete your account.");
        }
        eraser.close(user, user.id(), user.type().storage(), null);
    }

    private SignIn issueFor(UserRow user, boolean multiFactorVerified) {
        return new SignIn(sessions.issue(user.id(), user.type(), multiFactorVerified), user, consentFor(user.id()));
    }

    private ConsentState consentFor(String userId) {
        return identities.latestConsent(userId)
                .map(row -> new ConsentState(settings.consentVersion(), row.version(), row.acceptedAt()))
                .orElseGet(() -> new ConsentState(settings.consentVersion(), null, null));
    }

    // A caller may only upgrade a guest. Presenting a session that is already a member
    // means the client is trying to link a second identity, which this phase does not do.
    private UserRow callerGuest(PlugPrincipal caller) {
        if (caller == null) {
            return null;
        }
        // Locked, so a refresh in flight or a second upgrade of the same guest waits for this one.
        UserRow user = identities.lockUser(caller.userId()).filter(UserRow::isActive).orElseThrow(
                () -> ApiException.unauthenticated("Your session has ended. Sign in again."));
        if (user.type() != AccountType.GUEST) {
            throw ApiException.conflict("This account is already signed in. Sign out first to use a different one.");
        }
        return user;
    }

    private UserRow requireActive(String userId) {
        UserRow user = identities.findUser(userId).orElseThrow(
                () -> ApiException.unauthenticated("Your session has ended. Sign in again."));
        if (!user.isActive()) {
            throw ApiException.unauthenticated("Your session has ended. Sign in again.");
        }
        return user;
    }

    // Consent is only meaningful if the server knows what the person was shown. A version
    // it never published is rejected rather than recorded as agreement to unknown text.
    private void requirePublishedConsent(String version) {
        if (!settings.consentVersion().equals(version)) {
            throw ApiException.validation("consent_version", "unsupported",
                    "Please review the current Terms and Privacy Policy to continue.");
        }
    }
}
