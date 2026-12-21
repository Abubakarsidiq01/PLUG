package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.Mockito.mock;

import app.plug.foundation.ExternalCall;
import io.micrometer.core.instrument.observation.DefaultMeterObservationHandler;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import io.micrometer.observation.ObservationRegistry;
import org.junit.jupiter.api.Test;

class PerformanceTelemetryTest {
    @Test void externalCallsSeparateFailureAndSuccess() {
        var registry = ObservationRegistry.create();
        var meters = new SimpleMeterRegistry();
        registry.observationConfig().observationHandler(new DefaultMeterObservationHandler(meters));
        try (var call = ExternalCall.start(registry, ExternalCall.Operation.SMS)) { call.success(); }
        try (var call = ExternalCall.start(registry, ExternalCall.Operation.SMS)) { /* failed */ }
        for (String outcome : java.util.List.of("success", "failure")) {
            assertThat(meters.get("plug.external").tags("operation", "SMS", "outcome", outcome)
                    .timer().count()).isOne();
        }
    }

    @Test void lagExcludesFirstTickAndDisabledWorkers() {
        var meters = new SimpleMeterRegistry();
        var service = mock(RequestService.class);
        var worker = new RequestWorker(service, true, 1000, meters);
        var timer = meters.get("plug.worker.lag").timer();
        new RequestWorker(service, false, 1000, meters).tick();
        worker.tick();
        assertThat(timer.count()).isZero();
        worker.tick();
        assertThat(timer.count()).isOne();
    }
}
