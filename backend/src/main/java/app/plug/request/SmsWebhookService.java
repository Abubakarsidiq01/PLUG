package app.plug.request;

import java.sql.Timestamp;
import java.time.Clock;
import java.time.DateTimeException;
import java.time.Duration;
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
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S3 what a signed Twilio webhook does (contract 0.7.7 twilioInbound, twilioStatusCallback).
/// Inbound: claim the MessageSid for 7 days, then grammar steps 1 to 5; STOP, START and PAUSE change
/// consent at once and PLUG queues a reply only where cases.v1 says reply_by plug. Status: forward
/// only; carrier codes suppress like STOP. Nothing here logs a number or a body.
public class SmsWebhookService {
    private static final Logger log = LoggerFactory.getLogger(SmsWebhookService.class);
    /// 21610: the recipient replied STOP at the carrier; 30004, 30005, 30006: blocked, unknown or unreachable.
    private static final Set<String> CARRIER_SUPPRESS = Set.of("21610", "30004", "30005", "30006");
    private static final Map<String, Integer> RANK = Map.of("queued", 0, "sent", 1, "delivered", 2, "undelivered", 2, "failed", 2);
    private static final Duration CLAIM = Duration.ofDays(7);
    private final JdbcTemplate jdbc;
    private final TransactionTemplate transaction;
    private final Clock clock;
    private final SupplierPhones phones;
    private final SmsKeywords keywords;

    public SmsWebhookService(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock, SupplierPhones phones, SmsKeywords keywords) {
        this.jdbc = jdbc;
        this.transaction = new TransactionTemplate(manager);
        this.clock = clock;
        this.phones = phones;
        this.keywords = keywords;
    }

    /// Returns the parse result recorded, duplicate included.
    String inbound(String messageSid, String from, String body) {
        String result = transaction.execute(ignored -> {
            Timestamp now = Timestamp.from(clock.instant());
            Timestamp expired = Timestamp.from(now.toInstant().minus(CLAIM));
            // Bounded sweep through the retention index, and an expired claim of this sid may be taken again.
            jdbc.update("DELETE FROM sms_message_claims WHERE ctid IN (SELECT ctid FROM sms_message_claims WHERE claimed_at <= ? LIMIT 100)", expired);
            jdbc.update("DELETE FROM sms_message_claims WHERE message_sid=? AND claimed_at <= ?", messageSid, expired);
            String phoneHash = phones.hash(from);
            String fromLast2 = from.matches(".*[0-9]{2}") ? from.substring(from.length() - 2) : null;
            if (jdbc.update("INSERT INTO sms_message_claims(message_sid,claimed_at) VALUES(?,?) ON CONFLICT DO NOTHING", messageSid, now) == 0) {
                // Looked up by sender so the admin message log lists the duplicate against its supplier.
                var known = jdbc.queryForList("SELECT id FROM suppliers WHERE phone_hash=?", String.class, phoneHash);
                record(known.isEmpty() ? null : known.getFirst(), "duplicate", now, fromLast2);
                return "duplicate";
            }
            var verdict = keywords.classify(body);
            String parse = verdict == null ? "no_open_context" : verdict.result();
            var rows = jdbc.queryForList("SELECT id, consent_state, consent_version, phone_last2, time_zone, paused_until <= ? AS elapsed FROM suppliers"
                    + " WHERE phone_hash=? FOR UPDATE", now, phoneHash);
            Map<String, Object> supplier = rows.isEmpty() ? null : new HashMap<>(rows.getFirst());
            String id = supplier == null ? null : (String) supplier.get("id");
            // A pause that has run out is granted again before the text is read, so PAUSE and START see the real state.
            if (supplier != null && Boolean.TRUE.equals(supplier.get("elapsed"))) {
                jdbc.update("UPDATE suppliers SET consent_state='granted', consent_changed_at=?, paused_until=NULL, updated_at=? WHERE id=?",
                        now, now, id);
                event(id, "granted", "pause_elapsed", (String) supplier.get("consent_version"), now);
                jdbc.update("DELETE FROM sms_suppressions WHERE phone_hash=? AND state='paused'", phoneHash);
                supplier.put("consent_state", "granted");
            }
            String state = supplier == null ? null : (String) supplier.get("consent_state");
            switch (parse) {
                case "stop" -> {
                    String last2 = supplier != null ? (String) supplier.get("phone_last2") : fromLast2;
                    if (last2 != null) revoke(supplier, phoneHash, last2, "sms_keyword", now);
                    if (id != null && verdict.plugReplies()) queue(id, "stop_confirm", now);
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
                        Timestamp until = Timestamp.from(now.toInstant().plus(Duration.ofHours(keywords.pauseHours)));
                        jdbc.update("UPDATE suppliers SET consent_state='paused', consent_changed_at=?, paused_until=?, updated_at=? WHERE id=?",
                                now, until, now, id);
                        event(id, "paused", "sms_keyword", (String) supplier.get("consent_version"), now);
                        suppress(id, phoneHash, (String) supplier.get("phone_last2"), "paused", "sms_keyword", until, now);
                        queue(id, "pause_confirm", now, "until", untilText(until, (String) supplier.get("time_zone")));
                    }
                }
                case "help" -> {
                    // An unknown number cannot be queued a reply: the outbox is per supplier.
                    if (id != null && verdict.plugReplies()) queue(id, "help", now, "pause", keywords.pauseHours + "h");
                }
                default -> { }
            }
            record(id, parse, now, fromLast2);
            return parse;
        });
        log.info("sms_inbound parse_result={}", result);
        return result;
    }

    void status(String messageSid, String status, String errorCode) {
        transaction.executeWithoutResult(ignored -> {
            Timestamp now = Timestamp.from(clock.instant());
            Integer rank = RANK.get(status);
            boolean carrier = errorCode != null && CARRIER_SUPPRESS.contains(errorCode);
            // The supplier row is locked before the outbox row, the same order as STOP, so the two cannot deadlock.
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
                    -- A revoked row keeps its first source and time; a later STOP or carrier code changes nothing.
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

    private void queue(String id, String template, Timestamp now) { queue(id, template, now, null, null); }

    /// P3.S9: the template placeholders go with the row; the worker renders the text at send time.
    private void queue(String id, String template, Timestamp now, String param, String value) {
        String params = param == null ? "{}" : "{\"" + param + "\":\"" + value + "\"}";
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,created_at,params,next_attempt_at) VALUES(?,?,?,'queued',?,?::jsonb,?)",
                "msg_" + UUID.randomUUID(), id, template, now, params, now);
    }

    /// templates.v1 until, like "Fri 2:15pm", in the supplier's time zone (UTC until staff record one).
    static String untilText(Timestamp until, String zone) {
        ZoneId at;
        try { at = zone == null ? ZoneOffset.UTC : ZoneId.of(zone); }
        catch (DateTimeException invalid) { at = ZoneOffset.UTC; }
        var local = until.toInstant().atZone(at);
        return DateTimeFormatter.ofPattern("EEE ", Locale.US).format(local)
                + DateTimeFormatter.ofPattern("h:mma", Locale.US).format(local).toLowerCase(Locale.US);
    }

    private void record(String supplierId, String parse, Timestamp now, String phoneLast2) {
        jdbc.update("INSERT INTO sms_inbound_log(id,supplier_id,parse_result,created_at,phone_last2) VALUES(?,?,?,?,?)",
                "msg_" + UUID.randomUUID(), supplierId, parse, now, phoneLast2);
    }

    @Override public String toString() { return "SmsWebhookService"; }
}
