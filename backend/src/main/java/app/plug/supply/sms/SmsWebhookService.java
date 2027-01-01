package app.plug.supply.sms;

import app.plug.request.RequestService;
import app.plug.request.RequestStateMachine;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.DateTimeException;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S3 + P3.S5 what a signed Twilio webhook does (contract 0.7.8 twilioInbound, twilioStatusCallback).
/// Inbound: claim MessageSid for 7 days, then deterministic grammar steps 1 to 8 against the sender's
/// open reservation or outreach context. Never calls a language model and never logs a number or body.
public class SmsWebhookService {
    private static final Logger log = LoggerFactory.getLogger(SmsWebhookService.class);
    /// 21610: the recipient replied STOP at the carrier; 30004, 30005, 30006: blocked, unknown or unreachable.
    private static final Set<String> CARRIER_SUPPRESS = Set.of("21610", "30004", "30005", "30006");
    private static final Map<String, Integer> RANK = Map.of("queued", 0, "sent", 1, "delivered", 2, "undelivered", 2, "failed", 2);
    private static final Duration CLAIM = Duration.ofDays(7);
    private static final Duration SMS_OFFER_TTL = Duration.ofMinutes(15);
    private static final Set<String> LIVE_REQUESTS = Set.of("submitted", "routed", "awaiting_responses", "ranked");
    private final JdbcTemplate jdbc;
    private final TransactionTemplate transaction;
    private final Clock clock;
    private final SupplierPhones phones;
    private final SmsReplyParser parser;
    private final ObjectMapper mapper;

    public SmsWebhookService(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock, SupplierPhones phones,
            SmsReplyParser parser, ObjectMapper mapper) {
        this.jdbc = jdbc;
        this.transaction = new TransactionTemplate(manager);
        this.clock = clock;
        this.phones = phones;
        this.parser = parser;
        this.mapper = mapper;
    }

    /// Returns the parse result recorded, duplicate included.
    String inbound(String messageSid, String from, String body) {
        String result = transaction.execute(ignored -> {
            Timestamp now = Timestamp.from(clock.instant());
            Timestamp expired = Timestamp.from(now.toInstant().minus(CLAIM));
            jdbc.update("DELETE FROM sms_message_claims WHERE ctid IN (SELECT ctid FROM sms_message_claims WHERE claimed_at <= ? LIMIT 100)", expired);
            jdbc.update("DELETE FROM sms_message_claims WHERE message_sid=? AND claimed_at <= ?", messageSid, expired);
            String phoneHash = phones.hash(from);
            String fromLast2 = from.matches(".*[0-9]{2}") ? from.substring(from.length() - 2) : null;
            if (jdbc.update("INSERT INTO sms_message_claims(message_sid,claimed_at) VALUES(?,?) ON CONFLICT DO NOTHING", messageSid, now) == 0) {
                var known = jdbc.queryForList("SELECT id FROM suppliers WHERE phone_hash=?", String.class, phoneHash);
                record(known.isEmpty() ? null : known.getFirst(), "duplicate", now, fromLast2, null, null);
                return "duplicate";
            }
            // NO KEY: a plain FOR UPDATE blocks foreign key checks when a text is queued, which deadlocks with request writers.
            var rows = jdbc.queryForList("SELECT id, consent_state, consent_version, phone_last2, time_zone, place_id, paused_until <= ? AS elapsed"
                    + " FROM suppliers WHERE phone_hash=? FOR NO KEY UPDATE", now, phoneHash);
            Map<String, Object> supplier = rows.isEmpty() ? null : new HashMap<>(rows.getFirst());
            String id = supplier == null ? null : (String) supplier.get("id");
            if (supplier != null && Boolean.TRUE.equals(supplier.get("elapsed"))) {
                jdbc.update("UPDATE suppliers SET consent_state='granted', consent_changed_at=?, paused_until=NULL, updated_at=? WHERE id=?",
                        now, now, id);
                event(id, "granted", "pause_elapsed", (String) supplier.get("consent_version"), now);
                jdbc.update("DELETE FROM sms_suppressions WHERE phone_hash=? AND state='paused'", phoneHash);
                supplier.put("consent_state", "granted");
            }
            // Steps 1 to 5 run independent of context.
            var keyword = parser.keywords().classify(body);
            if (keyword != null) {
                return handleKeyword(keyword, supplier, id, phoneHash, fromLast2, now);
            }
            if (id == null) {
                record(null, "no_open_context", now, fromLast2, null, null);
                return "no_open_context";
            }
            return handleContextReply(body, supplier, id, fromLast2, now);
        });
        log.info("sms_inbound parse_result={}", result);
        return result;
    }

