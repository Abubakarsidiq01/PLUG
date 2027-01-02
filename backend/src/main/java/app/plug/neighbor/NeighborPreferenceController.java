package app.plug.neighbor;

import app.plug.foundation.ApiException;
import app.plug.request.RequestService;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.Set;
import org.slf4j.MDC;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

/// Neighbor help opt-in (contract 0.14.0). Coordinates are never logged and never audited.
/// Every /v1/neighbors controller must carry this same @ConditionalOnProperty (see SecurityConfiguration).
@RestController
@Transactional
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.neighbors.enabled"}, havingValue = "true")
public class NeighborPreferenceController {
    private static final Set<String> FIELDS = Set.of("help_requests", "adult_confirmed", "latitude", "longitude");
    private static final Duration CHANGE_INTERVAL = Duration.ofHours(24);
    private static final double MAX_JUMP_METERS = 50_000;
    private static final Duration STALE_AFTER = Duration.ofDays(14);

    private final JdbcTemplate db;
    private final Clock clock;
    private final RequestService requests;
    private final ObjectMapper mapper;

    NeighborPreferenceController(JdbcTemplate db, Clock clock, RequestService requests, ObjectMapper mapper) {
        this.db = db;
        this.clock = clock;
        this.requests = requests;
        this.mapper = mapper;
    }

    /// adultConfirmedAt is the opt-in itself; area is absent once the 14-day purge has cleared it.
    record Row(Instant adultConfirmedAt, Double latitude, Double longitude, Instant areaUpdatedAt, Instant lastAreaChangeAt) {}

    private Row row(String user) {
        return db.query("""
                SELECT adult_confirmed_at, ST_Y(area::geometry) AS lat, ST_X(area::geometry) AS lon,
                       area_updated_at, last_area_change_at
                FROM neighbor_preferences WHERE user_id=?
                """, (rs, n) -> new Row(instant(rs.getTimestamp("adult_confirmed_at")),
                rs.getObject("lat") == null ? null : rs.getDouble("lat"),
                rs.getObject("lon") == null ? null : rs.getDouble("lon"),
                instant(rs.getTimestamp("area_updated_at")), instant(rs.getTimestamp("last_area_change_at"))), user)
                .stream().findFirst().orElse(null);
    }

    private static Instant instant(Timestamp value) { return value == null ? null : value.toInstant(); }

    private ObjectNode view(String user) {
        var out = mapper.createObjectNode();
        var row = row(user);
        out.put("help_requests", row != null && row.adultConfirmedAt() != null);
        if (row != null && row.latitude() != null) out.put("latitude", row.latitude()).put("longitude", row.longitude());
        if (row == null || row.latitude() == null) out.putNull("area_updated_at");
        else out.put("area_updated_at", row.areaUpdatedAt().toString());
        return out;
    }

    private void audit(PlugPrincipal caller, String action) {
        db.update("""
                INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,request_id,resulting_state)
                VALUES(?,?,?,?,?,?,?::jsonb)
                """, caller.userId(), "member", action, "neighbor_preferences", caller.userId(), MDC.get("request_id"),
                "{\"help_requests\":" + action.equals("neighbor.opted_in") + "}");
    }

    private static double coordinate(JsonNode body, String field, double limit) {
        var value = body.get(field);
        if (value == null || !value.isNumber() || Math.abs(value.doubleValue()) > limit)
            throw ApiException.validation(field, "invalid", "Send a valid " + field + ".");
        return value.doubleValue();
    }

    private void authorize(PlugPrincipal caller) {
        requests.limitCaller(caller, "neighbor:" + caller.userId(), 60, 60);
        requests.lockAccount(caller);
        requests.requireConsent(caller);
    }

    @GetMapping("/v1/neighbors/me/preferences")
    public ObjectNode read(@AuthenticationPrincipal PlugPrincipal caller) {
        authorize(caller);
        return view(caller.userId());
    }

