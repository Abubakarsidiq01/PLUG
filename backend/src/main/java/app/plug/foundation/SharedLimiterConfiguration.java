package app.plug.foundation;

import javax.sql.DataSource;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

// Points every FixedWindowLimiter at the database when there is one, and drops long-dead rows.
@Component
class SharedLimiterConfiguration {
    private final JdbcTemplate jdbc;

    SharedLimiterConfiguration(ObjectProvider<DataSource> dataSource, ObjectProvider<JdbcTemplate> jdbc) {
        FixedWindowLimiter.useDatabase(dataSource.getIfAvailable());
        this.jdbc = jdbc.getIfAvailable();
    }

    @Scheduled(fixedDelay = 3600000, initialDelay = 60000)
    void deleteExpired() {
        if (jdbc != null) {
            jdbc.update("DELETE FROM rate_windows WHERE window_end < now() - interval '1 day'");
        }
    }
}
