package app.plug.request;

/// Sends one SMS and returns the provider's message sid (P3.S3). The outbound worker that calls
/// it, with the send-time suppression check and retries, is P3.S9. Implementations never log
/// the number or the body.
public interface SmsGateway {
    String send(String to, String body, String statusCallbackUrl);
}
