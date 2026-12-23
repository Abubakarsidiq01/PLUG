package app.plug.foundation;

import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;

// Never attach provider exceptions, URLs, phone numbers or model input to telemetry.
public final class ExternalCall implements AutoCloseable {
    public enum Operation { INTENT, PHONE_CODE, SMS, PLACE_FEED, APPLE_AUTH, GOOGLE_AUTH, STAFF_MAIL, APNS }
    private final Observation observation;
    private boolean succeeded;

    private ExternalCall(Observation observation) {
        this.observation = observation;
    }

    public static ExternalCall start(ObservationRegistry registry, Operation operation) {
        try {
            return new ExternalCall(Observation.createNotStarted("plug.external", registry)
                    .lowCardinalityKeyValue("operation", operation.name()).start());
        } catch (RuntimeException unavailable) {
            return new ExternalCall(Observation.NOOP);
        }
    }

    public void success() { succeeded = true; }

    @Override public void close() {
        try {
            observation.lowCardinalityKeyValue("outcome", succeeded ? "success" : "failure").stop();
        } catch (RuntimeException unavailable) {
            // A broken telemetry handler must never cause a second delivery.
        }
    }
}
