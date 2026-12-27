package app.plug.request;

import java.sql.Timestamp;
import java.time.Duration;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

/// Deletes request_idempotency rows older than the 24 hour replay window RequestService.replay already uses.
/// Bounded: at most batch x maxBatches rows per run; request_idempotency_retention_idx(created_at) serves the scan.
@Component
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
class IdempotencySweeper {
    static final Duration TTL = Duration.ofHours(24);
    private final JdbcTemplate jdbc;
    private final RequestClock clock;
    private final boolean enabled;
    private final int batch;
    private final int maxBatches;

    IdempotencySweeper(JdbcTemplate jdbc, RequestClock clock,
            @Value("${plug.requests-v2.idempotency-sweep-enabled:true}") boolean enabled,
            @Value("${plug.requests-v2.idempotency-sweep-batch:500}") int batch,
            @Value("${plug.requests-v2.idempotency-sweep-max-batches:20}") int maxBatches) {
        this.jdbc = jdbc;
        this.clock = clock;
        this.enabled = enabled;
        this.batch = batch;
        this.maxBatches = maxBatches;
    }

    @Scheduled(fixedDelayString = "${plug.requests-v2.idempotency-sweep-delay-ms:3600000}", initialDelay = 120000)
    void sweep() {
        if (!enabled) return;
        try { run(); }
        catch (RuntimeException failure) {
            org.slf4j.LoggerFactory.getLogger(IdempotencySweeper.class)
                    .warn("idempotency_sweep_failed exception_type={}", failure.getClass().getSimpleName());
        }
    }

    int run() {
        Timestamp cutoff = Timestamp.from(clock.clock().instant().minus(TTL));
        int total = 0;
        for (int i = 0; i < maxBatches; i++) {
            int deleted = jdbc.update("DELETE FROM request_idempotency WHERE ctid IN"
                    + " (SELECT ctid FROM request_idempotency WHERE created_at<=? LIMIT ?)", cutoff, batch);
            total += deleted;
            if (deleted < batch) break;
        }
        return total;
    }
}
