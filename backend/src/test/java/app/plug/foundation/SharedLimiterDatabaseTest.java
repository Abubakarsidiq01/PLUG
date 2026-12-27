package app.plug.foundation;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import java.time.Duration;
import java.util.UUID;
import javax.sql.DataSource;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;

@Tag("database")
@SpringBootTest
@ActiveProfiles("db")
class SharedLimiterDatabaseTest {
    @Autowired DataSource dataSource;
    @Autowired HikariDataSource hikari;
    @Autowired JdbcTemplate jdbc;

    @Test
    void twoLimitersOnSeparatePoolsShareOneLimitAndStoreOnlyHashes() throws Exception {
        var config = new HikariConfig();
        config.setJdbcUrl(hikari.getJdbcUrl());
        config.setUsername(hikari.getUsername());
        config.setPassword(hikari.getPassword());
        config.setMaximumPoolSize(1);
        String key = "otp:+15555550123:" + UUID.randomUUID();
        try (var otherPool = new HikariDataSource(config)) {
            var first = new FixedWindowLimiter(dataSource);
            var second = new FixedWindowLimiter(otherPool);
            Duration window = Duration.ofSeconds(30);
            assertTrue(first.tryConsume(key, 2, window));
            assertTrue(second.tryConsume(key, 2, window));
            assertFalse(first.tryConsume(key, 2, window));
            assertFalse(second.tryConsume(key, 2, window));
            assertTrue(second.secondsUntilReset(key, window) <= 30);
            assertEquals(0, jdbc.queryForObject(
                    "SELECT count(*) FROM rate_windows WHERE key_hash LIKE '%+1555%'", Integer.class));
            second.forget(key);
            assertTrue(first.tryConsume(key, 2, window));
        }
    }

    @Test
    void anExpiredWindowStartsOver() throws Exception {
        var limiter = new FixedWindowLimiter(dataSource);
        String key = "expire:" + UUID.randomUUID();
        Duration window = Duration.ofMillis(300);
        assertTrue(limiter.tryConsume(key, 1, window));
        assertFalse(limiter.tryConsume(key, 1, window));
        Thread.sleep(400);
        assertTrue(limiter.tryConsume(key, 1, window));
    }
}
