package app.plug.neighbor;

import app.plug.request.RequestPayloads.Resource;
import app.plug.request.RoutedRequestHook;
import app.plug.request.SkillVocabulary;
import java.security.SecureRandom;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.Set;
import java.util.UUID;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/// Neighbor fan-out (docs/design/neighbor-help-v1.md, contract 0.14.0). Runs in the worker's routing
/// transaction after the provider fan-out, which it never changes. Nothing here is logged.
@Component
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.neighbors.enabled"}, havingValue = "true")
public class NeighborFanOut implements RoutedRequestHook {
    /// Owner-approved v1 allowlist, tags from contracts/skills.yaml. No licence-required tag.
    static final Set<String> ALLOWED = Set.of("handyman", "lawn_care", "moving_help", "tech_support", "errands");
    static final int HELPERS = 5;
    static final int RADIUS_M = 1609;
    static final int PER_HOUR = 3;
    static final int PER_DAY = 10;
    static final int ASKER_PER_DAY = 3;
    static final Duration STALE_AFTER = Duration.ofDays(14);
    static final Duration MIN_ACCOUNT_AGE = Duration.ofDays(7);
    private static final SecureRandom RANDOM = new SecureRandom();

    private final JdbcTemplate db;
    private final Clock clock;
    private final SkillVocabulary vocabulary;

    NeighborFanOut(JdbcTemplate db, Clock clock, SkillVocabulary vocabulary) {
        this.db = db;
        this.clock = clock;
        this.vocabulary = vocabulary;
    }

    /// True distance plus a fixed random offset of up to 250 m, rounded up to the next 500 m; minimum 500.
    static int fuzz(int meters, int offset) {
        return Math.max(500, (int) Math.ceil((meters + offset) / 500.0) * 500);
    }

    @Override
    public void routed(Resource request) {
        var c = request.constraints();
        if (c == null || c.location() == null || c.location().latitude() == null || c.location().longitude() == null
                || c.skillTags() == null || c.category() == null || c.licenceRequired() || !ALLOWED.contains(c.category())
                || c.skillTags().isEmpty() || !ALLOWED.containsAll(c.skillTags())) return;
        // A client-chosen category can hide licensed work, so the words are checked too.
        if (request.text() != null && vocabulary.findIn(request.text()).stream().anyMatch(SkillVocabulary.Skill::requiresLicence)) return;
        String id = request.requestId();
        var owners = db.queryForList("""
                SELECT r.user_id, u.account_type FROM requests r JOIN users u ON u.id=r.user_id
                WHERE r.id=? AND u.status='active'
                  AND NOT EXISTS (SELECT 1 FROM provider_profiles pp WHERE pp.user_id=u.id AND pp.standing='suspended')
                """, id);
        if (owners.isEmpty() || "guest".equals(owners.getFirst().get("account_type"))) return;
        String asker = (String) owners.getFirst().get("user_id");
        if (db.queryForObject("SELECT count(*) FROM neighbor_asks WHERE request_id=?", Integer.class, id) > 0) return;
        Instant now = clock.instant();
        Timestamp dayAgo = Timestamp.from(now.minus(Duration.ofDays(1)));
        // Serializes one asker's fan-outs without taking the account row the API locks first.
        db.queryForList("SELECT pg_advisory_xact_lock(hashtext(?))", "neighbor-asker:" + asker);
        if (db.queryForObject("SELECT count(DISTINCT request_id) FROM neighbor_asks WHERE asker_id=? AND created_at>?",
                Integer.class, asker, dayAgo) >= ASKER_PER_DAY) return;
        double lon = c.location().longitude();
        double lat = c.location().latitude();
        // Lock eligible helpers in id order, then count caps in a fresh snapshot.
        var locked = db.queryForList("""
                SELECT p.user_id FROM neighbor_preferences p JOIN users u ON u.id=p.user_id
                WHERE p.adult_confirmed_at IS NOT NULL AND p.area IS NOT NULL AND p.area_updated_at>?
                  AND ST_DWithin(p.area, ST_SetSRID(ST_MakePoint(?,?),4326)::geography, ?)
                  AND u.status='active' AND u.account_type <> 'guest' AND u.created_at<=? AND p.user_id<>?
                  AND EXISTS (SELECT 1 FROM identities i WHERE i.user_id=p.user_id AND i.provider='phone')
                  AND NOT EXISTS (SELECT 1 FROM provider_profiles pp WHERE pp.user_id=p.user_id AND pp.standing='suspended')
                  AND NOT EXISTS (SELECT 1 FROM live_blocks b WHERE (b.blocker=? AND b.blocked=p.user_id) OR (b.blocker=p.user_id AND b.blocked=?))
                ORDER BY p.user_id LIMIT 200 FOR UPDATE OF p
                """, String.class, Timestamp.from(now.minus(STALE_AFTER)), lon, lat, RADIUS_M,
                Timestamp.from(now.minus(MIN_ACCOUNT_AGE)), asker, asker, asker);
        if (locked.isEmpty()) return;
        var chosen = db.queryForList("""
                SELECT p.user_id, round(ST_Distance(p.area, ST_SetSRID(ST_MakePoint(?,?),4326)::geography))::integer AS d
                FROM neighbor_preferences p WHERE p.user_id = ANY(?)
                  AND (SELECT count(*) FROM neighbor_asks a WHERE a.helper_id=p.user_id AND a.created_at>?) < ?
                  AND (SELECT count(*) FROM neighbor_asks a WHERE a.helper_id=p.user_id AND a.created_at>?) < ?
                  AND NOT EXISTS (SELECT 1 FROM neighbor_asks a JOIN request_constraints rc ON rc.request_id=a.request_id
                                  WHERE a.asker_id=? AND a.helper_id=p.user_id AND rc.category=? AND a.created_at>?)
                ORDER BY d, p.user_id LIMIT ?
                """, lon, lat, locked.toArray(String[]::new), Timestamp.from(now.minus(Duration.ofHours(1))), PER_HOUR,
                dayAgo, PER_DAY, asker, c.category(), dayAgo, HELPERS);
        for (var helper : chosen) {
            db.update("INSERT INTO neighbor_asks(id,request_id,asker_id,helper_id,distance_m,created_at) VALUES(?,?,?,?,?,?)",
                    "nbr_" + UUID.randomUUID(), id, asker, helper.get("user_id"),
                    fuzz((Integer) helper.get("d"), RANDOM.nextInt(251)), Timestamp.from(now));
        }
    }
}
