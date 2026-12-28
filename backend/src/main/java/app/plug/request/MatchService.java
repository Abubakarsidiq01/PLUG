package app.plug.request;

import app.plug.reputation.TrustScore;
import app.plug.supply.sms.SmsWebhookService;

import app.plug.request.RequestPayloads.Constraints;
import app.plug.request.RequestPayloads.Resource;
import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.DayOfWeek;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.springframework.jdbc.core.JdbcTemplate;

/// Provider and SMS supplier matching (manual v4 §12B.2, §19A.3, P2.S17, P3.S4-sms, P3.S15).
/// Both channels share the single ABSOLUTE_CAP of 14 per request (6 at t0, 4 at t+120s, 4 at t+240s,
/// none from t+300s) and NOTIFICATIONS_PER_HOUR of 4 per provider/supplier.
public class MatchService {
    static final int INITIAL_FANOUT = 6;
    static final int EXPANSION_STEP = 4;
    /// Per request, in-app and SMS together (owner decision 2026-11-23, contract 0.7.4).
    public static final int ABSOLUTE_CAP = 14;
    static final Duration WAVE_INTERVAL = Duration.ofSeconds(120);
    static final Duration FANOUT_STOP = Duration.ofSeconds(300);
    /// Fewer live offers than this and the request still needs offers (manual: "fewer than 2 replies").
    static final int ENOUGH_OFFERS = 2;
    /// A provider or supplier is notified at most this many times an hour; a match over it is skipped.
    static final int NOTIFICATIONS_PER_HOUR = 4;
    /// An as-soon-as-possible ask is served within this window.
    static final Duration ASAP_WINDOW = Duration.ofHours(2);
    private static final String GSM7_BASIC = "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ ÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡"
            + "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà";

    record Candidate(String channel, String userId, int distanceM, double responseRate, int trustScore, String timeZone,
            List<int[]> availability, List<String> days) {
        Candidate(String userId, int distanceM, double responseRate, int trustScore, String timeZone,
                List<int[]> availability, List<String> days) {
            this("app", userId, distanceM, responseRate, trustScore, timeZone, availability, days);
        }

        double rank() {
            return responseRate * 100 * 0.6 + trustScore * 0.3 + (1 - Math.min(distanceM / 80_000.0, 1)) * 100 * 0.1;
        }
    }

    private final JdbcTemplate jdbc;
    private final Clock clock;
    private final boolean expansion;
    private final boolean smsFanout;
    private final ObjectMapper mapper;
    private final String consent;

    public MatchService(JdbcTemplate jdbc, Clock clock, boolean expansion, String consent) {
        this(jdbc, clock, expansion, false, new ObjectMapper(), consent);
    }

    public MatchService(JdbcTemplate jdbc, Clock clock, boolean expansion, boolean smsFanout, ObjectMapper mapper,
            String consent) {
        this.jdbc = jdbc;
        this.clock = clock;
        this.expansion = expansion;
        this.smsFanout = smsFanout;
        this.mapper = mapper;
        this.consent = consent;
    }

    /// Wave 1: notifies the best matching providers/suppliers when the request is routed. Returns how many.
    public int notify(Resource request) { return notify(request, 1); }

