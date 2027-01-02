package app.plug.reputation;

import app.plug.request.RequestClock;

import app.plug.foundation.ApiException;
import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

@Component
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.ratings.enabled"}, havingValue = "true")
public class ReputationLedger {
    private final JdbcTemplate jdbc;
    private final RequestClock clock;
    private final ObjectMapper mapper;

    ReputationLedger(JdbcTemplate jdbc, RequestClock clock, ObjectMapper mapper) {
        this.jdbc = jdbc;
        this.clock = clock;
        this.mapper = mapper;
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

    @Transactional
    public ReputationV2.Profile refresh(String provider, String cause) {
        lock(provider);
        var customers = new HashSet<String>();
        // A deleted provider earns no more history, and the customer's own call must still succeed.
        if (!jdbc.queryForList("SELECT 1 FROM provider_profiles WHERE user_id=? AND retired_at IS NOT NULL", provider).isEmpty())
            return null;
        var standings = jdbc.queryForList("SELECT standing FROM provider_profiles WHERE user_id=?", String.class, provider);
        if (standings.isEmpty()) throw ApiException.notFound("Provider profile not found.");
        double standing = "active".equals(standings.getFirst()) ? 100 : 0;
        var replies = new TrustScore(jdbc, clock.clock()).responsiveness(provider);
        int total = replies.answered() + replies.silent();
        Double response = total < TrustScore.MIN_MATCHES ? null : 100.0 * replies.answered() / total;
        var all = new Jobs();
        var bySkill = new HashMap<String, Jobs>();
        jdbc.query("""
                SELECT r.user_id,r.updated_at,c.skill_tags,j.score,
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
            customers.add(rs.getString("user_id"));
            all.add(rating);
            var skills = new HashSet<>(List.of((String[]) rs.getArray("skill_tags").getArray()));
            // An ambiguous match cannot establish which skill was actually performed.
            if (skills.size() == 1) {
                String tag = skills.iterator().next();
                if (tag.matches("[a-z0-9_-]{1,80}")) bySkill.computeIfAbsent(tag, ignored -> new Jobs()).add(rating);
            }
        }, provider);
        var skills = new HashMap<String, ReputationV2.Evidence>();
        bySkill.forEach((tag, jobs) -> skills.put(tag, jobs.evidence(null, standing)));
        Instant now = clock.clock().instant();
        var records = jdbc.query("""
                SELECT profile::text,eligible_since,frozen FROM reputation_history
                WHERE provider_id=? ORDER BY id DESC LIMIT 1
                """, (rs, n) -> new Snapshot(decode(rs.getString(1)), rs.getTimestamp(2), rs.getBoolean(3)), provider);
        Snapshot prior = records.isEmpty() ? null : records.getFirst();
        boolean frozen = Boolean.TRUE.equals(jdbc.queryForObject("""
                SELECT EXISTS(SELECT 1 FROM job_ratings j JOIN request_reservations v USING(request_id)
                WHERE v.provider_id=? AND v.status='confirmed' AND j.status='submitted' AND j.risk_signal IS NOT NULL)
                """, Boolean.class, provider));
        var proof = jdbc.queryForMap("""
                SELECT e.document_verified_at,e.document_expires_at,e.last_incident_at,i.created_at AS phone
                FROM provider_profiles p LEFT JOIN reputation_evidence e ON p.user_id=e.provider_id
                LEFT JOIN identities i ON i.user_id=p.user_id AND i.provider='phone' WHERE p.user_id=?
                """, provider);
        var document = (Timestamp) proof.get("document_verified_at");
        var expiry = (Timestamp) proof.get("document_expires_at");
        var phone = (Timestamp) proof.get("phone");
        var incident = (Timestamp) proof.get("last_incident_at");
        Instant since = prior == null || prior.since() == null ? null : prior.since().toInstant();
        boolean previously = prior != null && prior.profile().verified();
        boolean verified = document != null && !document.toInstant().isAfter(now)
                && phone != null && !phone.toInstant().isAfter(now) && (expiry == null || expiry.toInstant().isAfter(now));
        if (verified && since != null && (document.toInstant().isAfter(since) || phone.toInstant().isAfter(since))) since = null;
        var evidence = all.evidence(response, standing);
        var badge = ReputationV2.evaluate(new ReputationV2.Badge(previously && since != null, since),
                now, evidence, customers.size(), verified && standing == 100 && (!frozen || previously),
                incident == null ? null : incident.toInstant());
        var profile = ReputationV2.profile(evidence, skills, badge, now);
        // A dispute or suspension must take effect even while another rating awaits review.
        if (frozen && prior != null && standing == 100 && !cause.equals("rating_disputed")
                && !cause.equals("rating_overturned") && !cause.equals("standing_changed")) {
            profile = new ReputationV2.Profile("v2", prior.profile().overall(), prior.profile().skills(), badge.verified(),
                    prior.profile().updatedAt());
        }
        Timestamp start = badge.eligibleSince() == null ? null : Timestamp.from(badge.eligibleSince());
        if (prior == null || prior.frozen() != frozen || !java.util.Objects.equals(start, prior.since())
                || previously != profile.verified() || !prior.profile().overall().equals(profile.overall())
                || !prior.profile().skills().equals(profile.skills())) {
            String event = previously == profile.verified() ? null : profile.verified() ? "granted" : "removed";
            jdbc.update("""
                    INSERT INTO reputation_history(provider_id,profile,eligible_since,frozen,cause,badge_event,recorded_at)
                    VALUES(?,?::jsonb,?,?,?,?,?)
                    """, provider, encode(profile), start, frozen, cause, event, Timestamp.from(now));
        }
        return profile;
    }

    private record Snapshot(ReputationV2.Profile profile, Timestamp since, boolean frozen) {}

    private String encode(ReputationV2.Profile profile) {
        try { return mapper.writeValueAsString(profile); }
        catch (JsonProcessingException invalid) { throw new IllegalStateException("Cannot store reputation"); }
    }

    private ReputationV2.Profile decode(String json) {
        try { return mapper.readValue(json, ReputationV2.Profile.class); }
        catch (JsonProcessingException invalid) { throw new IllegalStateException("Invalid reputation snapshot"); }
    }

    private void lock(String provider) {
        jdbc.queryForList("SELECT pg_advisory_xact_lock(hashtextextended(?,17))", provider);
    }

    String screen(String provider, String customer) {
        // Serialize overlapping edges in a stable order, including concurrent three-party loops.
        for (String actor : List.of(provider, customer).stream().sorted().toList()) {
            jdbc.queryForList("SELECT pg_advisory_xact_lock(hashtextextended(?,18))", actor);
        }
        lock(provider);
        Instant now = clock.clock().instant();
        return jdbc.queryForObject("""
                WITH recent AS (
                  SELECT r.user_id AS customer, v.provider_id AS provider, j.submitted_at
                  FROM job_ratings j JOIN requests r ON r.id=j.request_id
                  JOIN request_reservations v ON v.request_id=r.id AND v.status='confirmed'
                  WHERE j.submitted_at>? AND j.submitted_at<=? AND (v.provider_id IN (?,?) OR r.user_id=?)
                )
                SELECT CASE
                  WHEN count(*) FILTER (WHERE provider=? AND customer=?) > 0 THEN 'reciprocal'
                  WHEN EXISTS (SELECT 1 FROM recent a JOIN recent b ON a.provider=b.customer
                               WHERE a.customer=? AND b.provider=?) THEN 'rating_loop'
                  WHEN count(*) FILTER (WHERE provider=? AND customer=?) >= 2 THEN 'repeat_customer'
                  WHEN count(*) FILTER (WHERE provider=? AND submitted_at>?) >= 4 THEN 'rapid_ratings'
                END FROM recent
                """, String.class, Timestamp.from(now.minusSeconds(30L * 86400)), Timestamp.from(now),
                provider, customer, provider, customer, provider, provider, customer, provider, customer,
                provider, Timestamp.from(now.minusSeconds(3600)));
    }

    public void refreshCase(String caseId, String cause) {
        jdbc.queryForList("""
                SELECT p.user_id FROM job_ratings j JOIN request_reservations v USING(request_id)
                JOIN provider_profiles p ON p.user_id=v.provider_id WHERE j.case_id=? AND v.status='confirmed'
                """, String.class, caseId).forEach(provider -> refresh(provider, cause));
    }
}
