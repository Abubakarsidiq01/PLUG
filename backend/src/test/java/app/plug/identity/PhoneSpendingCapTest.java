package app.plug.identity;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.argThat;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.ArgumentMatchers.startsWith;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import app.plug.foundation.ApiException;
import app.plug.foundation.FixedWindowLimiter;
import app.plug.identity.IdentitySettings.PhoneDelivery;
import java.sql.SQLException;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import javax.sql.DataSource;
import org.junit.jupiter.api.Test;
import org.springframework.transaction.PlatformTransactionManager;

// The cap on paid sign-in texts. The shared, restart-proof counter itself is covered by
// SharedLimiterDatabaseTest; these check when a text is counted and when it is refused.
class PhoneSpendingCapTest {
    private static final String ADDRESS = "10.1.2.0/24";

    private final AuditLog audit = mock(AuditLog.class);
    private int sends;
    private boolean failSends;
    private Instant now = Instant.parse("2026-12-28T12:00:00Z");

    @Test
    void anAddressOverItsOwnLimitCannotUseUpAnotherPersonsNumber() {
        var limiter = new FixedWindowLimiter(100);
        var limits = new OtpRateLimiter(audit, limiter);
        for (int i = 0; i < 20; i++) limits.checkStart("someone" + i, ADDRESS);
        for (int i = 0; i < 6; i++) {
            assertThrows(ApiException.class, () -> limits.checkStart("victim", ADDRESS));
        }
        limits.checkStart("victim", "203.0.113.0/24");
    }

    @Test
    void theDailyCapStopsTheSendAndIsAudited() {
        var phones = service(PhoneDelivery.TWILIO, 2, 200, new FixedWindowLimiter(100));
        phones.start(number(1), ADDRESS);
        phones.start(number(2), ADDRESS);
        assertRefused("dependency_unavailable", phones, number(3));
        assertEquals(2, sends);
        verify(audit).recordAnonymous("otp.send_cap_reached", ADDRESS, "daily_cap");
    }

    @Test
    void theMonthlyCapStopsTheSendAndIsAudited() {
        var phones = service(PhoneDelivery.TWILIO, 20, 1, new FixedWindowLimiter(100));
        phones.start(number(1), ADDRESS);
        assertRefused("dependency_unavailable", phones, number(2));
        assertEquals(1, sends);
        verify(audit).recordAnonymous("otp.send_cap_reached", ADDRESS, "monthly_cap");
    }

    @Test
    void theMonthlyCountHoldsAllMonthAndStartsFreshInTheNext() {
        var limiter = new FixedWindowLimiter(100);
        now = Instant.parse("2027-01-01T00:00:00Z");
        service(PhoneDelivery.TWILIO, 20, 1, limiter).start(number(1), ADDRESS);
        now = Instant.parse("2027-01-31T23:59:59Z");
        assertRefused("dependency_unavailable", service(PhoneDelivery.TWILIO, 20, 1, limiter), number(2));
        now = Instant.parse("2027-02-01T00:00:00Z");
        service(PhoneDelivery.TWILIO, 20, 1, limiter).start(number(3), ADDRESS);
        assertEquals(2, sends);
    }

    @Test
    void theMonthlyCounterRowOutlivesTheLongestMonth() {
        var limiter = mock(FixedWindowLimiter.class);
        when(limiter.tryConsume(anyString(), anyInt(), any())).thenReturn(true);
        new OtpRateLimiter(audit, limiter).trySpendText(50, 500, Instant.parse("2027-01-01T00:00:00Z"), ADDRESS);
        verify(limiter).tryConsume(eq("otp:send:month:2027-01"), eq(500),
                argThat(lifetime -> lifetime.compareTo(Duration.ofDays(31)) > 0));
    }

    @Test
    void aPerNumberRefusalDoesNotUseUpTheCap() {
        var phones = service(PhoneDelivery.TWILIO, 6, 200, new FixedWindowLimiter(100));
        for (int i = 0; i < 5; i++) phones.start(number(1), ADDRESS);
        for (int i = 0; i < 3; i++) assertRefused("rate_limited", phones, number(1));
        phones.start(number(2), ADDRESS);
        assertEquals(6, sends);
    }