    private String handleKeyword(SmsKeywords.Verdict verdict, Map<String, Object> supplier, String id, String phoneHash,
            String fromLast2, Timestamp now) {
        String parse = verdict.result();
        String state = supplier == null ? null : (String) supplier.get("consent_state");
        switch (parse) {
            case "stop" -> {
                String last2 = supplier != null ? (String) supplier.get("phone_last2") : fromLast2;
                if (last2 != null) revoke(supplier, phoneHash, last2, "sms_keyword", now);
                if (id != null) {
                    closeOpenMatches(id, now);
                    if (verdict.plugReplies()) queue(id, "stop_confirm", null, now, Map.of());
                }
            }
            case "start" -> {
                if (id != null && !state.equals("granted")) {
                    jdbc.update("UPDATE suppliers SET consent_state='granted', consent_version=?, consent_changed_at=?, paused_until=NULL,"
                            + " updated_at=? WHERE id=?", SupplierService.CONSENT_VERSION, now, now, id);
                    event(id, "granted", "sms_keyword", SupplierService.CONSENT_VERSION, now);
                    jdbc.update("DELETE FROM sms_suppressions WHERE phone_hash=?", phoneHash);
                }
            }
            case "pause" -> {
                if ("granted".equals(state)) {
                    Timestamp until = Timestamp.from(now.toInstant().plus(Duration.ofHours(parser.keywords().pauseHours)));
                    jdbc.update("UPDATE suppliers SET consent_state='paused', consent_changed_at=?, paused_until=?, updated_at=? WHERE id=?",
                            now, until, now, id);
                    event(id, "paused", "sms_keyword", (String) supplier.get("consent_version"), now);
                    suppress(id, phoneHash, (String) supplier.get("phone_last2"), "paused", "sms_keyword", until, now);
                    closeOpenMatches(id, now);
                    queue(id, "pause_confirm", null, now, Map.of("until", untilText(until, (String) supplier.get("time_zone"))));
                }
            }
            case "help" -> {
                if (id != null && verdict.plugReplies()) {
                    queue(id, "help", null, now, Map.of("pause", parser.keywords().pauseHours + "h"));
                }
            }
            default -> { }
        }
        record(id, parse, now, fromLast2, null, null);
        return parse;
    }

    private String handleContextReply(String body, Map<String, Object> supplier, String id, String fromLast2, Timestamp now) {
        String zone = (String) supplier.get("time_zone");
        var reservation = findOpenReservation(id, now);
        if (reservation != null) return handleReservation(body, id, fromLast2, zone, now, reservation);
        var match = findOpenOutreach(id, now);
        if (match != null) return handleOutreach(body, supplier, id, fromLast2, zone, now, match);
        return handleNoOpenContext(id, fromLast2, now);
    }

    private Map<String, Object> findOpenReservation(String supplierId, Timestamp now) {
        var rows = jdbc.queryForList("""
                SELECT v.id AS reservation_id, v.request_id, v.offer_id, v.booking_ref
                  FROM request_reservations v
                 WHERE v.provider_id=? AND v.status='pending' AND v.confirm_by > ?
                 ORDER BY v.created_at DESC, v.id DESC LIMIT 1
                """, supplierId, now);
        return rows.isEmpty() ? null : rows.getFirst();
    }

