package app.plug.supply.sms;

import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.sql.Timestamp;
import org.springframework.jdbc.core.JdbcTemplate;

/// plug.sms.dead_lettered and plug.sms.oldest_pending_seconds, read from sms_outbox on each scrape.
/// shortcut: one indexed count and one indexed min per scrape, uncached; cache if scrapes get frequent or the table large.
class SmsQueueGauges {
    SmsQueueGauges(MeterRegistry meters, JdbcTemplate jdbc, Clock clock) {
        Gauge.builder("plug.sms.dead_lettered", () -> {
            try { return jdbc.queryForObject("SELECT count(*) FROM sms_outbox WHERE status='dead_lettered'", Long.class); }
            catch (RuntimeException failure) { return Double.NaN; }
        }).register(meters);
        Gauge.builder("plug.sms.oldest_pending_seconds", () -> {
            try {
                Timestamp oldest = jdbc.queryForObject("SELECT min(created_at) FROM sms_outbox WHERE status='queued'", Timestamp.class);
                return oldest == null ? 0 : Math.max(0, Duration.between(oldest.toInstant(), Instant.now(clock)).toSeconds());
            } catch (RuntimeException failure) { return Double.NaN; }
        }).register(meters);
    }
}
