package app.plug.supply.sms;

import app.plug.supply.sms.SmsGateway;
import app.plug.supply.sms.SupplierConfiguration;
import app.plug.supply.sms.TwilioSmsGateway;

import static org.assertj.core.api.Assertions.assertThat;
import static org.junit.jupiter.api.Assertions.assertThrows;

import com.sun.net.httpserver.HttpServer;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/// P3.S3 TwilioSmsGateway (no database): it refuses to exist without credentials and confirmed terms,
/// and with all set it POSTs To, Body and StatusCallback with Basic auth to a configurable base URL.
/// The constructor shape is assumed: (baseUrl, accountSid, authToken, fromNumber, messagingServiceSid, termsUrl, supportContact).
class SmsGatewayTest {
    static final String ACCOUNT = "AC" + "1".repeat(32);
    static final String TOKEN = "twilio-test-auth-token-not-real";
    static final String SID = "SM" + "a".repeat(32);
    private HttpServer server;
    private final AtomicReference<String> auth = new AtomicReference<>();
    private final AtomicReference<String> path = new AtomicReference<>();
    private final AtomicReference<String> form = new AtomicReference<>();
    /// P3.S9: what the stub answers, and how long it waits first.
    private volatile int status = 201;
    private volatile String reply = "{\"sid\":\"" + SID + "\",\"status\":\"queued\"}";
    private volatile long delayMs = 0;

    @BeforeEach void stub() throws Exception {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", exchange -> {
            auth.set(exchange.getRequestHeaders().getFirst("Authorization"));
            path.set(exchange.getRequestURI().getPath());
            form.set(new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8));
            if (delayMs > 0) { try { Thread.sleep(delayMs); } catch (InterruptedException e) { Thread.currentThread().interrupt(); } }
            byte[] answer = reply.getBytes(StandardCharsets.UTF_8);
            exchange.getResponseHeaders().add("Content-Type", "application/json");
            exchange.sendResponseHeaders(status, answer.length);
            exchange.getResponseBody().write(answer);
            exchange.close();
        });
        server.start();
    }
    @AfterEach void stop() { server.stop(0); }

    String base() { return "http://127.0.0.1:" + server.getAddress().getPort(); }

    @Test void itRefusesToConstructWithoutAnAccountSidAuthTokenSenderTermsUrlOrSupportContact() {
        String terms = "https://plug.example/terms", support = "support@plug.example";
        assertThrows(RuntimeException.class, () -> new TwilioSmsGateway(base(), "", TOKEN, "+15005550006", "", terms, support));
        assertThrows(RuntimeException.class, () -> new TwilioSmsGateway(base(), ACCOUNT, "", "+15005550006", "", terms, support));
        assertThrows(RuntimeException.class, () -> new TwilioSmsGateway(base(), ACCOUNT, TOKEN, "", "", terms, support));
        assertThrows(RuntimeException.class, () -> new TwilioSmsGateway(base(), ACCOUNT, TOKEN, "+15005550006", "", "", support));
        assertThrows(RuntimeException.class, () -> new TwilioSmsGateway(base(), ACCOUNT, TOKEN, "+15005550006", "", terms, ""));
    }

    @Test void withEverythingSetItPostsToAndBodyAndStatusCallbackWithBasicAuthAndReturnsTheProviderSid() {
        var gateway = new TwilioSmsGateway(base(), ACCOUNT, TOKEN, "+15005550006", "", "https://plug.example/terms", "support@plug.example");
        String sid = gateway.send("+15005550123", "Reply STOP to opt out.", "https://hooks.plug-test.example/v1/webhooks/twilio/status");
        assertThat(sid).isEqualTo(SID);
        assertThat(path.get()).contains(ACCOUNT).endsWith("/Messages.json");
        String expected = java.util.Base64.getEncoder().encodeToString((ACCOUNT + ":" + TOKEN).getBytes(StandardCharsets.UTF_8));
        assertThat(auth.get()).isEqualTo("Basic " + expected);
        assertThat(form.get()).contains("To=%2B15005550123").contains("Body=").contains("StatusCallback=https%3A%2F%2Fhooks.plug-test.example%2Fv1%2Fwebhooks%2Ftwilio%2Fstatus");
    }

    TwilioSmsGateway gateway(String base) {
        return new TwilioSmsGateway(base, ACCOUNT, TOKEN, "+15005550006", "", "https://plug.example/terms", "support@plug.example");
    }
    RuntimeException sendFails(TwilioSmsGateway gateway) {
        return assertThrows(RuntimeException.class, () -> gateway.send("+15005550123", "Reply STOP to opt out.", "https://hooks.plug-test.example/s"));
    }

    @Test void aRefusedConnectionAndHttp429AreTransientSoTheWorkerMayRetry() throws Exception {
        int closed;
        try (var socket = new java.net.ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1"))) { closed = socket.getLocalPort(); }
        assertThat(sendFails(gateway("http://127.0.0.1:" + closed))).isInstanceOf(SmsGateway.TransientFailure.class);
        status = 429;
        reply = "{\"code\":20429,\"message\":\"Too Many Requests\"}";
        assertThat(sendFails(gateway(base()))).isInstanceOf(SmsGateway.TransientFailure.class);
    }

    @Test void aServerErrorAfterTheRequestWentOutIsAnUnknownOutcomeNeverATransientOne() {
        status = 503;
        reply = "{\"code\":20500}";
        assertThat(sendFails(gateway(base()))).isInstanceOf(SmsGateway.UnknownOutcome.class);
        status = 201;
        reply = "{\"status\":\"queued\"}";
        assertThat(sendFails(gateway(base()))).as("accepted without a sid").isInstanceOf(SmsGateway.UnknownOutcome.class);
    }

    @Test void anAnswerSlowerThanTheFiveSecondRequestTimeoutIsAnUnknownOutcome() {
        delayMs = 6_000;
        assertThat(sendFails(gateway(base()))).isInstanceOf(SmsGateway.UnknownOutcome.class);
    }

    @Test void anotherClientErrorIsPermanentWithTwilioErrorCodeAndNoProviderText() {
        status = 400;
        reply = "{\"code\":21211,\"message\":\"The 'To' number +15005550123 is not a valid phone number.\"}";
        var failure = sendFails(gateway(base()));
        assertThat(failure).isInstanceOf(SmsGateway.PermanentFailure.class);
        assertThat(((SmsGateway.PermanentFailure) failure).getErrorCode()).isEqualTo("21211");
        assertThat(failure.getMessage()).doesNotContain("+15005550123");
        reply = "not json";
        assertThat(((SmsGateway.PermanentFailure) sendFails(gateway(base()))).getErrorCode()).isNull();
    }

    @Test void supplierMessagingThatDeliversRefusesToStartWithoutASenderNumberButDeliveryOffNeedsNone() {
        assertThrows(RuntimeException.class, () -> SupplierConfiguration.requireSender("simulator", ""));
        assertThrows(RuntimeException.class, () -> SupplierConfiguration.requireSender("twilio", " "));
        SupplierConfiguration.requireSender("off", "");
        SupplierConfiguration.requireSender("simulator", "+15005550006");
    }
}
