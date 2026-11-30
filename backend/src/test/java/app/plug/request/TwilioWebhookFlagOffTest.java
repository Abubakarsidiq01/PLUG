package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.test.context.ActiveProfiles;

/// P3.S3 with plug.supplier-messaging.enabled=false: the webhook routes stay mounted (no 404), the
/// signature is still checked first, and a correctly signed request is 200 empty TwiML / 204 and changes nothing.
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=false",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real",
        "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006",
        "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
class TwilioWebhookFlagOffTest extends TwilioWebhookBase {

    @Test void withTheFlagOffASignedInboundStopIs200IgnoredAndStoresNothing() throws Exception {
        String phone = track(newPhone());
        int logs = logRows();
        String sid = newSid();
        emptyTwiml(signed(INBOUND, inboundForm(sid, phone, "STOP")));
        assertThat(suppression(phone)).isEmpty();
        assertThat(claims(sid)).isZero();
        assertThat(logRows()).isEqualTo(logs);
    }

    @Test void withTheFlagOffASignedStatusCallbackIs204AndAnUnsignedOneIsStill403() throws Exception {
        statusCallback(newSid(), "delivered", null).andExpect(status().isNoContent());
        forbidden(post(STATUS, statusForm(newSid(), "delivered", null), null, null));
    }
}
