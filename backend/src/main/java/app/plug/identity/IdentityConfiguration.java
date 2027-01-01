package app.plug.identity;

import java.nio.file.Path;
import java.time.Clock;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.env.Environment;
import org.springframework.jdbc.core.JdbcTemplate;

// The module's wiring, and the flag that turns it on.
//
// Identity is off unless a database is present, which is what makes the rollback in the
// contract changelog a configuration change rather than a revert: with the flag off the
// routes are not registered at all, the migration stays applied and harmless, and Phase 0
// behaviour is exactly what it was. It is on in the db profile and in staging.
//
// The beans are declared here rather than annotated one by one so that nothing in this
// module can be picked up by a component scan while the flag is off.
@Configuration
@ConditionalOnProperty(prefix = "plug.identity", name = "enabled", havingValue = "true")
@EnableConfigurationProperties(IdentitySettings.class)
@org.springframework.scheduling.annotation.EnableScheduling
public class IdentityConfiguration {
    @Bean
    Clock identityClock() {
        return Clock.systemUTC();
    }

    @Bean
    Secrets identitySecrets(IdentitySettings settings) {
        return new Secrets(settings.pepper());
    }

    @Bean
    AuditLog auditLog(JdbcTemplate jdbc) {
        return new AuditLog(jdbc);
    }

    @Bean
    IdentityRepository identityRepository(JdbcTemplate jdbc) {
        return new IdentityRepository(jdbc);
    }

    @Bean
    SessionRepository sessionRepository(JdbcTemplate jdbc) {
        return new SessionRepository(jdbc);
    }

    @Bean
    PhoneChallengeRepository phoneChallengeRepository(JdbcTemplate jdbc) {
        return new PhoneChallengeRepository(jdbc);
    }

    // Registered as the security module's SessionAuthenticator by implementing its
    // interface. That is the only thing outside this package that depends on it.
    @Bean
    SessionService sessionService(SessionRepository sessions, IdentityRepository identities,
            AuditLog audit, IdentitySettings settings, Clock clock) {
        return new SessionService(sessions, identities, audit, settings, clock);
    }

    @Bean
    AppleIdentityVerifier appleIdentityVerifier(IdentitySettings settings, JdbcTemplate jdbc) {
        return new AppleIdentityVerifier(settings, jdbc);
    }

    @Bean
    GoogleIdentityVerifier googleIdentityVerifier(Environment environment, JdbcTemplate jdbc) {
        return new GoogleIdentityVerifier(environment.getProperty("plug.identity.google-client-id", ""),
                environment.getProperty("plug.identity.google-authorized-party", ""), jdbc,
                GoogleIdentityVerifier.decoder(GoogleIdentityVerifier.KEYS));
    }

    // Listed proxies may pass on their caller's address (CallerAddress). Exact addresses only, spelled as
    // the server prints them: IPv6 in full, without "::".
    @Bean
    Object trustedProxies(Environment environment) {
        var proxies = java.util.Arrays.stream(environment.getProperty("plug.identity.trusted-proxies", "").split(","))
                .map(String::strip).filter(value -> !value.isEmpty()).toList();
        CallerAddress.trust(proxies);
        CallerAddress.readFrom(environment.getProperty("plug.identity.client-address-header", ""));
        return proxies;
    }

    @Bean
    OtpRateLimiter otpRateLimiter(AuditLog audit) {
        return new OtpRateLimiter(audit);
    }

    // SMS is opt-in; development delivery remains confined to local environments.
    @Bean
    PhoneCodeSender phoneCodeSender(IdentitySettings settings, Environment environment) {
        if (settings.phoneDelivery() == IdentitySettings.PhoneDelivery.DEVELOPMENT) {
            return new DevelopmentPhoneCodeSender(environment.getRequiredProperty("plug.environment"),
                    Path.of(environment.getProperty("plug.identity.development-code-file", "build/development-phone-codes.txt")));
        }
        if (settings.phoneDelivery() == IdentitySettings.PhoneDelivery.TWILIO) {
            return new TwilioPhoneCodeSender(environment.getRequiredProperty("plug.sms.account-sid"),
                    environment.getRequiredProperty("plug.sms.auth-token"),
                    environment.getProperty("plug.sms.messaging-service-sid", ""),
                    environment.getProperty("plug.sms.from-number", ""));
        }
        return new NoPhoneCodeSender();
    }

