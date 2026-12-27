package app.plug.supply.sms;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.net.ConnectException;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpConnectTimeoutException;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Base64;
import java.util.Map;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/// delivery=twilio: one POST to Twilio's Messages resource with Basic auth. It refuses to exist
/// without an account, a token, a sender (number or Messaging Service), the SMS terms URL and a
/// support contact (owner: unconfirmed terms or support block real sending). No retry here: a connect
/// failure or HTTP 429 throws TransientFailure, a read timeout or 5xx UnknownOutcome, another 4xx
/// PermanentFailure with Twilio's error code, and OutboundSmsWorker decides (P3.S9). Nothing is logged.
public final class TwilioSmsGateway implements SmsGateway {
    private static final ObjectMapper JSON = new ObjectMapper();
    private final HttpClient client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();
    private final URI endpoint;
    private final String authorization;
    private final String sender;

    public TwilioSmsGateway(String baseUrl, String accountSid, String authToken, String fromNumber, String messagingServiceSid,
            String termsUrl, String supportContact) {
        if (blank(baseUrl) || blank(accountSid) || blank(authToken) || (blank(fromNumber) && blank(messagingServiceSid))
                || blank(termsUrl) || blank(supportContact)) {
            throw new IllegalStateException("delivery=twilio needs the Twilio account, auth token, a sender, the SMS terms URL"
                    + " and a support contact.");
        }
        this.endpoint = URI.create(baseUrl.replaceAll("/+$", "") + "/2010-04-01/Accounts/" + URLEncoder.encode(accountSid,
                StandardCharsets.UTF_8) + "/Messages.json");
        this.authorization = "Basic " + Base64.getEncoder().encodeToString((accountSid + ":" + authToken).getBytes(StandardCharsets.UTF_8));
        this.sender = blank(messagingServiceSid) ? "&From=" + encode(fromNumber) : "&MessagingServiceSid=" + encode(messagingServiceSid);
    }

    @Override public String send(String to, String body, String statusCallbackUrl) {
        String form = "To=" + encode(to) + sender + "&Body=" + encode(body) + "&StatusCallback=" + encode(statusCallbackUrl);
        // Manual 19.7: 5 s for the whole request.
        var request = HttpRequest.newBuilder(endpoint).timeout(Duration.ofSeconds(5)).header("Authorization", authorization)
                .header("Content-Type", "application/x-www-form-urlencoded").POST(HttpRequest.BodyPublishers.ofString(form)).build();
        int status;
        byte[] answer;
        // The whole call, headers and the bounded body read, finishes within 5 s or the outcome is unknown.
        var call = client.sendAsync(request, HttpResponse.BodyHandlers.ofInputStream()).thenApply(response -> {
            // At most 64 KiB of the answer is read; the rest is dropped with the stream.
            try (var in = response.body()) { return Map.entry(response.statusCode(), in.readNBytes(65_536)); }
            catch (IOException broken) { throw new UncheckedIOException(broken); }
        });
        try {
            var result = call.get(5, TimeUnit.SECONDS);
            status = result.getKey();
            answer = result.getValue();
        } catch (ExecutionException failed) {
            Throwable cause = failed.getCause();
            if (cause instanceof HttpConnectTimeoutException || cause instanceof ConnectException) {
                throw new SmsGateway.TransientFailure("Twilio could not be reached.");
            }
            // A read timeout or a broken answer after the request went out: Twilio may have taken the text.
            throw new SmsGateway.UnknownOutcome("Twilio's answer was lost.");
        } catch (TimeoutException slow) {
            call.cancel(true);
            throw new SmsGateway.UnknownOutcome("Twilio did not answer in time.");
        } catch (InterruptedException interrupted) {
            call.cancel(true);
            Thread.currentThread().interrupt();
            throw new SmsGateway.UnknownOutcome("Sending the text was interrupted.");
        }
        if (status == 429) throw new SmsGateway.TransientFailure("Twilio is rate limiting.");
        if (status >= 400 && status < 500) {
            String code = field(answer, "code");
            throw new SmsGateway.PermanentFailure(code != null && code.matches("[0-9]{1,10}") ? code : null);
        }
        String sid = status == 201 ? field(answer, "sid") : null;
        if (sid == null || !sid.matches("(SM|MM)[0-9a-f]{32}")) throw new SmsGateway.UnknownOutcome("Twilio answered " + status + ".");
        return sid;
    }

    /// One top-level field of Twilio's JSON answer as text, or null when the answer is not JSON.
    private static String field(byte[] answer, String name) {
        try {
            var value = JSON.readTree(answer).path(name);
            return value.isValueNode() ? value.asText() : null;
        } catch (IOException | RuntimeException notJson) {
            return null;
        }
    }

    private static boolean blank(String value) { return value == null || value.isBlank(); }
    private static String encode(String value) { return URLEncoder.encode(value, StandardCharsets.UTF_8); }

    @Override public String toString() { return "TwilioSmsGateway[redacted]"; }
}
