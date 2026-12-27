package app.plug.reputation;

import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

@Component
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.ratings.enabled"}, havingValue = "true")
class ReputationWorker {
    private final ReputationLedger ledger;
    private final JdbcTemplate jdbc;
    private final boolean enabled;

    ReputationWorker(ReputationLedger ledger, JdbcTemplate jdbc,
            @org.springframework.beans.factory.annotation.Value("${plug.requests-v2.worker-enabled:true}") boolean enabled) {
        this.ledger = ledger;
        this.jdbc = jdbc;
        this.enabled = enabled;
    }

    @Scheduled(fixedDelay = 3600000, initialDelay = 60000)
    void refresh() {
        if (!enabled) return;
        for (String provider : jdbc.queryForList("SELECT user_id FROM provider_profiles WHERE retired_at IS NULL ORDER BY user_id", String.class)) {
            try { ledger.refresh(provider, "scheduled"); }
            catch (RuntimeException error) {
                org.slf4j.LoggerFactory.getLogger(ReputationWorker.class)
                        .warn("reputation_refresh_failed exception_type={}", error.getClass().getSimpleName());
            }
        }
    }
}
