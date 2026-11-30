package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.test.context.ActiveProfiles;

/// P3.S3 Twilio status callback (contract 0.7.7 twilioStatusCallback). Statuses only move forward;
/// carrier error codes 21610, 30004, 30005 and 30006 suppress the number at once, like STOP.
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real",
        "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006",
        "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
class TwilioStatusTest extends TwilioWebhookBase {

    String rowStatus(String id) { return jdbc.queryForObject("SELECT status FROM sms_outbox WHERE id=?", String.class, id); }

    @Test void anUnsignedOrWronglySignedStatusCallbackIs403AndChangesNothing() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        String row = queueRow(s, "optin_confirm", "queued", sid);
        forbidden(post(STATUS, statusForm(sid, "delivered", null), null, null));
        var form = statusForm(sid, "delivered", null);
        forbidden(post(STATUS, form, sign("some-other-token", BASE + STATUS, form), null));
        assertThat(rowStatus(row)).isEqualTo("queued");
    }

    @Test void statusMovesForwardFromQueuedToSentToDelivered() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        String row = queueRow(s, "optin_confirm", "queued", sid);
        statusCallback(sid, "sent", null).andExpect(status().isNoContent());
        assertThat(rowStatus(row)).isEqualTo("sent");
        statusCallback(sid, "delivered", null).andExpect(status().isNoContent());
        assertThat(rowStatus(row)).isEqualTo("delivered");
    }

    @Test void anOlderStatusAfterDeliveredIsIgnoredWith204() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        String row = queueRow(s, "optin_confirm", "delivered", sid);
        statusCallback(sid, "sent", null).andExpect(status().isNoContent());
        statusCallback(sid, "queued", null).andExpect(status().isNoContent());
        assertThat(rowStatus(row)).isEqualTo("delivered");
    }

    @Test void aRepeatedStatusIsIgnoredAndLeavesUpdatedAtAlone() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        String row = queueRow(s, "optin_confirm", "queued", sid);
        statusCallback(sid, "sent", null).andExpect(status().isNoContent());
        Object updated = jdbc.queryForObject("SELECT updated_at FROM sms_outbox WHERE id=?", Object.class, row);
        statusCallback(sid, "sent", null).andExpect(status().isNoContent());
        assertThat(rowStatus(row)).isEqualTo("sent");
        assertThat(jdbc.queryForObject("SELECT updated_at FROM sms_outbox WHERE id=?", Object.class, row)).isEqualTo(updated);
    }

    @Test void statusValuesPlugDoesNotTrackAreIgnoredWith204() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        String row = queueRow(s, "optin_confirm", "queued", sid);
        for (String ignored : new String[] {"accepted", "scheduled", "sending", "canceled", "read", "receiving", "received"}) {
            statusCallback(sid, ignored, null).andExpect(status().isNoContent());
            assertThat(rowStatus(row)).as(ignored).isEqualTo("queued");
        }
    }

    @Test void aCarrierErrorCodeSuppressesTheNumberLikeStopAndQueuesNoStopConfirm() throws Exception {
        for (String code : new String[] {"21610", "30004", "30005", "30006"}) {
            Sup s = seed("granted");
            String sid = newSid();
            String sent = queueRow(s, "optin_confirm", "sent", sid);
            String waiting = queueRow(s, "help", "queued", null);
            statusCallback(sid, "undelivered", code).andExpect(status().isNoContent());
            assertThat(consent(s)).as(code).isEqualTo("revoked");
            assertThat(lastEvent(s)).as(code).containsEntry("state", "revoked").containsEntry("source", "carrier");
            var rows = suppression(s.phone());
            assertThat(rows).as(code).hasSize(1);
            assertThat(rows.getFirst()).containsEntry("source", "carrier").containsEntry("state", "revoked");
            assertThat(rowStatus(waiting)).as(code).isEqualTo("suppressed");
            assertThat(rowStatus(sent)).as(code).isEqualTo("undelivered");
            assertThat(jdbc.queryForObject("SELECT error_code FROM sms_outbox WHERE id=?", String.class, sent)).isEqualTo(code);
            assertThat(outbox(s, "stop_confirm", "queued")).as(code).isZero();
        }
    }

    @Test void anOrdinaryErrorCodeDoesNotSuppressTheNumber() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        queueRow(s, "optin_confirm", "sent", sid);
        statusCallback(sid, "failed", "30008").andExpect(status().isNoContent());
        assertThat(consent(s)).isEqualTo("granted");
        assertThat(suppression(s.phone())).isEmpty();
    }

    @Test void anUnknownMessageSidIs204AndChangesNothing() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        String row = queueRow(s, "optin_confirm", "queued", sid);
        statusCallback(newSid(), "delivered", "21610").andExpect(status().isNoContent());
        assertThat(rowStatus(row)).isEqualTo("queued");
        assertThat(consent(s)).isEqualTo("granted");
    }

    @Test void aCarrierCodeAfterStopKeepsTheFirstSourceAndTimeOfTheSuppression() throws Exception {
        Sup s = seed("granted");
        String sid = newSid();
        queueRow(s, "optin_confirm", "sent", sid);
        emptyTwiml(inbound(s.phone(), "STOP"));
        Object since = suppression(s.phone()).getFirst().get("since");
        statusCallback(sid, "undelivered", "21610").andExpect(status().isNoContent());
        var row = suppression(s.phone()).getFirst();
        assertThat(row).containsEntry("source", "sms_keyword").containsEntry("state", "revoked");
        assertThat(row.get("since")).isEqualTo(since);
    }
}