    /// Waves 2 and 3, run by the worker under the request's lock. Returns how many were notified.
    public int expand(Resource request) {
        int wave = dueWave(request.createdAt(), clock.instant());
        if (!expansion || wave == 0 || request.progress().offersReady() >= ENOUGH_OFFERS) return 0;
        if (jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=? AND wave=?", Integer.class,
                request.requestId(), wave) > 0) return 0;
        return notify(request, wave);
    }

    /// True while a later wave may still contact someone, so a request whose contacts all declined
    /// waits for it instead of ending as no_offers.
    public boolean wavesPending(Resource request) {
        if (!expansion || !clock.instant().isBefore(request.createdAt().plus(FANOUT_STOP))) return false;
        int contacted = contacted(request.requestId());
        return contacted > 0 && contacted < ABSOLUTE_CAP && jdbc.queryForObject(
                "SELECT count(*) FROM request_matches WHERE request_id=? AND wave=3", Integer.class, request.requestId()) == 0;
    }

    /// The expansion wave whose slot holds now: 2 from t+120s, 3 from t+240s, none before or from t+300s.
    static int dueWave(Instant createdAt, Instant now) {
        Duration elapsed = Duration.between(createdAt, now);
        if (elapsed.compareTo(WAVE_INTERVAL) < 0 || elapsed.compareTo(FANOUT_STOP) >= 0) return 0;
        return (int) elapsed.dividedBy(WAVE_INTERVAL) + 1;
    }

    /// Everyone contacted for the request across in-app and SMS, the one counter the ceiling checks against.
    private int contacted(String requestId) {
        return jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=?", Integer.class, requestId);
    }

    private int notify(Resource request, int wave) {
        Constraints c = request.constraints();
        if (c.skillTags().isEmpty()) return 0;
        int already = contacted(request.requestId());
        if (already >= ABSOLUTE_CAP) return 0;
        var owner = jdbc.queryForMap("""
                SELECT r.user_id, u.account_type FROM requests r JOIN users u ON u.id=r.user_id WHERE r.id=?
                """, request.requestId());
        String requester = (String) owner.get("user_id");
        boolean guestRequester = "guest".equals(owner.get("account_type"));
        Instant start = clock.instant();
        Instant end = c.neededBy() != null ? c.neededBy() : start.plus(ASAP_WINDOW);
        List<Candidate> candidates = new ArrayList<>(appCandidates(request, c, requester));
        // Guests can never trigger paid SMS fan-out.
        if (smsFanout && !guestRequester) candidates.addAll(smsCandidates(request, c, start));
        List<Candidate> eligible = candidates.stream()
                .filter(candidate -> available(candidate, start, end))
                .sorted(Comparator.comparingDouble(Candidate::rank).reversed().thenComparing(Candidate::distanceM))
                .toList();
        if (eligible.isEmpty()) return 0;

        Set<String> stillApp = lockAppCandidates(eligible);
        // Recheck in a fresh snapshot after waiting on provider locks. A block or a
        // visibility change may have committed while we were ranking candidates.
        if (!stillApp.isEmpty()) {
            stillApp.removeAll(jdbc.queryForList("""
                    SELECT user_id FROM account_settings WHERE kind='privacy' AND choices->>'profile_visible'='false'
                    AND user_id=ANY(?) UNION SELECT blocked FROM live_blocks WHERE blocker=?
                    UNION SELECT blocker FROM live_blocks WHERE blocked=?
                    """, String.class, stillApp.toArray(String[]::new), requester, requester));
        }
        Set<String> stillSms = smsFanout ? lockSmsCandidates(eligible, start) : Set.of();

        Timestamp hourAgo = Timestamp.from(start.minus(Duration.ofHours(1)));
        // Count after acquiring recipient locks so concurrent waves see committed notifications.
        Set<String> cappedApp = hourlyCapped(stillApp, hourAgo, true);
        Set<String> cappedSms = hourlyCapped(stillSms, hourAgo, false);
        int slots = Math.min(wave == 1 ? INITIAL_FANOUT : EXPANSION_STEP, ABSOLUTE_CAP - already);
        List<Candidate> chosen = new ArrayList<>();
        List<Candidate> capped = new ArrayList<>();
        for (Candidate candidate : eligible) {
            boolean app = candidate.channel().equals("app");
            if (!(app ? stillApp : stillSms).contains(candidate.userId())) continue;
            if (!(app ? cappedApp : cappedSms).contains(candidate.userId())) {
                chosen.add(candidate);
                if (chosen.size() == slots) break;
            } else {
                capped.add(candidate);
            }
        }
        Timestamp now = Timestamp.from(clock.instant());
        recordCapped(request.requestId(), wave, capped, now);
        for (Candidate candidate : chosen) {
            double score = Math.round(candidate.rank() * 100) / 100.0;
            jdbc.update("DELETE FROM request_match_skips WHERE request_id=? AND recipient_id=?",
                    request.requestId(), candidate.userId());
            if (candidate.channel().equals("app")) {
                jdbc.update("INSERT INTO request_matches(request_id,channel,provider_id,distance_m,rank_score,notified_at,wave)"
                        + " VALUES(?,'app',?,?,?,?,?)",
                        request.requestId(), candidate.userId(), candidate.distanceM(), score, now, wave);
            } else {
                jdbc.update("INSERT INTO request_matches(request_id,channel,supplier_id,distance_m,rank_score,notified_at,wave)"
                        + " VALUES(?,'sms',?,?,?,?,?)",
                        request.requestId(), candidate.userId(), candidate.distanceM(), score, now, wave);
                queueOutreach(request.requestId(), c, candidate, now);
            }
        }
        return chosen.size();
    }

    // Unlike chosen recipients, the number of skips is not bounded by the wave size.
    private void recordCapped(String requestId, int wave, List<Candidate> capped, Timestamp now) {
        if (capped.isEmpty()) return;
        jdbc.update("""
                INSERT INTO request_match_skips(request_id,channel,recipient_id,wave,distance_m,rank_score,reason,skipped_at)
                SELECT ?, channel, recipient_id, ?, distance_m, rank_score, 'capped', ?
                FROM unnest(?::text[], ?::text[], ?::integer[], ?::float8[]) AS skips(channel,recipient_id,distance_m,rank_score)
                ON CONFLICT (request_id, recipient_id) DO UPDATE SET wave=EXCLUDED.wave, skipped_at=EXCLUDED.skipped_at
                """, requestId, wave, now,
                capped.stream().map(Candidate::channel).toArray(String[]::new),
                capped.stream().map(Candidate::userId).toArray(String[]::new),
                capped.stream().map(c -> Math.clamp(c.distanceM(), 0, 80_000)).toArray(Integer[]::new),
                capped.stream().map(c -> Math.round(c.rank() * 100) / 100.0).toArray(Double[]::new));
    }

    private List<Candidate> appCandidates(Resource request, Constraints c, String requester) {
        List<Candidate> candidates = jdbc.query("""
                SELECT pp.user_id, pp.time_zone,
                       round(ST_Distance(pp.base_location, ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography))::integer AS distance_m,
                       COALESCE(ps.response_rate, 0.5) AS response_rate, COALESCE(ps.trust_score, 50) AS trust_score
                  FROM provider_profiles pp
                  LEFT JOIN provider_scores ps ON ps.user_id = pp.user_id
                 WHERE pp.accepting AND pp.standing = 'active'
                   AND pp.user_id <> ?
                   AND EXISTS (SELECT 1 FROM consents a WHERE a.user_id = pp.user_id AND a.version = ?)
                   AND (EXISTS (SELECT 1 FROM provider_skills s WHERE s.user_id = pp.user_id AND s.skill_tag = ANY(?))
                        OR EXISTS (SELECT 1 FROM provider_custom_skills cs WHERE cs.user_id = pp.user_id
                                    AND cardinality(ARRAY(SELECT unnest(cs.keywords) INTERSECT SELECT unnest(?::text[])))
                                        >= LEAST(2, cardinality(cs.keywords))))
                   -- V6 caps travel at 80000 m. Give the spatial index a constant bound before the exact test.
                   AND ST_DWithin(pp.base_location, ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography, 80000)
                   AND ST_DWithin(pp.base_location, ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography, pp.travel_radius_m)
                   AND (NOT ? OR (pp.licence_ref IS NOT NULL AND pp.licence_verified_at IS NOT NULL))
                   AND NOT EXISTS (SELECT 1 FROM request_matches m WHERE m.request_id = ? AND m.provider_id = pp.user_id)
                """, (rs, row) -> new Candidate("app", rs.getString("user_id"), rs.getInt("distance_m"),
                        rs.getDouble("response_rate"), rs.getInt("trust_score"), rs.getString("time_zone"),
                        new ArrayList<>(), new ArrayList<>()),
                c.location().longitude(), c.location().latitude(), requester, consent, c.skillTags().toArray(String[]::new),
                (c.category() != null && c.category().startsWith("custom_")
                        ? CustomSkills.keywords(c.serviceName() + " " + request.text())
                        : List.<String>of()).toArray(String[]::new),
                c.location().longitude(), c.location().latitude(),
                c.location().longitude(), c.location().latitude(), c.licenceRequired(), request.requestId());
        if (candidates.isEmpty()) return candidates;

        // Keep the candidate order for tied ranks. Read each day and its window from the same row.
        Map<String, Candidate> byId = new HashMap<>();
        for (Candidate candidate : candidates) byId.put(candidate.userId(), candidate);
        jdbc.query("""
                SELECT user_id, days, from_minute, to_minute FROM provider_availability
                WHERE user_id = ANY(?) ORDER BY user_id, position
                """, rs -> {
                    Candidate candidate = byId.get(rs.getString("user_id"));
                    candidate.days().add(rs.getString("days"));
                    candidate.availability().add(new int[] {rs.getInt("from_minute"), rs.getInt("to_minute")});
                }, (Object) byId.keySet().toArray(String[]::new));
        return candidates;
    }

    private List<Candidate> smsCandidates(Resource request, Constraints c, Instant start) {
        Timestamp now = Timestamp.from(start);
        Timestamp outreachCutoff = Timestamp.from(start.minus(Duration.ofMinutes(5)));
        record SmsRow(String id, String timeZone, String hours, int distanceM) {}
        List<SmsRow> rows = jdbc.query("""
                SELECT s.id, s.time_zone, s.hours::text AS hours,
                       round(ST_Distance(p.location, ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography))::integer AS distance_m
                  FROM suppliers s
                  JOIN places p ON p.id = s.place_id
                 WHERE s.verification_status = 'verified'
                   AND (s.consent_state = 'granted' OR (s.consent_state = 'paused' AND s.paused_until <= ?))
                   AND NOT EXISTS (SELECT 1 FROM sms_suppressions x WHERE x.phone_hash = s.phone_hash
                                    AND (x.state = 'revoked' OR COALESCE(x.paused_until > ?, FALSE)))
                   AND s.service_radius_m IS NOT NULL AND s.hours IS NOT NULL AND s.time_zone IS NOT NULL
                   AND s.skill_tags && ?::text[]
                   AND ST_DWithin(p.location, ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography, s.service_radius_m)
                   AND (NOT ? OR s.licence_ref IS NOT NULL)
                   AND NOT EXISTS (SELECT 1 FROM request_matches m WHERE m.request_id = ? AND m.supplier_id = s.id)
                   -- At most one open context per supplier so inbound SMS replies are never ambiguous.
                   AND NOT EXISTS (SELECT 1 FROM request_matches m JOIN requests r ON r.id = m.request_id
                                    WHERE m.channel = 'sms' AND m.supplier_id = s.id
                                      AND m.replied_at IS NULL AND m.context_closed_at IS NULL
                                      AND m.notified_at > ?
                                      AND r.status IN ('submitted','routed','awaiting_responses','ranked'))
                   AND NOT EXISTS (SELECT 1 FROM request_reservations v
                                    WHERE v.provider_id = s.id AND v.status = 'pending' AND v.confirm_by > ?)
                """, (rs, row) -> new SmsRow(rs.getString("id"), rs.getString("time_zone"),
                        rs.getString("hours"), rs.getInt("distance_m")),
                c.location().longitude(), c.location().latitude(), now, now,
                c.skillTags().toArray(String[]::new),
                c.location().longitude(), c.location().latitude(), c.licenceRequired(), request.requestId(),
                outreachCutoff, now);
        if (rows.isEmpty()) return List.of();
        Map<String, Double> rates = new HashMap<>();
        String[] supplierIds = rows.stream().map(SmsRow::id).toArray(String[]::new);
        jdbc.query("""
                SELECT supplier_id,
                       count(*) FILTER (WHERE replied_at IS NOT NULL AND replied_at <= notified_at + interval '5 minutes') AS answered,
                       count(*) FILTER (WHERE replied_at IS NULL AND notified_at <= ?) AS silent
                  FROM request_matches WHERE channel='sms' AND supplier_id = ANY(?)
                 GROUP BY supplier_id
                """, rs -> {
                    int answered = rs.getInt("answered");
                    int silent = rs.getInt("silent");
                    int total = answered + silent;
                    rates.put(rs.getString("supplier_id"), total >= TrustScore.MIN_MATCHES ? (double) answered / total : 0.5);
                }, Timestamp.from(start.minus(Duration.ofMinutes(5))), supplierIds);
        List<Candidate> candidates = new ArrayList<>(rows.size());
        for (SmsRow row : rows) {
            List<int[]> avail = new ArrayList<>();
            List<String> dayList = new ArrayList<>();
            parseSupplierHours(row.hours(), avail, dayList);
            candidates.add(new Candidate("sms", row.id(), row.distanceM(),
                    rates.getOrDefault(row.id(), 0.5), 50, row.timeZone(), avail, dayList));
        }
        return candidates;
    }

    private void parseSupplierHours(String json, List<int[]> windowsOut, List<String> daysOut) {
        try {
            List<ProviderPayloads.AvailabilityWindow> list = mapper.readValue(json,
                    new TypeReference<List<ProviderPayloads.AvailabilityWindow>>() {});
            for (var w : list) {
                windowsOut.add(new int[] {ProviderService.minutes(w.from()), ProviderService.minutes(w.to())});
                daysOut.add(w.days());
            }
        } catch (JsonProcessingException ignored) {
            windowsOut.clear();
            daysOut.clear();
        }
    }

    private Set<String> lockAppCandidates(List<Candidate> eligible) {
        String[] appIds = eligible.stream().filter(c -> c.channel().equals("app")).map(Candidate::userId).sorted().toArray(String[]::new);
        if (appIds.length == 0) return Set.of();
        return new HashSet<>(jdbc.queryForList("SELECT user_id FROM provider_profiles"
                + " WHERE user_id = ANY(?) AND standing = 'active' AND accepting ORDER BY user_id FOR NO KEY UPDATE",
                String.class, (Object) appIds));
    }

    private Set<String> lockSmsCandidates(List<Candidate> eligible, Instant start) {
        String[] smsIds = eligible.stream().filter(c -> c.channel().equals("sms")).map(Candidate::userId).sorted().toArray(String[]::new);
        if (smsIds.length == 0) return Set.of();
        Timestamp now = Timestamp.from(start);
        Timestamp outreachCutoff = Timestamp.from(start.minus(Duration.ofMinutes(5)));
        return new HashSet<>(jdbc.queryForList("""
                SELECT s.id FROM suppliers s
                 WHERE s.id = ANY(?) AND s.verification_status = 'verified'
                   AND (s.consent_state = 'granted' OR (s.consent_state = 'paused' AND s.paused_until <= ?))
                   AND NOT EXISTS (SELECT 1 FROM sms_suppressions x WHERE x.phone_hash = s.phone_hash
                                    AND (x.state = 'revoked' OR COALESCE(x.paused_until > ?, FALSE)))
                   AND NOT EXISTS (SELECT 1 FROM request_matches m JOIN requests r ON r.id = m.request_id
                                    WHERE m.channel = 'sms' AND m.supplier_id = s.id
                                      AND m.replied_at IS NULL AND m.context_closed_at IS NULL
                                      AND m.notified_at > ?
                                      AND r.status IN ('submitted','routed','awaiting_responses','ranked'))
                   AND NOT EXISTS (SELECT 1 FROM request_reservations v
                                    WHERE v.provider_id = s.id AND v.status = 'pending' AND v.confirm_by > ?)
                 ORDER BY s.id FOR NO KEY UPDATE
                """, String.class, (Object) smsIds, now, now, outreachCutoff, now));
    }

    private Set<String> hourlyCapped(Set<String> recipients, Timestamp hourAgo, boolean app) {
        if (recipients.isEmpty()) return Set.of();
        String column = app ? "provider_id" : "supplier_id";
        return new HashSet<>(jdbc.queryForList("SELECT " + column + " FROM request_matches WHERE " + column
                + " = ANY(?) AND notified_at > ? GROUP BY " + column + " HAVING count(*) >= ?",
                String.class, recipients.toArray(String[]::new), hourAgo, NOTIFICATIONS_PER_HOUR));
    }

    private void queueOutreach(String requestId, Constraints c, Candidate candidate, Timestamp now) {
        String distance = String.format(Locale.US, "%.1f mi", Math.min(candidate.distanceM(), 50_000) / 1609.344);
        String service = sanitizeGsm7(SmsWebhookService.truncateWord(c.serviceName(), 40));
        if (service.isBlank()) service = "Service request";
        String window = c.neededBy() != null
                ? SmsWebhookService.windowText(c.neededBy(), now.toInstant(), candidate.timeZone())
                : "within 2 hours";
        String budget = c.budgetCents() == null ? "any price" : "aim " + SmsWebhookService.priceText(c.budgetCents());
        String params;
        try {
            params = mapper.writeValueAsString(Map.of(
                    "distance", distance,
                    "service", service,
                    "window", window,
                    "budget", budget,
                    "minutes", "5"));
        } catch (JsonProcessingException failure) {
            throw new IllegalStateException("Cannot encode outreach params", failure);
        }
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,created_at,request_id,params,next_attempt_at)"
                + " VALUES(?,?,'outreach','queued',?,?,?::jsonb,?)",
                "msg_" + UUID.randomUUID(), candidate.userId(), now, requestId, params, now);
    }

    private static String sanitizeGsm7(String text) {
        var out = new StringBuilder(text.length());
        for (int i = 0; i < text.length(); i++) {
            char ch = text.charAt(i);
            out.append(GSM7_BASIC.indexOf(ch) >= 0 ? ch : ' ');
        }
        return out.toString().replaceAll("\\s+", " ").strip();
    }

    /// True when any weekly window, read in the provider's or supplier's own time zone, overlaps [start, end].
    static boolean available(Candidate candidate, Instant start, Instant end) {
        ZoneId zone;
        try { zone = ZoneId.of(candidate.timeZone()); } catch (RuntimeException invalid) { return false; }
        LocalDate first = start.atZone(zone).toLocalDate();
        LocalDate last = end.atZone(zone).toLocalDate();
        for (LocalDate day = first; !day.isAfter(last) && !day.isAfter(first.plusDays(8)); day = day.plusDays(1)) {
            boolean weekend = day.getDayOfWeek() == DayOfWeek.SATURDAY || day.getDayOfWeek() == DayOfWeek.SUNDAY;
            for (int i = 0; i < candidate.availability().size(); i++) {
                String days = candidate.days().get(i);
                if (days.equals("weekdays") && weekend || days.equals("weekends") && !weekend) continue;
                int[] window = candidate.availability().get(i);
                ZonedDateTime open = day.atTime(LocalTime.ofSecondOfDay(window[0] * 60L)).atZone(zone);
                ZonedDateTime close = window[1] == 1440 ? day.plusDays(1).atStartOfDay(zone)
                        : day.atTime(LocalTime.ofSecondOfDay(window[1] * 60L)).atZone(zone);
                if (open.toInstant().isBefore(end) && close.toInstant().isAfter(start)) return true;
            }
        }
        return false;
    }
}
