package app.plug.request;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.ratings.enabled"}, havingValue = "true")
public class ReputationController {
    private final RequestService requests;
    private final JdbcTemplate jdbc;
    private final RequestClock clock;

    ReputationController(RequestService requests, JdbcTemplate jdbc, RequestClock clock) {
        this.requests = requests;
        this.jdbc = jdbc;
        this.clock = clock;
    }

    private static final class Jobs {
        int completed;
        final List<ReputationV2.Rating> ratings = new ArrayList<>();

        void add(ReputationV2.Rating rating) {
            completed++;
            if (rating != null) ratings.add(rating);
        }

        ReputationV2.Evidence evidence(Double responsiveness, double standing) {
            // Like v1, only completed bookings have known outcomes. No price or arrival evidence yet.
            return new ReputationV2.Evidence(completed, completed, ratings, null, responsiveness, standing);
        }
    }

    @GetMapping("/v1/me/reputation/v2")
    @Transactional(readOnly = true, isolation = Isolation.REPEATABLE_READ)
    public ReputationV2.Profile profile(@AuthenticationPrincipal PlugPrincipal caller) {
        requests.requireCaller(caller);
        requests.requireConsent(caller);
        var standings = jdbc.queryForList("SELECT standing FROM provider_profiles WHERE user_id=?", String.class, caller.userId());
        if (standings.isEmpty()) throw ApiException.notFound("Provider profile not found.");
        double standing = "active".equals(standings.getFirst()) ? 100 : 0;
        var replies = new TrustScore(jdbc, clock.clock()).responsiveness(caller.userId());
        int total = replies.answered() + replies.silent();
        Double response = total < TrustScore.MIN_MATCHES ? null : 100.0 * replies.answered() / total;
        var all = new Jobs();
        var bySkill = new HashMap<String, Jobs>();
        jdbc.query("""
                SELECT r.updated_at,c.skill_tags,j.score,
                  EXISTS (SELECT 1 FROM requests other JOIN request_reservations prior ON prior.request_id=other.id
                          WHERE other.user_id=r.user_id AND other.status='completed' AND prior.status='confirmed'
                            AND prior.provider_id<>v.provider_id AND other.updated_at<r.updated_at) AS independent
                FROM request_reservations v JOIN requests r ON r.id=v.request_id
                JOIN request_constraints c ON c.request_id=r.id
                LEFT JOIN job_ratings j ON j.request_id=r.id AND j.status='published'
                WHERE v.provider_id=? AND v.status='confirmed' AND r.status='completed'
                ORDER BY r.updated_at,r.id
                """, rs -> {
            var rating = rs.getObject("score") == null ? null : new ReputationV2.Rating(rs.getInt("score"),
                    rs.getTimestamp("updated_at").toInstant(), rs.getBoolean("independent"));
            all.add(rating);
            var skills = new HashSet<>(List.of((String[]) rs.getArray("skill_tags").getArray()));
            // An ambiguous match cannot establish which skill was actually performed.
            if (skills.size() == 1) {
                String tag = skills.iterator().next();
                if (tag.matches("[a-z0-9_-]{1,80}")) bySkill.computeIfAbsent(tag, ignored -> new Jobs()).add(rating);
            }
        }, caller.userId());
        var skills = new HashMap<String, ReputationV2.Evidence>();
        bySkill.forEach((tag, jobs) -> skills.put(tag, jobs.evidence(null, standing)));
        // No public badge until verification and continuous hold history are available.
        return ReputationV2.profile(all.evidence(response, standing), skills, new ReputationV2.Badge(false, null),
                clock.clock().instant());
    }
}