    @Bean
    PhoneVerificationService phoneVerificationService(PhoneChallengeRepository challenges, OtpRateLimiter limiter,
            PhoneCodeSender sender, AuditLog audit, Secrets secrets, IdentitySettings settings, Clock clock,
            org.springframework.transaction.PlatformTransactionManager manager) {
        return new PhoneVerificationService(challenges, limiter, sender, audit, secrets, settings, clock, manager);
    }

    // Staff mail (ADR-013): none fails closed, development writes a local owner-only file,
    // resend sends real email.
    @Bean
    StaffMailer staffMailer(Environment environment) {
        String delivery = environment.getProperty("plug.staff.mail-delivery", "none");
        return switch (delivery) {
            case "development" -> new StaffMailer.Development(environment.getRequiredProperty("plug.environment"),
                    Path.of(environment.getProperty("plug.staff.development-mail-file", "build/development-staff-mail.txt")));
            case "resend" -> new StaffMailer.Resend(environment.getProperty("plug.staff.resend-api-key", ""),
                    environment.getProperty("plug.staff.mail-from", ""));
            case "none" -> new StaffMailer.None();
            default -> throw new IllegalStateException("plug.staff.mail-delivery must be none, development or resend.");
        };
    }

    @Bean
    RatingApproval ratingApproval(JdbcTemplate jdbc, StaffMailer mailer) { return new RatingApproval(jdbc, mailer); }

    @Bean
    StaffAccounts staffAccounts(JdbcTemplate jdbc, IdentityRepository identities, SessionService sessions, AuditLog audit,
            Secrets secrets, StaffMailer mailer, IdentitySettings settings, Clock clock, Environment environment,
            org.springframework.transaction.PlatformTransactionManager transactionManager) {
        return new StaffAccounts(jdbc, identities, sessions, audit, secrets, mailer, settings, clock,
                environment.getProperty("plug.staff.console-url", "http://localhost:5173"), transactionManager);
    }

    // The first owner is invited once, from configuration, while no staff account exists.
    @Bean
    org.springframework.context.ApplicationListener<org.springframework.boot.context.event.ApplicationReadyEvent>
            staffBootstrap(StaffAccounts staff, StaffMailer mailer, Environment environment) {
        return ready -> {
            String owner = environment.getProperty("plug.staff.owner-email", "");
            if (owner.isBlank()) return;
            if (!mailer.isAvailable()) {
                org.slf4j.LoggerFactory.getLogger(StaffAccounts.class)
                        .warn("staff_bootstrap_skipped reason=no_mail_delivery");
                return;
            }
            staff.bootstrap(owner).ifPresent(invite -> org.slf4j.LoggerFactory.getLogger(StaffAccounts.class)
                    .info("staff_bootstrap_invited invite={}", invite.inviteId()));
        };
    }

    @Bean
    AccountEraser accountEraser(JdbcTemplate jdbc, org.springframework.transaction.PlatformTransactionManager transactions,
            SessionService sessions, IdentityRepository identities, AuditLog audit,
            org.springframework.beans.factory.ObjectProvider<LiveWork> liveWork,
            @org.springframework.beans.factory.annotation.Value("${plug.account-erasure.enabled:true}") boolean enabled) {
        return new AccountEraser(jdbc, transactions, sessions, identities, audit, liveWork, enabled);
    }

    @Bean
    ReappliedDeletions reappliedDeletions(AccountEraser eraser, JdbcTemplate jdbc,
            org.springframework.beans.factory.ObjectProvider<LiveWork> liveWork, org.springframework.context.ApplicationContext context,
            @org.springframework.beans.factory.annotation.Value("${plug.reapply-deletions:}") String file,
            @org.springframework.beans.factory.annotation.Value("${plug.reapply-deletions-count:-1}") int count,
            @org.springframework.beans.factory.annotation.Value("${plug.reapply-deletions-holds:-1}") int holds) {
        return new ReappliedDeletions(eraser, jdbc, liveWork, context, file, count, holds);
    }

    @Bean
    AccountService accountService(IdentityRepository identities, SessionService sessions,
            AppleIdentityVerifier apple, GoogleIdentityVerifier google, PhoneVerificationService phones, AuditLog audit,
            Secrets secrets, IdentitySettings settings,
            org.springframework.transaction.PlatformTransactionManager transactionManager,
            AccountEraser eraser) {
        return new AccountService(identities, sessions, apple, google, phones, audit, secrets, settings, transactionManager,
                eraser);
    }
}
