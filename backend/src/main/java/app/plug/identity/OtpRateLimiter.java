package app.plug.identity;

import app.plug.foundation.ApiException;
import app.plug.foundation.FixedWindowLimiter;
import java.time.Duration;
import java.time.Instant;
import java.time.YearMonth;
import java.time.ZoneOffset;

// Three independent limits, from manual.docx 27.2. An attacker who controls many addresses
// is still bounded by the per-number limit; one with many numbers is still bounded by the
// per-address limit; and one who has a challenge in hand is bounded per challenge. A
// single limit is not a control, it is a speed bump.
//
// The refusal is identical whichever limit was reached, and always names the same wait.
// Distinguishable refusals let a caller map the limits and then work around them.
class OtpRateLimiter {
    private static final int PER_PHONE_MAX = 5;
    private static final Duration PER_PHONE_WINDOW = Duration.ofMinutes(15);
    private static final int PER_ADDRESS_MAX = 20;
    private static final Duration PER_ADDRESS_WINDOW = Duration.ofMinutes(15);
    private static final int PER_CHALLENGE_MAX = 5;
    private static final Duration PER_CHALLENGE_WINDOW = Duration.ofMinutes(10);
    private static final int RETRY_AFTER_SECONDS = 900;
    private static final Duration DAY = Duration.ofDays(1);
    // Longer than any month, so a month's counter never expires, or is purged, before the month ends.
    private static final Duration MONTH_ROW_LIFETIME = Duration.ofDays(32);

    private final FixedWindowLimiter limiter;
    private final AuditLog audit;

    OtpRateLimiter(AuditLog audit) {
        this(audit, new FixedWindowLimiter(8192));
    }

    OtpRateLimiter(AuditLog audit, FixedWindowLimiter limiter) {
        this.audit = audit;
        this.limiter = limiter;
    }

    void checkStart(String phoneHash, String addressPrefix) {
        // The address first: one that is over its own limit must not go on using up other people's numbers.
        consume("otp:start:address:" + addressPrefix, PER_ADDRESS_MAX, PER_ADDRESS_WINDOW, addressPrefix);
        consume("otp:start:phone:" + phoneHash, PER_PHONE_MAX, PER_PHONE_WINDOW, addressPrefix);
    }

    // Paid texts only: one number cannot use up the spending cap by asking again every 15 minutes.
    void checkDailyTexts(String phoneHash, String addressPrefix) {
        consume("otp:send:phone:" + phoneHash, PER_PHONE_MAX, DAY, addressPrefix);
    }

    // The spending cap: every sign-in text the whole service may send, whoever asks. A text is
    // counted before it is sent and never given back, because a failed send may still be charged.
    // The month is the UTC calendar month and part of the key, so one bill never holds two counts.
    // shortcut: the day is 24 hours from its first text, not a UTC date; the month bounds the cost.
    boolean trySpendText(int dailyLimit, int monthlyLimit, Instant now, String addressPrefix) {
        String reached = !limiter.tryConsume("otp:send:day", dailyLimit, DAY) ? "daily_cap"
                : !limiter.tryConsume("otp:send:month:" + YearMonth.from(now.atZone(ZoneOffset.UTC)),
                        monthlyLimit, MONTH_ROW_LIFETIME) ? "monthly_cap" : null;
        if (reached != null) {
            audit.recordAnonymous("otp.send_cap_reached", addressPrefix, reached);
        }
        return reached == null;
    }

    void checkVerify(String challengeId, String addressPrefix) {
        consume("otp:verify:challenge:" + challengeId, PER_CHALLENGE_MAX, PER_CHALLENGE_WINDOW, addressPrefix);
        consume("otp:verify:address:" + addressPrefix, PER_ADDRESS_MAX, PER_ADDRESS_WINDOW, addressPrefix);
    }

    // Called once a code has been accepted, so a person who mistyped twice before getting
    // it right does not carry those attempts into their next sign-in.
    void clearChallenge(String challengeId) {
        limiter.forget("otp:verify:challenge:" + challengeId);
    }

    private void consume(String key, int maximum, Duration window, String addressPrefix) {
        if (!limiter.tryConsume(key, maximum, window)) {
            // Recorded before the refusal so a burst is visible in the audit trail even
            // though the caller is told nothing beyond "too many attempts".
            audit.recordAnonymous("otp.rate_limited", addressPrefix, "limit_reached");
            throw ApiException.rateLimited(RETRY_AFTER_SECONDS);
        }
    }
}
