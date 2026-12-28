package app.plug.identity;

import app.plug.foundation.ExternalCall;
import io.micrometer.observation.ObservationRegistry;
import org.springframework.beans.factory.annotation.Autowired;
import app.plug.foundation.ApiException;
import app.plug.identity.IdentityRecords.ChallengeRow;
import java.time.Clock;
import java.time.Instant;
import java.util.function.Function;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

// Phone verification: issue a code, then accept exactly one correct answer to it inside a
// short window. Three separate controls apply, because each one covers a different attack.
//
//   the rate limits    bound how often codes can be asked for at all
//   the attempt limit  bounds guesses against one challenge
//   the expiry         bounds how long a leaked code is worth anything
//
// A wrong code and an expired one are both validation_failed, distinguished by the details
// token the client branches on. Running out of attempts is rate_limited: the thing that
// stopped the caller was a limit, and saying so lets a real person understand the wait.
class PhoneVerificationService {
    @Autowired private ObservationRegistry observations = ObservationRegistry.NOOP;

    private static final int CODE_DIGITS = 6;

    private final PhoneChallengeRepository challenges;
    private final OtpRateLimiter limiter;
    private final PhoneCodeSender sender;
    private final AuditLog audit;
    private final Secrets secrets;
    private final IdentitySettings settings;
    private final Clock clock;
    private final TransactionTemplate transaction;

    PhoneVerificationService(PhoneChallengeRepository challenges, OtpRateLimiter limiter, PhoneCodeSender sender,
            AuditLog audit, Secrets secrets, IdentitySettings settings, Clock clock, PlatformTransactionManager manager) {
        this.transaction = new TransactionTemplate(manager);
        this.challenges = challenges;
        this.limiter = limiter;
        this.sender = sender;
        this.audit = audit;
        this.secrets = secrets;
        this.settings = settings;
        this.clock = clock;
    }

    record StartedChallenge(String challengeId, Instant expiresAt, int attemptsRemaining) {}

    // The response is the same whether or not the number is already known to PLUG. An
    // endpoint that answers differently for a known number is an account-enumeration tool.
    StartedChallenge start(String phoneNumber, String addressPrefix) {
        boolean paidTexts = settings.phoneDelivery() == IdentitySettings.PhoneDelivery.TWILIO;
        // US only for now. +1 also covers Canada and the Caribbean, so the real block is Twilio's
        // geographic permissions (docs/runbooks/auth-provider-setup.md).
        if (paidTexts && !phoneNumber.matches("\\+1[2-9][0-9]{9}")) {
            throw ApiException.validation("phone_number", "invalid", "Phone sign-in works with US numbers only right now.");
        }
        String phoneHash = secrets.hashSubject(phoneNumber);
        limiter.checkStart(phoneHash, addressPrefix);
        if (!sender.isAvailable()) {
            audit.recordAnonymous("otp.start_unavailable", addressPrefix, "no_delivery_channel");
            throw cannotSend();
        }
        if (paidTexts) {
            limiter.checkDailyTexts(phoneHash, addressPrefix);
            if (!limiter.trySpendText(settings.phoneDailyLimit(), settings.phoneMonthlyLimit(),
                    clock.instant(), addressPrefix)) {
                throw cannotSend();
            }
        }
        String code = Secrets.numericCode(CODE_DIGITS);
        Instant expiresAt = clock.instant().plus(settings.phoneCodeTtl());
        // Reserve before dispatch so database failure cannot initiate a send. A timeout may mean the
        // gateway accepted the message. Never retry it automatically. Unconfirmed rows stay unusable
        // until the normal expiry sweep removes them, including after a process crash.
        String challengeId = challenges.reserve(phoneHash, secrets.hashSubject(code), expiresAt);
        try (var call = ExternalCall.start(observations, ExternalCall.Operation.PHONE_CODE)) {
            sender.send(phoneNumber, code);
            call.success();
        }
        transaction.executeWithoutResult(ignored -> {
            if (!challenges.activate(challengeId)) {
                throw ApiException.dependencyUnavailable("That code expired. Request another code.", 60);
            }
            audit.recordChange(AuditLog.ACTOR_ANONYMOUS, AuditLog.ACTOR_ANONYMOUS, "otp.started", "address", addressPrefix, null);
        });
        return new StartedChallenge(challengeId, expiresAt, settings.phoneCodeAttempts());
    }

    // An attempt must commit even on refusal. Do it before borrowing the connection for
    // sign-in so parallel requests cannot each hold one connection while waiting for another.
    <T> T verifyAndSignIn(String challengeId, String code, String addressPrefix, Function<String, T> signIn) {
        limiter.checkVerify(challengeId, addressPrefix);
        // An unknown challenge id is reported as an expired one. Telling a caller that a
        // challenge never existed distinguishes a guessed id from a real one.
        ChallengeRow challenge = challenges.find(challengeId).orElseThrow(PhoneVerificationService::expired);
        if (challenge.consumedAt() != null || !challenge.expiresAt().isAfter(clock.instant())) {
            throw expired();
        }
        if (challenge.attemptsUsed() >= settings.phoneCodeAttempts()) {
            throw ApiException.rateLimited(Math.toIntExact(settings.phoneCodeTtl().toSeconds()));
        }
        int used = challenges.countAttempt(challengeId);
        if (used > settings.phoneCodeAttempts()) {
            throw ApiException.rateLimited(Math.toIntExact(settings.phoneCodeTtl().toSeconds()));
        }
        // Both sides are hashes of the same length, compared in constant time. Comparing
        // the codes themselves leaks their length and their matching prefix through timing.
        if (!Secrets.matches(challenge.codeHash(), secrets.hashSubject(code))) {
            audit.recordAnonymous("otp.failed", addressPrefix, "invalid_code attempts=" + used);
            if (used >= settings.phoneCodeAttempts()) {
                throw ApiException.rateLimited(Math.toIntExact(settings.phoneCodeTtl().toSeconds()));
            }
            throw ApiException.validation("code", "invalid", "That code is not correct.");
        }
        T result = transaction.execute(ignored -> {
            // Recheck expiry and attempts in the conditional update. Consumption and session
            // creation commit together, including when two callers present the same code.
            if (!challenges.consume(challengeId, settings.phoneCodeAttempts())) throw expired();
            T session = signIn.apply(challenge.phoneHash());
            audit.recordChange(AuditLog.ACTOR_ANONYMOUS, AuditLog.ACTOR_ANONYMOUS, "otp.verified", "address", addressPrefix, null);
            return session;
        });
        limiter.clearChallenge(challengeId);
        return result;
    }

    private static ApiException cannotSend() {
        return ApiException.dependencyUnavailable(
                "We cannot send codes right now. Choose another sign-in method or continue as a guest.", 60);
    }

    private static ApiException expired() {
        return ApiException.validation("code", "expired", "That code has expired. Request a new one.");
    }
}
