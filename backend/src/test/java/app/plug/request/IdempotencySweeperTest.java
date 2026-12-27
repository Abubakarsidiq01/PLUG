package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import java.sql.Timestamp;
import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;
import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;

class IdempotencySweeperTest {
    private static final Instant NOW = Instant.parse("2026-12-27T12:00:00Z");
    private final JdbcTemplate jdbc = mock(JdbcTemplate.class);
    private final RequestClock clock = new RequestClock(Clock.fixed(NOW, ZoneOffset.UTC));

    @Test
    void deletesInBatchesPastTtlAndStopsOnShortBatch() {
        when(jdbc.update(anyString(), any(), anyInt())).thenReturn(2, 2, 1);
        assertThat(new IdempotencySweeper(jdbc, clock, true, 2, 10).run()).isEqualTo(5);
        verify(jdbc, times(3)).update(anyString(), eq(Timestamp.from(NOW.minusSeconds(24 * 3600))), eq(2));
    }

    @Test
    void boundedPerRun() {
        when(jdbc.update(anyString(), any(), anyInt())).thenReturn(2);
        assertThat(new IdempotencySweeper(jdbc, clock, true, 2, 3).run()).isEqualTo(6);
        verify(jdbc, times(3)).update(anyString(), any(), anyInt());
    }

    @Test
    void disabledIssuesNoSql() {
        new IdempotencySweeper(jdbc, clock, false, 2, 3).sweep();
        verify(jdbc, never()).update(anyString(), any(), anyInt());
    }

    private static <T> T any() { return org.mockito.ArgumentMatchers.any(); }
}
