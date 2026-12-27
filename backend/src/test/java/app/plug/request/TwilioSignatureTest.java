package app.plug.request;

import app.plug.supply.sms.SmsWebhookService;
import app.plug.supply.sms.TwilioWebhookController;

import static org.assertj.core.api.Assertions.assertThat;
import static org.junit.jupiter.api.Assertions.assertThrows;

import app.plug.foundation.ApiException;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.support.DefaultListableBeanFactory;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.mock.web.MockHttpServletRequest;

/// P3.S3 TwilioWebhookController without a database: a server with no auth token or no public URL
/// configured accepts no signature at all, and signature failures stop being logged past 30 a minute
/// from one address while still answering 403 and counting webhook.signature_invalid.
@ExtendWith(OutputCaptureExtension.class)
class TwilioSignatureTest {
    static final String TOKEN = "twilio-test-auth-token-not-real";
    static final String ACCOUNT = "AC" + "1".repeat(32);
    static final String BASE = "https://hooks.plug-test.example";

    final DefaultListableBeanFactory beans = new DefaultListableBeanFactory();
    final SimpleMeterRegistry registry = new SimpleMeterRegistry();

    TwilioWebhookController controller(String base, String token) {
        beans.registerSingleton("registry", registry);
        return new TwilioWebhookController(beans.getBeanProvider(SmsWebhookService.class), beans.getBeanProvider(MeterRegistry.class),
                base, token, ACCOUNT, "+15005550006");
    }

    static MockHttpServletRequest signedStatus(String token) {
        var form = Map.of("MessageSid", "SM" + "a".repeat(32), "AccountSid", ACCOUNT, "MessageStatus", "delivered");
        var request = new MockHttpServletRequest("POST", TwilioWebhookController.STATUS);
        request.setContentType("application/x-www-form-urlencoded");
        request.setContent(("MessageSid=" + form.get("MessageSid") + "&AccountSid=" + ACCOUNT + "&MessageStatus=delivered")
                .getBytes(StandardCharsets.UTF_8));
        request.addHeader("X-Twilio-Signature", TwilioWebhookBase.sign(token, BASE + TwilioWebhookController.STATUS, form));
        request.setRemoteAddr("203.0.113.9");
        return request;
    }

    @Test void aCorrectlySignedRequestIs204() throws Exception {
        assertThat(controller(BASE, TOKEN).status(signedStatus(TOKEN)).getStatusCode().value()).isEqualTo(204);
    }

    @Test void withNoAuthTokenConfiguredEvenARequestSignedWithAnEmptyTokenIs403() {
        var error = assertThrows(ApiException.class, () -> controller(BASE, "").status(signedStatus(TOKEN)));
        assertThat(error.code()).isEqualTo("forbidden");
    }

    @Test void withNoPublicWebhookUrlConfiguredAnyRequestIs403() {
        var error = assertThrows(ApiException.class, () -> controller("", TOKEN).status(signedStatus(TOKEN)));
        assertThat(error.code()).isEqualTo("forbidden");
    }

    @Test void pastThirtyFailuresAMinuteFromOneAddressTheAnswerIsStill403ButNothingMoreIsLogged(CapturedOutput output) {
        var webhook = controller(BASE, TOKEN);
        for (int n = 0; n < 40; n++) assertThrows(ApiException.class, () -> webhook.status(signedStatus("some-other-token")));
        int logged = output.getAll().split("webhook_signature_invalid", -1).length - 1;
        assertThat(logged).isEqualTo(30);
        assertThat(registry.counter("webhook.signature_invalid").count()).isEqualTo(40);
    }

    /// Twilio's own published example (docs, "Validating requests"), through the production signer.
    @Test void theSignerReproducesTwilioDocumentedExample() {
        var params = java.util.List.<Map.Entry<String, String>>of(Map.entry("Digits", "1234"), Map.entry("To", "+18005551212"),
                Map.entry("From", "+14158675310"), Map.entry("Caller", "+14158675310"), Map.entry("CallSid", "CA1234567890ABCDE"));
        byte[] signature = TwilioWebhookController.sign("12345".getBytes(StandardCharsets.UTF_8),
                "https://example.com/myapp.php?foo=1&bar=2", params);
        assertThat(new String(signature, StandardCharsets.UTF_8)).isEqualTo("L/OH5YylLD5NRKLltdqwSvS0BnU=");
    }
}
