package app.plug.supply.sms;

import java.sql.Timestamp;
import java.time.Clock;
import java.util.UUID;
import org.springframework.jdbc.core.JdbcTemplate;

/// delivery=simulator: nothing leaves the machine. Each send gets a Twilio-shaped sid and one row in
/// sms_simulator_outbox holding the phone hash only, never the number or the body. tools/sms-sim.mjs
/// then plays Twilio's status callbacks and replies against the webhooks.
public final class SimulatorSmsGateway implements SmsGateway {
    private final JdbcTemplate jdbc;
    private final SupplierPhones phones;
    private final Clock clock;

    public SimulatorSmsGateway(JdbcTemplate jdbc, SupplierPhones phones, Clock clock) {
        this.jdbc = jdbc;
        this.phones = phones;
        this.clock = clock;
    }

    @Override public String send(String to, String body, String statusCallbackUrl) {
        String sid = "SM" + UUID.randomUUID().toString().replace("-", "");
        jdbc.update("INSERT INTO sms_simulator_outbox(sid,phone_hash,created_at) VALUES(?,?,?)", sid, phones.hash(to),
                Timestamp.from(clock.instant()));
        return sid;
    }

    @Override public String toString() { return "SimulatorSmsGateway"; }
}
