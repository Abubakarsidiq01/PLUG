package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;

import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import org.junit.jupiter.api.Test;

class IntentFallbackMetricTest {
    @Test void countsErrorsThenBreakerOpen() throws Exception {
        var meters = new SimpleMeterRegistry();
        try (var adapter = IntentAdapterTest.adapter((text, now, zone, deadline) -> { throw new IllegalStateException(); })) {
            adapter.setMeters(meters);
            for (int i = 0; i < 4; i++) adapter.classify("Something nearby", IntentAdapterTest.HERE, "America/Chicago");
        }
        assertThat(meters.counter("plug.intent.fallback", "reason", "error").count()).isEqualTo(3);
        assertThat(meters.counter("plug.intent.fallback", "reason", "breaker_open").count()).isEqualTo(1);
    }
}