    @PutMapping("/v1/neighbors/me/preferences")
    public ObjectNode update(@AuthenticationPrincipal PlugPrincipal caller, @RequestBody JsonNode body) {
        authorize(caller);
        if (!body.isObject() || !body.path("help_requests").isBoolean() || body.size() == 0)
            throw ApiException.validation("help_requests", "invalid", "Send help_requests as true or false.");
        var names = new java.util.ArrayList<String>();
        body.fieldNames().forEachRemaining(names::add);
        if (!FIELDS.containsAll(names)) throw ApiException.validation("body", "unknown_field", "Send only known fields.");
        String user = caller.userId();
        var prior = row(user);
        boolean wasOn = prior != null && prior.adultConfirmedAt() != null;
        if (!body.get("help_requests").booleanValue()) {
            if (body.size() != 1) throw ApiException.validation("body", "invalid", "Send only help_requests to turn off.");
            if (prior != null) {
                // last_area_change_at stays (it holds no coordinates) so off then on cannot dodge the daily limit.
                db.update("UPDATE neighbor_preferences SET area=NULL, area_updated_at=NULL, adult_confirmed_at=NULL WHERE user_id=?", user);
                if (wasOn) audit(caller, "neighbor.opted_out");
            }
            return view(user);
        }
        if (!body.path("adult_confirmed").isBoolean() || !body.get("adult_confirmed").booleanValue())
            throw ApiException.validation("adult_confirmed", "required", "Confirm you are 18 or older.");
        double lat = coordinate(body, "latitude", 90);
        double lon = coordinate(body, "longitude", 180);
        lat = Math.rint(lat * 100) / 100;
        lon = Math.rint(lon * 100) / 100;
        if (lat == 0 && lon == 0) throw ApiException.validation("latitude", "invalid", "Send a valid location.");
        requests.requireActiveStanding(user);
        Instant now = clock.instant();
        boolean sameArea = prior != null && prior.latitude() != null && prior.latitude() == lat && prior.longitude() == lon;
        if (sameArea) {
            db.update("UPDATE neighbor_preferences SET area_updated_at=? WHERE user_id=?", Timestamp.from(now), user);
            return view(user);
        }
        var wait = prior == null || prior.lastAreaChangeAt() == null ? Duration.ZERO
                : Duration.between(now, prior.lastAreaChangeAt().plus(CHANGE_INTERVAL));
        boolean far = prior != null && prior.latitude() != null && db.queryForObject("""
                SELECT ST_Distance(area, ST_SetSRID(ST_MakePoint(?,?),4326)::geography)
                FROM neighbor_preferences WHERE user_id=?
                """, Double.class, lon, lat, user) > MAX_JUMP_METERS;
        if (wait.isPositive() || far) {
            long millis = wait.isPositive() ? wait.toMillis() : CHANGE_INTERVAL.toMillis();
            throw ApiException.rateLimited((int) Math.max(1, (millis + 999) / 1000), "latitude", "area_change_limited",
                    "You can change your area once a day, and by up to 50 km. Try again later.");
        }
        db.update("""
                INSERT INTO neighbor_preferences(user_id,adult_confirmed_at,area,area_updated_at,last_area_change_at)
                VALUES(?,?,ST_SetSRID(ST_MakePoint(?,?),4326)::geography,?,?)
                ON CONFLICT(user_id) DO UPDATE SET adult_confirmed_at=coalesce(neighbor_preferences.adult_confirmed_at,excluded.adult_confirmed_at),
                    area=excluded.area, area_updated_at=excluded.area_updated_at,
                    last_area_change_at=excluded.last_area_change_at
                """, user, Timestamp.from(now), lon, lat, Timestamp.from(now), Timestamp.from(now));
        if (!wasOn) audit(caller, "neighbor.opted_in");
        return view(user);
    }

    // A stale area (no refresh in 14 days) is dropped but the opt-in stays on, so the app can send a fresh area.
    @Scheduled(fixedDelay = 3_600_000)
    public void purgeStale() {
        db.update("UPDATE neighbor_preferences SET area=NULL, area_updated_at=NULL WHERE area IS NOT NULL AND area_updated_at<?"
                + " AND user_id NOT IN (SELECT user_id FROM held_accounts)",
                Timestamp.from(clock.instant().minus(STALE_AFTER)));
    }
}
