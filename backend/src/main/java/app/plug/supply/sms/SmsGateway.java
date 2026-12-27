package app.plug.supply.sms;

/// Sends one SMS and returns the provider's message sid (P3.S3). OutboundSmsWorker (P3.S9) calls it
/// after the send-time suppression check and owns retries. Implementations never log the number or
/// the body, and never put either in an exception message.
public interface SmsGateway {
    String send(String to, String body, String statusCallbackUrl);

    /// The provider never took the text (connection refused or timed out, HTTP 429): the worker retries with backoff.
    class TransientFailure extends RuntimeException {
        public TransientFailure(String message) { super(message, null, false, false); }
    }

    /// The request went out but the answer is unknown (read timeout, 5xx): the text may have been sent,
    /// so the worker dead-letters it and never retries.
    class UnknownOutcome extends RuntimeException {
        public UnknownOutcome(String message) { super(message, null, false, false); }
    }

    /// Never retried: the provider refused the text (4xx other than 429). errorCode is the provider's numeric code, or null.
    class PermanentFailure extends RuntimeException {
        private final String errorCode;
        public PermanentFailure(String errorCode) {
            super("The provider refused the text.", null, false, false);
            this.errorCode = errorCode;
        }
        public String getErrorCode() { return errorCode; }
    }
}