    private String handleReservation(String body, String id, String fromLast2, String zone, Timestamp now, Map<String, Object> candidate) {
        String requestId = (String) candidate.get("request_id");
        String reservationId = (String) candidate.get("reservation_id");
        // Lock order: suppliers (already held) -> requests -> request_reservations -> request_matches.
        String requestStatus = jdbc.queryForObject("SELECT status FROM requests WHERE id=? FOR UPDATE", String.class, requestId);
        var resRows = jdbc.queryForList("""
                SELECT v.id, v.offer_id, v.status, v.confirm_by, v.booking_ref, v.hint_count,
                       c.service_name, o.price_cents, o.available_at, o.estimated_duration_m
                  FROM request_reservations v
                  JOIN request_constraints c ON c.request_id=v.request_id
                  LEFT JOIN request_offers o ON o.id=v.offer_id
                 WHERE v.id=? FOR UPDATE OF v
                """, reservationId);
        if (resRows.isEmpty()) return handleNoOpenContext(id, fromLast2, now);
        var res = resRows.getFirst();
        if (!"pending".equals(res.get("status")) || !((Timestamp) res.get("confirm_by")).toInstant().isAfter(now.toInstant())) {
            return handleNoOpenContext(id, fromLast2, now);
        }
        String ref = (String) res.get("booking_ref");
        String offerId = (String) res.get("offer_id");
        var parsed = parser.parse(body, SmsReplyParser.Context.reservation(ref, now.toInstant()));
        switch (parsed.result()) {
            case "confirm" -> {
                Instant available = res.get("available_at") == null ? null : ((Timestamp) res.get("available_at")).toInstant();
                // The supplier row is already locked in inbound(), serializing cross-request confirms.
                if (available != null && !available.isAfter(now.toInstant())) {
                    return handleNoOpenContext(id, fromLast2, now);
                }
                if (available != null && RequestService.hasOverlappingConfirmedBooking(jdbc, id, reservationId, available,
                        ((Number) res.get("estimated_duration_m")).intValue())) {
                    return handleNoOpenContext(id, fromLast2, now);
                }
                jdbc.update("UPDATE request_reservations SET status='confirmed', confirmed_at=? WHERE id=?", now, reservationId);
                if ("user_selected".equals(requestStatus)) {
                    RequestStateMachine.require(requestStatus, "confirmed", true);
                    jdbc.update("UPDATE requests SET revision=revision+1, status='confirmed', no_result_reason=NULL, updated_at=? WHERE id=?",
                            now, requestId);
                }
                int price = res.get("price_cents") == null ? 0 : ((Number) res.get("price_cents")).intValue();
                queue(id, "booked", requestId, now, Map.of(
                        "ref", ref,
                        "service", truncateWord((String) res.get("service_name"), 40),
                        "time", slotTimeText(available == null ? now.toInstant() : available, now.toInstant(), zone),
                        "price", priceText(price)));
                record(id, "confirm", now, fromLast2, requestId, offerId);
                return "confirm";
            }
            case "release" -> {
                jdbc.update("UPDATE request_reservations SET status='released', ended_at=? WHERE id=?", now, reservationId);
                if (offerId != null) {
                    jdbc.update("UPDATE request_offers SET withdrawn_at=? WHERE id=? AND withdrawn_at IS NULL", now, offerId);
                }
                int offersReady = jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=? AND "
                        + app.plug.request.RequestService.choosable("request_offers"),
                        Integer.class, requestId, now);
                if (offersReady > 0) {
                    RequestStateMachine.require(requestStatus, "ranked", false);
                    jdbc.update("UPDATE requests SET revision=revision+1, status='ranked', no_result_reason=NULL, updated_at=? WHERE id=?",
                            now, requestId);
                } else {
                    RequestStateMachine.require(requestStatus, "expired", false);
                    jdbc.update("UPDATE requests SET revision=revision+1, status='expired', no_result_reason='not_confirmed', updated_at=? WHERE id=?",
                            now, requestId);
                }
                jdbc.update("UPDATE request_matches SET context_closed_at=? WHERE request_id=? AND supplier_id=? AND context_closed_at IS NULL",
                        now, requestId, id);
                queue(id, "released", requestId, now, Map.of("ref", ref));
                record(id, "release", now, fromLast2, requestId, offerId);
                return "release";
            }
            default -> {
                int hints = ((Number) res.get("hint_count")).intValue();
                if (hints < parser.hintRepliesPerContext) {
                    jdbc.update("UPDATE request_reservations SET hint_count = hint_count + 1 WHERE id=?", reservationId);
                    queue(id, "unparseable", requestId, now, Map.of());
                }
                record(id, "unparseable", now, fromLast2, requestId, offerId);
                return "unparseable";
            }
        }
    }

    private static List<String> skillTags(Map<String, Object> match) {
        try {
            return List.of((String[]) ((java.sql.Array) match.get("skill_tags")).getArray());
        } catch (java.sql.SQLException error) {
            throw new IllegalStateException(error);
        }
    }

    private Map<String, Object> findOpenOutreach(String supplierId, Timestamp now) {
        Timestamp cutoff = Timestamp.from(now.toInstant().minus(Duration.ofMinutes(parser.outreachReplyMinutes)));
        var rows = jdbc.queryForList("""
                SELECT m.match_id, m.request_id
                  FROM request_matches m
                  JOIN requests r ON r.id=m.request_id
                 WHERE m.channel='sms' AND m.supplier_id=? AND m.replied_at IS NULL AND m.context_closed_at IS NULL
                   AND m.notified_at > ? AND r.status IN ('submitted','routed','awaiting_responses','ranked')
                 ORDER BY m.notified_at DESC, m.match_id LIMIT 1
                """, supplierId, cutoff);
        return rows.isEmpty() ? null : rows.getFirst();
    }

    private String handleOutreach(String body, Map<String, Object> supplier, String id, String fromLast2, String zone,
            Timestamp now, Map<String, Object> candidate) {
        String matchId = (String) candidate.get("match_id");
        String requestId = (String) candidate.get("request_id");
        // Lock requests before request_matches, matching RequestService lock order.
        String requestStatus = jdbc.queryForObject("SELECT status FROM requests WHERE id=? FOR UPDATE", String.class, requestId);
        var matchRows = jdbc.queryForList("""
                SELECT m.distance_m, m.notified_at, m.replied_at, m.context_closed_at, m.hint_count,
                       c.service_name, c.budget_cents, c.needed_by, c.skill_tags
                  FROM request_matches m
                  JOIN request_constraints c ON c.request_id=m.request_id
                 WHERE m.match_id=? FOR UPDATE OF m
                """, matchId);
        if (matchRows.isEmpty()) return handleNoOpenContext(id, fromLast2, now);
        var match = matchRows.getFirst();
        Timestamp cutoff = Timestamp.from(now.toInstant().minus(Duration.ofMinutes(parser.outreachReplyMinutes)));
        if (match.get("replied_at") != null || match.get("context_closed_at") != null
                || !((Timestamp) match.get("notified_at")).after(cutoff) || !LIVE_REQUESTS.contains(requestStatus)) {
            return handleNoOpenContext(id, fromLast2, now);
        }
        Integer budget = match.get("budget_cents") == null ? null : ((Number) match.get("budget_cents")).intValue();
        Instant neededBy = match.get("needed_by") == null ? null : ((Timestamp) match.get("needed_by")).toInstant();
        var parsed = parser.parse(body, SmsReplyParser.Context.outreach(budget, neededBy, zone, now.toInstant()));
        // The app's rule for offers: one starting within 10 minutes could never be chosen.
        String result = "offer".equals(parsed.result()) && !parsed.availableAt().isAfter(now.toInstant().plus(Duration.ofMinutes(10)))
                ? "outside_window" : parsed.result();
        switch (result) {
            case "offer" -> {
                String placeId = (String) supplier.get("place_id");
                if (placeId == null) {
                    log.warn("sms_offer_skipped_no_place supplier_id={}", id);
                    record(id, "unparseable", now, fromLast2, requestId, null);
                    return "unparseable";
                }
                Instant available = parsed.availableAt();
                Instant expires = available.plus(SMS_OFFER_TTL);
                String offerId = "off_" + UUID.randomUUID();
                int distance = ((Number) match.get("distance_m")).intValue();
                try {
                    jdbc.update("""
                            INSERT INTO request_offers(id,request_id,place_id,service_name,price_cents,currency,
                                available_at,expires_at,observed_at,truth_label,source,supplier_id,distance_m,
                                estimated_duration_m)
                            VALUES(?,?,?,?,?,'USD',?,?,?,'confirmed','sms',?,?,?)
                            """, offerId, requestId, placeId, match.get("service_name"), parsed.priceCents(),
                            Timestamp.from(available), Timestamp.from(expires), now, id, distance,
                            RequestService.defaultDurationMinutes(skillTags(match)));
                } catch (DuplicateKeyException alreadyOffered) {
                    record(id, "no_open_context", now, fromLast2, requestId, null);
                    return "no_open_context";
                }
                jdbc.update("UPDATE request_matches SET replied_at=? WHERE match_id=?", now, matchId);
                if ("awaiting_responses".equals(requestStatus)) {
                    int seedsWaiting = jdbc.queryForObject("SELECT count(*) FROM request_seed_work WHERE request_id=? AND replied_at IS NULL",
                            Integer.class, requestId);
                    if (seedsWaiting == 0) {
                        RequestStateMachine.require("awaiting_responses", "ranked", false);
                        jdbc.update("UPDATE requests SET revision=revision+1, status='ranked', no_result_reason=NULL, updated_at=? WHERE id=?",
                                now, requestId);
                    }
                }
                queue(id, "offer_received", requestId, now, Map.of(
                        "price", priceText(parsed.priceCents()),
                        "time", slotTimeText(available, now.toInstant(), zone)));
                record(id, "offer", now, fromLast2, requestId, offerId);
                return "offer";
            }
            case "decline" -> {
                jdbc.update("UPDATE request_matches SET declined_at=?, replied_at=? WHERE match_id=?", now, now, matchId);
                record(id, "decline", now, fromLast2, requestId, null);
                return "decline";
            }
            case "incomplete", "outside_window", "unparseable" -> {
                int hints = ((Number) match.get("hint_count")).intValue();
                if (hints < parser.hintRepliesPerContext) {
                    jdbc.update("UPDATE request_matches SET hint_count = hint_count + 1 WHERE match_id=?", matchId);
                    switch (result) {
                        case "incomplete" -> queue(id, "offer_incomplete", requestId, now, Map.of());
                        case "outside_window" -> queue(id, "offer_outside_window", requestId, now,
                                Map.of("window", windowText(neededBy, now.toInstant(), zone)));
                        default -> queue(id, "unparseable", requestId, now, Map.of());
                    }
                }
                record(id, result, now, fromLast2, requestId, null);
                return result;
            }
            default -> {
                record(id, "unparseable", now, fromLast2, requestId, null);
                return "unparseable";
            }
        }
    }

    private String handleNoOpenContext(String supplierId, String fromLast2, Timestamp now) {
        Timestamp since = Timestamp.from(now.toInstant().minus(Duration.ofHours(parser.lateReplyMemoryHours)));
        Timestamp outreachWindow = Timestamp.from(now.toInstant().minus(Duration.ofMinutes(parser.outreachReplyMinutes)));
        var closedRes = jdbc.queryForList("""
                SELECT id, request_id, late_hint_sent_at, COALESCE(ended_at, confirmed_at, confirm_by) AS closed_at
                  FROM request_reservations
                 WHERE provider_id=? AND (status <> 'pending' OR confirm_by <= ?)
                   AND COALESCE(ended_at, confirmed_at, confirm_by) > ?
                 ORDER BY closed_at DESC LIMIT 1 FOR UPDATE
                """, supplierId, now, since);
        var closedMatch = jdbc.queryForList("""
                SELECT m.match_id, m.request_id, m.late_hint_sent_at,
                       COALESCE(m.context_closed_at, m.replied_at,
                           LEAST(m.notified_at + make_interval(mins => ?), r.expires_at,
                               CASE WHEN r.status IN ('submitted','routed','awaiting_responses','ranked') THEN ? ELSE r.updated_at END)) AS closed_at
                  FROM request_matches m
                  JOIN requests r ON r.id=m.request_id
                 WHERE m.channel='sms' AND m.supplier_id=?
                   AND (m.replied_at IS NOT NULL OR m.context_closed_at IS NOT NULL OR m.notified_at <= ?
                        OR r.status NOT IN ('submitted','routed','awaiting_responses','ranked'))
                 ORDER BY closed_at DESC LIMIT 1 FOR UPDATE OF m
                """, parser.outreachReplyMinutes, now, supplierId, outreachWindow);

        String closedReqId = null;
        Instant resTime = closedRes.isEmpty() ? null : ((Timestamp) closedRes.getFirst().get("closed_at")).toInstant();
        Instant matchTime = closedMatch.isEmpty() ? null : ((Timestamp) closedMatch.getFirst().get("closed_at")).toInstant();
        if (resTime != null && (matchTime == null || !resTime.isBefore(matchTime))) {
            var row = closedRes.getFirst();
            closedReqId = (String) row.get("request_id");
            if (row.get("late_hint_sent_at") == null) {
                jdbc.update("UPDATE request_reservations SET late_hint_sent_at=? WHERE id=?", now, row.get("id"));
                queue(supplierId, "request_closed", closedReqId, now, Map.of());
            }
        } else if (matchTime != null && matchTime.isAfter(since.toInstant())) {
            var row = closedMatch.getFirst();
            closedReqId = (String) row.get("request_id");
            if (row.get("late_hint_sent_at") == null) {
                jdbc.update("UPDATE request_matches SET late_hint_sent_at=? WHERE match_id=?", now, row.get("match_id"));
                queue(supplierId, "request_closed", closedReqId, now, Map.of());
            }
        }
        record(supplierId, "no_open_context", now, fromLast2, closedReqId, null);
        return "no_open_context";
    }

    private void closeOpenMatches(String supplierId, Timestamp now) {
        jdbc.update("UPDATE request_matches SET context_closed_at=? WHERE channel='sms' AND supplier_id=? AND replied_at IS NULL AND context_closed_at IS NULL",
                now, supplierId);
    }

    void status(String messageSid, String status, String errorCode) {
        transaction.executeWithoutResult(ignored -> {
            Timestamp now = Timestamp.from(clock.instant());
            Integer rank = RANK.get(status);
            boolean carrier = errorCode != null && CARRIER_SUPPRESS.contains(errorCode);
            var rows = carrier ? jdbc.queryForList("""
                    SELECT id, consent_state, consent_version, phone_last2, phone_hash FROM suppliers
                    WHERE id=(SELECT supplier_id FROM sms_outbox WHERE provider_sid=?) FOR UPDATE
                    """, messageSid) : List.<Map<String, Object>>of();
            if (rank != null) {
                jdbc.update("""
                        UPDATE sms_outbox SET status=?, error_code=COALESCE(?, error_code), updated_at=? WHERE provider_sid=?
                          AND (CASE status WHEN 'queued' THEN 0 WHEN 'sent' THEN 1 WHEN 'delivered' THEN 2 WHEN 'undelivered' THEN 2
                               WHEN 'failed' THEN 2 ELSE 3 END) < ?
                        """, status, errorCode, now, messageSid, rank);
            }
            if (rows.isEmpty()) return;
            var supplier = rows.getFirst();
            revoke(supplier, (String) supplier.get("phone_hash"), (String) supplier.get("phone_last2"), "carrier", now);
        });
        log.info("sms_status message_status={}", status);
    }

    /// Revoked at once: consent (if a supplier), the suppression row, and every text still queued.
    private void revoke(Map<String, Object> supplier, String phoneHash, String last2, String source, Timestamp now) {
        String id = supplier == null ? null : (String) supplier.get("id");
        if (id != null && !"revoked".equals(supplier.get("consent_state"))) {
            jdbc.update("UPDATE suppliers SET consent_state='revoked', consent_changed_at=?, paused_until=NULL, updated_at=? WHERE id=?", now, now, id);
            event(id, "revoked", source, (String) supplier.get("consent_version"), now);
        }
        suppress(id, phoneHash, last2, "revoked", source, null, now);
    }

    private void suppress(String id, String phoneHash, String last2, String state, String source, Timestamp until, Timestamp now) {
        jdbc.update("""
                INSERT INTO sms_suppressions(phone_hash,supplier_id,state,source,since,paused_until,phone_last2) VALUES(?,?,?,?,?,?,?)
                ON CONFLICT (phone_hash) DO UPDATE SET supplier_id=COALESCE(EXCLUDED.supplier_id, sms_suppressions.supplier_id),
                    state=CASE WHEN sms_suppressions.state='revoked' THEN 'revoked' ELSE EXCLUDED.state END,
                    source=CASE WHEN sms_suppressions.state='revoked' THEN sms_suppressions.source ELSE EXCLUDED.source END,
                    since=CASE WHEN sms_suppressions.state='revoked' THEN sms_suppressions.since ELSE EXCLUDED.since END,
                    paused_until=CASE WHEN sms_suppressions.state='revoked' THEN NULL ELSE EXCLUDED.paused_until END
                """, phoneHash, id, state, source, now, until, last2);
        if (id != null) jdbc.update("UPDATE sms_outbox SET status='suppressed', updated_at=? WHERE supplier_id=? AND status='queued'", now, id);
    }

    private void event(String id, String state, String source, String version, Timestamp now) {
        jdbc.update("INSERT INTO supplier_consent_events(supplier_id,state,source,version,occurred_at) VALUES(?,?,?,?,?)",
                id, state, source, version, now);
    }

    /// P3.S9: the template placeholders go with the row; the worker renders the text at send time.
    private void queue(String id, String template, String requestId, Timestamp now, Map<String, String> paramsMap) {
        String params;
        try { params = mapper.writeValueAsString(paramsMap); }
        catch (JsonProcessingException failure) { throw new IllegalStateException("Cannot encode SMS params", failure); }
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,created_at,request_id,params,next_attempt_at)"
                + " VALUES(?,?,?,'queued',?,?,?::jsonb,?)",
                "msg_" + UUID.randomUUID(), id, template, now, requestId, params, now);
    }

    public static String priceText(int cents) {
        return cents % 100 == 0 ? "$" + (cents / 100) : String.format(Locale.US, "$%d.%02d", cents / 100, cents % 100);
    }

    public static String slotTimeText(Instant slot, Instant now, String zone) {
        ZoneId at = zoneOf(zone);
        LocalDate today = now.atZone(at).toLocalDate();
        var local = slot.atZone(at);
        String time = DateTimeFormatter.ofPattern("h:mma", Locale.US).format(local).toLowerCase(Locale.US);
        return local.toLocalDate().equals(today) ? time : DateTimeFormatter.ofPattern("EEE ", Locale.US).format(local) + time;
    }

    public static String windowText(Instant neededBy, Instant now, String zone) {
        ZoneId at = zoneOf(zone);
        LocalDate today = now.atZone(at).toLocalDate();
        var local = neededBy.atZone(at);
        String time = DateTimeFormatter.ofPattern("h:mma", Locale.US).format(local).toLowerCase(Locale.US);
        String prefix = local.toLocalDate().equals(today) ? "today" : DateTimeFormatter.ofPattern("EEE", Locale.US).format(local);
        return prefix + " by " + time;
    }

    /// templates.v1 until, like "Fri 2:15pm", in the supplier's time zone (UTC until staff record one).
    static String untilText(Timestamp until, String zone) {
        var local = until.toInstant().atZone(zoneOf(zone));
        return DateTimeFormatter.ofPattern("EEE ", Locale.US).format(local)
                + DateTimeFormatter.ofPattern("h:mma", Locale.US).format(local).toLowerCase(Locale.US);
    }

    private static ZoneId zoneOf(String zone) {
        try { return zone == null ? ZoneOffset.UTC : ZoneId.of(zone); }
        catch (DateTimeException invalid) { return ZoneOffset.UTC; }
    }

    public static String truncateWord(String text, int max) {
        if (text == null || text.length() <= max) return text == null ? "" : text;
        int cut = text.lastIndexOf(' ', max);
        return (cut > 0 ? text.substring(0, cut) : text.substring(0, max)).strip();
    }

    private void record(String supplierId, String parse, Timestamp now, String phoneLast2, String requestId, String offerId) {
        jdbc.update("INSERT INTO sms_inbound_log(id,supplier_id,parse_result,created_at,phone_last2,request_id,offer_id)"
                + " VALUES(?,?,?,?,?,?,?)",
                "msg_" + UUID.randomUUID(), supplierId, parse, now, phoneLast2, requestId, offerId);
    }

    @Override public String toString() { return "SmsWebhookService"; }
}