    @Test
    void aNumberOverItsDailyTextsIsRateLimitedBeforeTheCapIsCounted() {
        var limiter = mock(FixedWindowLimiter.class);
        when(limiter.tryConsume(anyString(), anyInt(), any())).thenReturn(true);
        when(limiter.tryConsume(startsWith("otp:send:phone:"), eq(5), eq(Duration.ofDays(1)))).thenReturn(false);
        assertRefused("rate_limited", service(PhoneDelivery.TWILIO, 50, 500, limiter), number(1));
        assertEquals(0, sends);
        verify(limiter, never()).tryConsume(eq("otp:send:day"), anyInt(), any());
        verify(limiter, never()).tryConsume(startsWith("otp:send:month:"), anyInt(), any());
    }

    @Test
    void aFailedSendStillCounts() {
        var phones = service(PhoneDelivery.TWILIO, 1, 200, new FixedWindowLimiter(100));
        failSends = true;
        assertRefused("dependency_unavailable", phones, number(1));
        failSends = false;
        assertRefused("dependency_unavailable", phones, number(2));
        assertEquals(1, sends);
    }

    @Test
    void aNumberOutsidePlusOneIsRefusedWithoutCounting() {
        var phones = service(PhoneDelivery.TWILIO, 1, 200, new FixedWindowLimiter(100));
        assertRefused("validation_failed", phones, "+2348031234567");
        assertEquals(0, sends);
        phones.start(number(1), ADDRESS);
        assertEquals(1, sends);
    }

    @Test
    void anUnreadableCounterSendsNothing() throws SQLException {
        DataSource broken = mock(DataSource.class);
        when(broken.getConnection()).thenThrow(new SQLException("down"));
        var phones = service(PhoneDelivery.TWILIO, 20, 200, new FixedWindowLimiter(broken));
        assertThrows(IllegalStateException.class, () -> phones.start(number(1), ADDRESS));
        assertEquals(0, sends);
    }

    @Test
    void developmentDeliveryIsNeitherCappedNorLimitedToTheUs() {
        var phones = service(PhoneDelivery.DEVELOPMENT, 0, 0, new FixedWindowLimiter(100));
        phones.start(number(1), ADDRESS);
        phones.start("+2348031234567", ADDRESS);
        assertEquals(2, sends);
        verify(audit, never()).recordAnonymous(anyString(), anyString(), anyString());
    }

    @Test
    void aNegativeLimitStopsStartup() {
        assertThrows(IllegalArgumentException.class, () -> settings(PhoneDelivery.TWILIO, -1, 200));
        assertThrows(IllegalArgumentException.class, () -> settings(PhoneDelivery.TWILIO, 20, -1));
    }

    private static String number(int last) {
        return "+1312555010" + last;
    }

    private static void assertRefused(String code, PhoneVerificationService phones, String number) {
        assertEquals(code, assertThrows(ApiException.class, () -> phones.start(number, ADDRESS)).code());
    }

    private PhoneVerificationService service(PhoneDelivery delivery, int daily, int monthly, FixedWindowLimiter limiter) {
        var challenges = mock(PhoneChallengeRepository.class);
        when(challenges.reserve(anyString(), anyString(), any())).thenReturn("cha_test");
        when(challenges.activate("cha_test")).thenReturn(true);
        PhoneCodeSender sender = new PhoneCodeSender() {
            @Override
            public void send(String phoneNumber, String code) {
                sends++;
                if (failSends) throw ApiException.dependencyUnavailable("We could not send a text.", 60);
            }

            @Override
            public boolean isAvailable() {
                return true;
            }
        };
        var settings = settings(delivery, daily, monthly);
        return new PhoneVerificationService(challenges, new OtpRateLimiter(audit, limiter), sender, audit,
                new Secrets(settings.pepper()), settings, Clock.fixed(now, ZoneOffset.UTC), mock(PlatformTransactionManager.class));
    }

    private static IdentitySettings settings(PhoneDelivery delivery, int daily, int monthly) {
        return new IdentitySettings(true, "2026-12-29", "identity-test-pepper-value-not-used-anywhere-real",
                Duration.ofMinutes(15), Duration.ofDays(30), Duration.ofDays(7), Duration.ofMinutes(10), 5,
                "app.test", "https://appleid.apple.com", "https://appleid.apple.com/auth/keys", delivery, daily, monthly);
    }
}
