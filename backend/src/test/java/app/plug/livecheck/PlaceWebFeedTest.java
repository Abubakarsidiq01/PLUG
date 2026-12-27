package app.plug.livecheck;

import app.plug.livecheck.PlaceWebFeed;

import static org.assertj.core.api.Assertions.assertThat;

import app.plug.livecheck.LiveCheckPolicy.Topic;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.PropertyNamingStrategies;
import java.nio.charset.StandardCharsets;
import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;
import org.junit.jupiter.api.Test;

class PlaceWebFeedTest {
    private static final Instant NOW = Instant.parse("2026-12-13T14:00:00Z");
    private final ObjectMapper mapper = new ObjectMapper().findAndRegisterModules()
            .setPropertyNamingStrategy(PropertyNamingStrategies.SNAKE_CASE);
    private final PlaceWebFeed feed = new PlaceWebFeed(mapper, Clock.fixed(NOW, ZoneOffset.UTC), "");
    private static final String SAMPLE = """
            [{"place_id":"plc_demo","topic":"busy","headline":"Usually quiet","summary":"Published pattern",
            "source_name":"Market guide","retrieved_at":"2026-12-13T14:00:00Z"}]
            """;

    @Test void readTimeExpiryAndExactScope() {
        feed.replace(SAMPLE.getBytes(StandardCharsets.UTF_8));
        var answer = feed.lookup("plc_demo", Topic.busy, NOW.plusSeconds(86399));
        assertThat(answer.truthLabel()).isEqualTo("not_verified");
        assertThat(answer.verified()).isFalse();
        assertThat(feed.lookup("plc_demo", Topic.busy, NOW.plusSeconds(86400))).isNull();
        assertThat(feed.lookup("plc_demo", Topic.busy, NOW.minusSeconds(1))).isNull();
        assertThat(feed.lookup("plc_elsewhere", Topic.busy, NOW)).isNull();
        assertThat(feed.lookup("plc_demo", Topic.line, NOW)).isNull();
    }

    @Test void malformedOrPromotedSourcesAreDropped() {
        for (String invalid : new String[]{"null", "[]", SAMPLE.replace("Market guide", " "),
                SAMPLE.replace("2026-12-13", "2026-12-14"), SAMPLE.replace("2026-12-13", "2026-12-12"),
                SAMPLE.replace("}]", ",\"verified\":true}]"), SAMPLE.replace("}]", ",\"truth_label\":\"confirmed\"}]")}) {
            feed.replace(SAMPLE.getBytes(StandardCharsets.UTF_8));
            feed.replace(invalid.getBytes(StandardCharsets.UTF_8));
            assertThat(feed.lookup("plc_demo", Topic.busy, NOW)).isNull();
        }
    }
}
