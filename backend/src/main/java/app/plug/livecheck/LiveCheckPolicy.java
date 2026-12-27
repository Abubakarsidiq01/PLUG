package app.plug.livecheck;

import java.time.Duration;
import java.time.Instant;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/** Pure rules for the local 0.8.0 contract. No delivery or database writes. */
public final class LiveCheckPolicy {
    private LiveCheckPolicy() {}

    static final int HOURLY_LIMIT = 4;

    /** Caller holds the requester lock and has already checked idempotency.
     * Supply successful starts across all topics, including stopped and closed checks. */
    static long retryAfterSeconds(Instant now, List<Instant> starts) {
        return starts.stream().filter(start -> start.isAfter(now.minusSeconds(3600)))
                .sorted(Comparator.reverseOrder()).skip(HOURLY_LIMIT - 1).findFirst()
                .map(start -> Duration.between(now, start.plusSeconds(3600)))
                .map(wait -> wait.toSeconds() + (wait.getNano() == 0 ? 0 : 1)).orElse(0L);
    }

    public enum Topic {
        busy(15, Map.of("quiet", "Quiet", "moderate", "Moderate", "busy", "Busy")),
        line(15, Map.of("none", "No wait", "1-5", "1–5 min", "6-10", "6–10 min",
                "11-15", "11–15 min", "16-30", "16–30 min", "31+", "31+ min")),
        open(30, Map.of("open", "Open", "closed", "Closed")),
        parking(15, Map.of("easy", "Easy", "limited", "Limited", "full", "Full"));

        final Duration lifetime;
        final Map<String, String> values;

        Topic(int minutes, Map<String, String> values) {
            this.lifetime = Duration.ofMinutes(minutes);
            this.values = values;
        }
    }

    record Report(String placeId, Topic topic, String option, String initials, Instant observedAt, Instant expiresAt) {
        Instant deadline() {
            Instant maximum = observedAt.plus(topic.lifetime);
            return expiresAt.isBefore(maximum) ? expiresAt : maximum;
        }
    }

    record Source(String initials, Instant answeredAt) {}
    public record Answer(String value, String summary, String truthLabel, List<Source> sources, Instant expiresAt) {}

    /** Supply only eligible, non-revoked human observations. Empty means Unknown.
     * Web information cannot enter this calculation. */
    static Optional<Answer> resolve(String placeId, Topic topic, Instant now, List<Report> reports) {
        var current = reports.stream()
                .filter(r -> placeId.equals(r.placeId()) && topic == r.topic())
                .filter(r -> !r.observedAt().isAfter(now) && r.deadline().isAfter(now))
                .filter(r -> topic.values.containsKey(r.option()) && r.initials().matches("[A-Z]{1,3}"))
                .sorted(Comparator.comparing(Report::observedAt).reversed().thenComparing(Report::initials))
                .toList();
        if (current.isEmpty()) {
            return Optional.empty();
        }
        List<Report> agreed = current;
        if (current.stream().map(Report::option).distinct().count() != 1) {
            var byOption = current.stream().collect(java.util.stream.Collectors.groupingBy(Report::option));
            var ranked = byOption.entrySet().stream()
                    .sorted((a, b) -> Integer.compare(b.getValue().size(), a.getValue().size()))
                    .toList();
            var top = ranked.getFirst().getValue();
            int runnerUp = ranked.size() > 1 ? ranked.get(1).getValue().size() : 0;
            // A lone troll outlier cannot wipe out a 2/3 supermajority of at least 3 agreeing Scouts.
            if (top.size() < 3 || top.size() * 3 < current.size() * 2 || top.size() <= runnerUp) {
                return Optional.empty();
            }
            agreed = top;
        }
        var latest = agreed.getFirst();
        Instant deadline = agreed.stream().map(Report::deadline).min(Instant::compareTo).orElseThrow();
        String label = "estimated";
        Instant confirmedUntil = latest.observedAt().plusSeconds(120);
        Instant recentUntil = latest.observedAt().plusSeconds(600);
        if (now.isBefore(confirmedUntil)) {
            label = "confirmed";
            if (confirmedUntil.isBefore(deadline)) deadline = confirmedUntil;
        } else if (now.isBefore(recentUntil)) {
            label = "recent";
            if (recentUntil.isBefore(deadline)) deadline = recentUntil;
        }
        var sources = agreed.stream().limit(20).map(r -> new Source(r.initials(), r.observedAt())).toList();
        String summary = sources.size() == 1 ? "One person reported this." : sources.size() + " people reported this.";
        return Optional.of(new Answer(topic.values.get(latest.option()), summary, label, sources, deadline));
    }
}
