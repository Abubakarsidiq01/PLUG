package app.plug.foundation;

import org.springframework.context.annotation.Profile;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

// Before limits lived in the database every test context started with empty counters. Keep that
// for database tests: each new context clears the shared table. Test sources only.
@Component
@Profile("db")
class FreshRateWindows {
    FreshRateWindows(JdbcTemplate jdbc) {
        jdbc.execute("TRUNCATE rate_windows");
    }
}
