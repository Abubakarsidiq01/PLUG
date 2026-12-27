package app.plug.livecheck;

import app.plug.request.RestrictedIntentPolicy;

import static app.plug.livecheck.LiveCheckPolicy.Report;
import static app.plug.livecheck.LiveCheckPolicy.Source;
import static app.plug.livecheck.LiveCheckPolicy.Topic;
import static app.plug.livecheck.LiveCheckPolicy.resolve;
import static app.plug.livecheck.LiveCheckPolicy.retryAfterSeconds;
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

    @Test
    void supermajorityResolvesFourVsOneWhileTiesAndSmallSplitsStayUnknown() {
        var end = NOW.plusSeconds(900);
        // 4 vs 1 resolves to the 4-Scout supermajority instead of letting 1 troll wipe to Unknown.
        var fourVsOne = List.of(
                new Report(PLACE, Topic.busy, "busy", "AA", NOW, end),
                new Report(PLACE, Topic.busy, "busy", "BB", NOW, end),
                new Report(PLACE, Topic.busy, "busy", "CC", NOW, end),
                new Report(PLACE, Topic.busy, "busy", "DD", NOW, end),
                new Report(PLACE, Topic.busy, "quiet", "EE", NOW, end));
        var resolved = resolve(PLACE, Topic.busy, NOW, fourVsOne).orElseThrow();
        assertThat(resolved.value()).isEqualTo(Topic.busy.values.get("busy"));
        assertThat(resolved.sources()).hasSize(4);

        // 2 vs 1 does not reach >= 3 agreement -> stays Unknown.
        var twoVsOne = List.of(
                new Report(PLACE, Topic.busy, "busy", "AA", NOW, end),
                new Report(PLACE, Topic.busy, "busy", "BB", NOW, end),
                new Report(PLACE, Topic.busy, "quiet", "CC", NOW, end));
        assertThat(resolve(PLACE, Topic.busy, NOW, twoVsOne)).isEmpty();

        // 3 vs 2 is only 60% (< 2/3) -> stays Unknown.
        var threeVsTwo = List.of(
                new Report(PLACE, Topic.busy, "busy", "AA", NOW, end),
                new Report(PLACE, Topic.busy, "busy", "BB", NOW, end),
                new Report(PLACE, Topic.busy, "busy", "CC", NOW, end),
                new Report(PLACE, Topic.busy, "quiet", "DD", NOW, end),
                new Report(PLACE, Topic.busy, "quiet", "EE", NOW, end));
        assertThat(resolve(PLACE, Topic.busy, NOW, threeVsTwo)).isEmpty();
    }
}
