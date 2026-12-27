package app.plug.reputation;

import com.fasterxml.jackson.annotation.JsonInclude;
import java.time.Duration;
import java.time.Instant;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.OptionalDouble;

/// Phase 5 preview. Only feed adjudicated, unique completed jobs into this calculation.
/// The caller groups evidence by provider or by provider and skill before scoring.
public final class ReputationV2 {
    private ReputationV2() {}

    record Rating(int score, Instant completedAt, boolean independentHistory) {
        Rating {
            if (score < 0 || score > 100 || completedAt == null) throw new IllegalArgumentException();
        }
    }

    record Evidence(int completed, int decided, List<Rating> ratings,
                    Double reliability, Double responsiveness, Double standing) {
        Evidence {
            ratings = List.copyOf(ratings);
            if (completed < 0 || decided < completed || ratings.size() > completed)
                throw new IllegalArgumentException();
            for (Double value : new Double[]{reliability, responsiveness, standing}) {
                if (value != null && (!Double.isFinite(value) || value < 0 || value > 100))
                    throw new IllegalArgumentException();
            }
        }
    }

    static OptionalDouble score(Evidence data, boolean skill, Instant now) {
        double ratingSum = 0;
        double mass = 0;
        for (var rating : data.ratings()) {
            var age = Duration.between(rating.completedAt(), now);
            if (age.isNegative()) throw new IllegalArgumentException("Future completion");
            double weight = Math.pow(0.5, age.getSeconds() / (90.0 * 86400));
            if (!rating.independentHistory()) weight *= 0.5;
            ratingSum += weight * rating.score();
            mass += weight;
        }
        if (data.completed() < (skill ? 5 : 3)) return OptionalDouble.empty();
        double total = 25 * (100.0 * data.completed() / data.decided());
        double weights = 25;
        if (mass > 0) {
            total += 40 * (ratingSum / mass);
            weights += 40;
        }
        if (data.reliability() != null) {
            total += 15 * data.reliability();
            weights += 15;
        }
        if (data.responsiveness() != null) {
            total += 10 * data.responsiveness();
            weights += 10;
        }
        if (data.standing() != null) {
            total += 10 * data.standing();
            weights += 10;
        }
        return OptionalDouble.of(total / weights);
    }

    record Badge(boolean verified, Instant eligibleSince) {
        Badge {
            if (verified && eligibleSince == null) throw new IllegalArgumentException();
        }
    }

    public record Display(String state, int completedJobs, @JsonInclude(JsonInclude.Include.ALWAYS) Integer value) {}
    public record Profile(String version, Display overall, Map<String, Display> skills, boolean verified, Instant updatedAt) {}

    private static Display display(Evidence data, boolean skill, Instant now) {
        var result = score(data, skill, now);
        if (result.isEmpty()) return new Display(skill ? "too_new" : "new", data.completed(), null);
        return new Display("scored", data.completed(), (int) Math.round(result.getAsDouble()));
    }

    static Profile profile(Evidence overall, Map<String, Evidence> skills, Badge badge, Instant now) {
        var values = new HashMap<String, Display>();
        skills.forEach((key, data) -> {
            if (!key.matches("[a-z0-9_-]{1,80}") || data.completed() > overall.completed())
                throw new IllegalArgumentException("Invalid skill history");
            values.put(key, display(data, true, now));
        });
        if (badge.verified() && (overall.completed() < 25 || score(overall, false, now).orElse(0) < 85
                || badge.eligibleSince().plus(Duration.ofDays(60)).isAfter(now)))
            throw new IllegalArgumentException("Stale badge");
        return new Profile("v2", display(overall, false, now), Map.copyOf(values), badge.verified(), now);
    }

    /// Evaluate on every evidence change and on scheduled time boundaries.
    static Badge evaluate(Badge prior, Instant now, Evidence data, int customers,
                          boolean identityVerified, Instant lastIncident) {
        if (customers < 0 || customers > data.completed()
                || (prior.eligibleSince() != null && prior.eligibleSince().isAfter(now))
                || (lastIncident != null && lastIncident.isAfter(now))) throw new IllegalArgumentException();
        double value = score(data, false, now).orElse(0);
        Instant cleanFrom = lastIncident == null ? null : lastIncident.plus(Duration.ofDays(90));
        if (!identityVerified || customers < 15 || data.completed() < 25
                || (cleanFrom != null && cleanFrom.isAfter(now))) return new Badge(false, null);
        Instant since = prior.eligibleSince();
        if (cleanFrom != null && (since == null || since.isBefore(cleanFrom))) since = null;
        if (prior.verified() && since != null && value >= 85) return prior;
        if (value < 92) return new Badge(false, null);
        if (since == null) since = now;
        return new Badge(!since.plus(Duration.ofDays(60)).isAfter(now), since);
    }
}
