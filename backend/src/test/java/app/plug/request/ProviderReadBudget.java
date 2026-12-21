package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;

import ch.qos.logback.classic.Level;
import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.read.ListAppender;
import java.util.function.Supplier;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;

final class ProviderReadBudget {
    private ProviderReadBudget() {}

    // Count prepared JDBC statements separately from the optional timing trials.
    static <T> T measure(String path, int size, int budget, Supplier<T> read) {
        Logger logger = (Logger) LoggerFactory.getLogger(JdbcTemplate.class);
        Level previous = logger.getLevel();
        boolean additive = logger.isAdditive();
        var events = new ListAppender<ILoggingEvent>();
        events.start();
        logger.addAppender(events);
        T result;
        try {
            logger.setAdditive(false);
            logger.setLevel(Level.DEBUG);
            result = read.get();
        } finally {
            logger.setLevel(previous);
            logger.setAdditive(additive);
            logger.detachAppender(events);
            events.stop();
        }
        long statements = events.list.stream()
                .filter(e -> e.getThreadName().equals(Thread.currentThread().getName()))
                .map(ILoggingEvent::getMessage)
                .filter(m -> m.startsWith("Executing prepared SQL statement") || m.startsWith("Executing SQL "))
                .count();
        assertThat(statements).as("%s SQL for %d items", path, size).isEqualTo(budget);
        if ("YES".equals(System.getenv("PLUG_PROVIDER_BENCHMARK"))) {
            read.get();
            for (int trial = 0; trial < 5; trial++) {
                long start = System.nanoTime();
                T repeated = read.get();
                long elapsed = System.nanoTime() - start;
                assertThat(repeated).isEqualTo(result);
                System.out.printf("READ_SAMPLE %s %d %d %d%n", path, size, statements, elapsed);
            }
        }
        return result;
    }
}
