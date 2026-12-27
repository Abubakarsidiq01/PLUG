package app.plug.supply.sms;

import app.plug.supply.sms.SimulatorSmsGateway;
import app.plug.supply.sms.SmsGateway;
import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;

/// P3.S3 SimulatorSmsGateway (delivery=simulator): no network; it returns an SM plus 32 hex sid and records
/// the send in sms_simulator_outbox by phone hash only, never the plain number or the body.
/// Needs the database, so it is not part of the no-database SmsGatewayTest. Table sms_simulator_outbox(sid, phone_hash, ...) is assumed.
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production", "plug.sms.from-number=+15005550006"})
@ActiveProfiles("db")
class SmsGatewaySimulatorTest {
    @Autowired SmsGateway gateway;
    @Autowired JdbcTemplate jdbc;
    @Autowired SupplierPhones phones;
    private String sid;

    @AfterEach void clean() { if (sid != null) jdbc.update("DELETE FROM sms_simulator_outbox WHERE sid=?", sid); }

    @Test void theSimulatorReturnsAnSmSidAndRecordsTheSendByPhoneHashWithoutThePlainNumberOrBody() {
        String phone = "+12125550177", body = "Zephyrwick ledger crimson";
        sid = gateway.send(phone, body, "https://hooks.plug-test.example/v1/webhooks/twilio/status");
        assertThat(gateway).isInstanceOf(SimulatorSmsGateway.class);
        assertThat(sid).matches("^SM[0-9a-f]{32}$");
        assertThat(jdbc.queryForObject("SELECT phone_hash FROM sms_simulator_outbox WHERE sid=?", String.class, sid)).isEqualTo(phones.hash(phone));
        String row = jdbc.queryForObject("SELECT t::text FROM sms_simulator_outbox t WHERE sid=?", String.class, sid);
        assertThat(row).doesNotContain(phone).doesNotContain(phone.substring(1)).doesNotContain(phone.substring(2)).doesNotContain("Zephyrwick");
    }
}
