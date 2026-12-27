package app.plug.request;

import app.plug.supply.sms.SupplierPhones;

import java.util.concurrent.atomic.AtomicInteger;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.transaction.PlatformTransactionManager;

/// Opt-in APNs selection push delivery. Off by default until an Apple Developer Program sender
/// bean and dedicated encryption key are supplied; when no Sender bean exists, delivery fails
/// closed without claiming success.
@Configuration
@ConditionalOnProperty(prefix = "plug.apns", name = "enabled", havingValue = "true")
public class ProviderPushConfiguration {
    @Bean
    @ConditionalOnMissingBean(ProviderPush.Sender.class)
    ProviderPush.Sender disabledApnsSender() {
        return (token, match, deadline) -> {
            throw new IllegalStateException("APNs sender is not configured.");
        };
    }

    @Bean
    ProviderPush providerPush(JdbcTemplate jdbc, PlatformTransactionManager manager,
            @Value("${plug.identity.pepper:}") String pepper,
            @Value("${plug.apns.token-key:}") String tokenKey,
            @Value("${plug.apns.environment:sandbox}") String environment,
            ProviderPush.Sender sender) {
        if (!"sandbox".equals(environment) && !"production".equals(environment)) {
            throw new IllegalStateException("plug.apns.environment must be sandbox or production.");
        }
        return new ProviderPush(jdbc, manager, new SupplierPhones(pepper, tokenKey), environment, sender);
    }

    @Bean
    @ConditionalOnProperty(prefix = "plug.requests-v2", name = "worker-enabled", havingValue = "true", matchIfMissing = true)
    ProviderPushWorker providerPushWorker(ProviderPush push) {
        return new ProviderPushWorker(push);
    }

    static final class ProviderPushWorker {
        private static final int BATCH = 10;
        private static final int SWEEP_EVERY_RUNS = 60;
        private final ProviderPush push;
        private final AtomicInteger ticks = new AtomicInteger();

        ProviderPushWorker(ProviderPush push) { this.push = push; }

        @Scheduled(fixedDelayString = "${plug.apns.poll-delay-ms:10000}")
        void tick() {
            for (int i = 0; i < BATCH && push.deliverOne(); i++) {
                // Stop early when no eligible pending reservation remains or transport failed.
            }
            if (ticks.incrementAndGet() % SWEEP_EVERY_RUNS == 0) {
                push.sweep();
            }
        }
    }
}
