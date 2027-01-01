package app.plug.foundation;

import com.zaxxer.hikari.HikariDataSource;
import jakarta.annotation.PreDestroy;
import javax.sql.DataSource;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.jdbc.DataSourceUnwrapper;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

// Points every FixedWindowLimiter at the database when there is one, and drops long-dead rows.
@Component
class SharedLimiterConfiguration {
    private final JdbcTemplate jdbc;
    private final HikariDataSource counters;

    SharedLimiterConfiguration(ObjectProvider<DataSource> dataSource, ObjectProvider<JdbcTemplate> jdbc) {
        this.counters = ownPool(dataSource.getIfAvailable());
        FixedWindowLimiter.useDatabase(counters != null ? counters : dataSource.getIfAvailable());
        this.jdbc = jdbc.getIfAvailable();
    }

    // Counting needs its own connection, and many callers count inside a transaction. Taken from the
    // main pool, ten such callers would hold every connection while each waits for an eleventh.
    // Connects on first use.
    private static HikariDataSource ownPool(DataSource main) {
        HikariDataSource source = main == null ? null : DataSourceUnwrapper.unwrap(main, HikariDataSource.class);
        if (source == null) return null;
        HikariDataSource own = new HikariDataSource();
        source.copyStateTo(own);
        own.setPoolName("plug-limits");
        own.setMaximumPoolSize(2);
        own.setMinimumIdle(0);
        return own;
    }

    @PreDestroy
    void close() {
        if (counters != null) counters.close();
    }

    @Scheduled(fixedDelay = 3600000, initialDelay = 60000)
    void deleteExpired() {
        if (jdbc != null) {
            jdbc.update("DELETE FROM rate_windows WHERE window_end < now() - interval '1 day'");
        }
    }
}
