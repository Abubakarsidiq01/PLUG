package app.plug.foundation;

import static org.assertj.core.api.Assertions.assertThat;

import io.micrometer.core.instrument.MeterRegistry;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.actuate.observability.AutoConfigureObservability;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;

@Tag("database")
@SpringBootTest
@ActiveProfiles("db")
@AutoConfigureObservability
class PoolMetricsTest {
    @Test void poolAcquisitionIsMeasured(@Autowired MeterRegistry meters, @Autowired JdbcTemplate jdbc) {
        jdbc.queryForObject("select 1", Integer.class);
        assertThat(meters.get("hikaricp.connections.acquire").timer().count()).isPositive();
        assertThat(meters.get("hikaricp.connections.pending").gauge().value()).isNotNegative();
        assertThat(meters.get("hikaricp.connections.timeout").counter().count()).isNotNegative();
    }
}
