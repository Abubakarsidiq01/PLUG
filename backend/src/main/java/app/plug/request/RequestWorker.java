package app.plug.request;

import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.util.concurrent.TimeUnit;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

@Component
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
public class RequestWorker {
    private final RequestService service;
    private final boolean enabled;
    private final Timer lag;
    private final long delayNanos;
    private long completed;

    public RequestWorker(RequestService service, @Value(
            "${plug.requests-v2.worker-enabled:true}") boolean enabled,
            @Value("${plug.requests-v2.worker-delay-ms:1000}") long delayMs, MeterRegistry meters) {
        lag = meters.timer("plug.worker.lag", "worker", "requests");
        delayNanos = TimeUnit.MILLISECONDS.toNanos(delayMs);
        this.service = service;
        this.enabled = enabled;
    }
    @Scheduled(fixedDelayString = "${plug.requests-v2.worker-delay-ms:1000}")
    public void tick() {
        if (!enabled) return;
        // Fixed delay starts after the previous run finishes. Exclude work time and startup.
        if (completed != 0) lag.record(Math.max(0, System.nanoTime() - completed - delayNanos), TimeUnit.NANOSECONDS);
        try { service.workOnce(); }
        catch (RuntimeException failure) {
            // No SQL, payload or provider exception text in operational logs.
            org.slf4j.LoggerFactory.getLogger(RequestWorker.class).warn("request_worker_failed exception_type={}",
                    failure.getClass().getSimpleName());
        } finally {
            completed = System.nanoTime();
        }
    }
}
