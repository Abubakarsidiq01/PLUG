package app.plug.reputation;

import app.plug.reputation.ReputationV2;

import static app.plug.reputation.ReputationV2.Badge;
import static app.plug.reputation.ReputationV2.Evidence;
import static app.plug.reputation.ReputationV2.Rating;
import static app.plug.reputation.ReputationV2.evaluate;
import static app.plug.reputation.ReputationV2.score;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

class ReputationV2Test {
    private static final Instant NOW = Instant.parse("2026-12-13T00:00:00Z");
    private static final Badge NONE = new Badge(false, null);

    private Evidence jobs(int count) {
        return new Evidence(count, count, List.of(), null, null, null);
    }

    @Test void profileNeverCopiesAnOverallScoreIntoANewSkill() {
        var skills = Map.of("hair_care", jobs(4), "braids", jobs(5));
        var profile = ReputationV2.profile(jobs(10), skills, NONE, NOW);
        assertEquals("v2", profile.version());
        assertEquals("too_new", profile.skills().get("hair_care").state());
        assertTrue(profile.skills().get("hair_care").value() == null);
        assertEquals(100, profile.skills().get("braids").value());
        assertThrows(IllegalArgumentException.class, () -> ReputationV2.profile(jobs(4), skills, NONE, NOW));
        assertThrows(IllegalArgumentException.class,
                () -> ReputationV2.profile(jobs(25), skills, new Badge(true, NOW), NOW));
    }

    @Test void newIsNotZeroAndSkillsRequireTheirOwnHistory() {
        assertTrue(score(jobs(2), false, NOW).isEmpty());
        assertEquals(100, score(jobs(3), false, NOW).orElseThrow());
        assertTrue(score(jobs(4), true, NOW).isEmpty());
        assertEquals(100, score(jobs(5), true, NOW).orElseThrow());
    }

    @Test void recencyHistoryAndMissingEvidenceAreWeighted() {
        var ratings = List.of(new Rating(100, NOW, true),
                new Rating(0, NOW.minus(Duration.ofDays(90)), true), new Rating(0, NOW, false));
        var evidence = new Evidence(5, 10, ratings, 100.0, 0.0, 100.0);
        assertEquals(57.5, score(evidence, false, NOW).orElseThrow(), 1e-9);
        assertEquals(50, score(new Evidence(5, 10, ratings, null, null, null), true, NOW).orElseThrow());
        assertThrows(IllegalArgumentException.class, () -> score(evidence, false, NOW.minusSeconds(1)));
        assertThrows(IllegalArgumentException.class, () -> new Evidence(1, 1, ratings, null, null, null));
    }

    @Test void badgeRequiresContinuousEligibilityAndRestartsAfterAnIncident() {
        var start = evaluate(NONE, NOW, jobs(25), 15, true, null);
        var end = NOW.plus(Duration.ofDays(60));
        assertFalse(evaluate(start, end.minusSeconds(1), jobs(25), 15, true, null).verified());
        var earned = evaluate(start, end, jobs(25), 15, true, null);
        assertTrue(earned.verified());
        assertEquals(NONE, evaluate(earned, end, jobs(25), 15, true, end));
        assertEquals(NONE, evaluate(start, end, jobs(25), 14, true, null));
        assertEquals(NONE, evaluate(start, end, jobs(25), 15, false, null));
        assertEquals(NONE, evaluate(start, end, jobs(24), 15, true, null));
        var clean = end.plus(Duration.ofDays(90));
        var restarted = evaluate(earned, clean, jobs(25), 15, true, end);
        assertEquals(new Badge(false, clean), restarted);
        assertTrue(evaluate(restarted, clean.plus(Duration.ofDays(60)), jobs(25), 15, true, end).verified());
    }

    @Test void roundedValuesCannotEarnOrPreserveABadge() {
        var since = NOW.minus(Duration.ofDays(60));
        var belowGrant = new Evidence(919, 1000, List.of(), null, null, null);
        var belowRemoval = new Evidence(849, 1000, List.of(), null, null, null);
        var earned = new Badge(true, since);
        assertEquals(NONE, evaluate(new Badge(false, since), NOW, belowGrant, 15, true, null));
        assertEquals(earned, evaluate(earned, NOW, belowGrant, 15, true, null));
        assertEquals(NONE, evaluate(earned, NOW, belowRemoval, 15, true, null));
    }
}
