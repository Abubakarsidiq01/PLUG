package app.plug.request;

import static app.plug.request.LiveCheckPolicy.Report;
import static app.plug.request.LiveCheckPolicy.Source;
import static app.plug.request.LiveCheckPolicy.Topic;
import static app.plug.request.LiveCheckPolicy.resolve;
import static app.plug.request.LiveCheckPolicy.retryAfterSeconds;
import static org.assertj.core.api.Assertions.assertThat;

import java.time.Instant;
import java.util.List;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;

class LiveCheckPolicyTest {
    static final Instant NOW = Instant.parse("2026-12-13T12:30:00Z");
    static final String PLACE = "plc_demo";

    @Test
    void ordinaryPublicQuestionsAndHomeServicesStayAvailable() {
        var policy = new RestrictedIntentPolicy();
        for (String text : List.of("Can someone clean my house?", "Is there someone to clean my apartment?",
                "Is parking at Market Square easy?", "How busy is the library?", "Is the cafe at Market Square open?",
                "Is it open right now at Market Square?", "How long is the line at the post office?")) {
            assertThat(policy.refusal(text)).as(text).isEmpty();
        }
    }

    @Test
    void fourAcrossClockHoursThenWaitUntilOldestAgesOut() {
        var starts = List.of(NOW.minusSeconds(300), NOW.minusSeconds(3500), NOW, NOW.minusSeconds(800));
        for (int n = 0; n < 4; n++) assertThat(retryAfterSeconds(NOW, starts.subList(0, n))).isZero();
        assertThat(retryAfterSeconds(NOW, starts)).isEqualTo(100);
        assertThat(retryAfterSeconds(NOW.plusSeconds(100).minusNanos(1), starts)).isOne();
        assertThat(retryAfterSeconds(NOW.plusSeconds(100), starts)).isZero();
    }

    @ParameterizedTest
    @EnumSource(Topic.class)
    void everyOptionAgesAtExactBoundaries(Topic topic) {
        for (String option : topic.values.keySet()) {
            var reports = List.of(new Report(PLACE, topic, option, "AB", NOW, NOW.plusSeconds(7200)));
            var fresh = resolve(PLACE, topic, NOW, reports).orElseThrow();
            assertThat(fresh.truthLabel()).isEqualTo("confirmed");
            assertThat(fresh.expiresAt()).isEqualTo(NOW.plusSeconds(120));
            var recent = resolve(PLACE, topic, fresh.expiresAt(), reports).orElseThrow();
            assertThat(recent.truthLabel()).isEqualTo("recent");
            assertThat(recent.expiresAt()).isEqualTo(NOW.plusSeconds(600));
            var estimate = resolve(PLACE, topic, recent.expiresAt(), reports).orElseThrow();
            assertThat(estimate.truthLabel()).isEqualTo("estimated");
            assertThat(estimate.expiresAt()).isEqualTo(NOW.plusSeconds(topic == Topic.open ? 1800 : 900));
            assertThat(resolve(PLACE, topic, estimate.expiresAt(), reports)).isEmpty();
        }
    }

    @Test
    void conflictsExpireAndUnrelatedEvidenceCannotContribute() {
        var end = NOW.plusSeconds(900);
        var reports = List.of(new Report(PLACE, Topic.line, "6-10", "AB", NOW, end),
                new Report(PLACE, Topic.line, "none", "CD", NOW, NOW.plusSeconds(1)),
                new Report(PLACE, Topic.line, "skip", "EF", NOW, end),
                new Report(PLACE, Topic.open, "closed", "GH", NOW, end),
                new Report("plc_elsewhere", Topic.line, "none", "IJ", NOW, end),
                new Report(PLACE, Topic.line, "none", "KL", NOW.plusSeconds(60), end));
        assertThat(resolve(PLACE, Topic.line, NOW, reports)).isEmpty();
        var answer = resolve(PLACE, Topic.line, NOW.plusSeconds(1), reports).orElseThrow();
        assertThat(answer.value()).isEqualTo("6–10 min");
        assertThat(answer.sources()).containsExactly(new Source("AB", NOW));
    }
}
