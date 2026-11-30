package app.plug.request;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Base64;

/// delivery=twilio: one POST to Twilio's Messages resource with Basic auth. It refuses to exist
/// without an account, a token, a sender (number or Messaging Service), the SMS terms URL and a
/// support contact (owner: unconfirmed terms or support block real sending). No retry here: a
/// timeout may mean Twilio accepted the text (P3.S9 owns retries). Nothing is logged.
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
        var request = HttpRequest.newBuilder(endpoint).timeout(Duration.ofSeconds(10)).header("Authorization", authorization)
                .header("Content-Type", "application/x-www-form-urlencoded").POST(HttpRequest.BodyPublishers.ofString(form)).build();
        try {
            var response = client.send(request, HttpResponse.BodyHandlers.ofInputStream());
            String sid;
            // At most 64 KiB of the answer is read; the rest is dropped with the stream.
            try (var in = response.body()) {
                byte[] answer = in.readNBytes(65_536);
                sid = response.statusCode() == 201 ? JSON.readTree(answer).path("sid").asText("") : "";
            }
            if (!sid.matches("(SM|MM)[0-9a-f]{32}")) throw new IllegalStateException("Twilio did not accept the text.");
            return sid;
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("Sending the text was interrupted.");
        } catch (IOException failed) {
            throw new IllegalStateException("Twilio could not be reached.");
        }
    }

    private static boolean blank(String value) { return value == null || value.isBlank(); }
    private static String encode(String value) { return URLEncoder.encode(value, StandardCharsets.UTF_8); }

    @Override public String toString() { return "TwilioSmsGateway[redacted]"; }
}
