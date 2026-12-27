package app.plug.admin;

import app.plug.request.MatchService;
import app.plug.request.ProviderService;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.annotation.JsonInclude;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import org.slf4j.MDC;
import org.springframework.jdbc.core.JdbcTemplate;

/// Owner-only fan-out history per request (contract 0.7.4/0.7.5 listRequestMatches, P3-admin-matches).
/// Per-staff rate limits run before the owner role check and any id lookup; responses hold no ask text,
/// coordinates, or asker identity, and every successful read is written to audit_events.
public class AdminMatchesService {
    public static final int READS_PER_MINUTE = 30;
    static final Duration SILENCE_WINDOW = Duration.ofMinutes(5);

    @JsonInclude(JsonInclude.Include.NON_NULL)
    public record AdminMatch(
            String channel,
            String recipientId,
            int wave,
            Double rankScore,
            Integer distanceM,
            String outcome,
            String offerId,
            Instant at) {
        @Override public String toString() { return "AdminMatch[redacted]"; }
    }

    public record AdminMatchHistory(
            String requestId,
            String status,
            int contacted,
            int cap,
            List<AdminMatch> matches) {
        @Override public String toString() { return "AdminMatchHistory[redacted]"; }
    }

    private final JdbcTemplate jdbc;
    private final Clock clock;
    private final ProviderService providers;

    public AdminMatchesService(JdbcTemplate jdbc, Clock clock, ProviderService providers) {
        this.jdbc = jdbc;
        this.clock = clock;
        this.providers = providers;
    }

    public AdminMatchHistory history(PlugPrincipal caller, String requestId) {
        providers.requireOwner(caller, "admin-request-matches", READS_PER_MINUTE);
        if (requestId == null || requestId.length() > 64 || !requestId.matches("req_[A-Za-z0-9-]+")) {
            throw ApiException.notFound("That request was not found.");
        }
        List<String> statuses = jdbc.queryForList("SELECT status FROM requests WHERE id=?", String.class, requestId);
        if (statuses.isEmpty()) throw ApiException.notFound("That request was not found.");
        String status = statuses.getFirst();
        Integer rawContacted = jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=?",
                Integer.class, requestId);
        int contacted = Math.min(rawContacted == null ? 0 : rawContacted, MatchService.ABSOLUTE_CAP);
        Instant now = clock.instant();
        List<AdminMatch> matches = jdbc.query("""
                SELECT * FROM (
                    SELECT m.channel,
                           COALESCE(m.supplier_id, m.provider_id) AS recipient_id,
                           m.wave,
                           m.rank_score::double precision AS rank_score,
                           LEAST(GREATEST(m.distance_m, 0), 80000) AS distance_m,
                           m.notified_at AS initial_at,
                           m.declined_at,
                           m.replied_at,
                           m.hint_count,
                           m.silence_checked_at,
                           m.context_closed_at,
                           ro.id AS offer_id,
                           ro.observed_at AS offer_at,
                           rr.status AS res_status,
                           rr.created_at AS res_created_at,
                           rr.confirmed_at AS res_confirmed_at,
                           rr.ended_at AS res_ended_at,
                           so.status AS outbox_status,
                           so.created_at AS outbox_created_at,
                           so.updated_at AS outbox_updated_at,
                           NULL::text AS skip_reason
                      FROM request_matches m
                      LEFT JOIN LATERAL (
                            SELECT ro.id, ro.observed_at
                              FROM request_offers ro
                             WHERE ro.request_id = m.request_id
                               AND ((m.channel = 'app' AND ro.provider_id = m.provider_id)
                                 OR (m.channel = 'sms' AND ro.supplier_id = m.supplier_id))
                             ORDER BY ro.observed_at DESC, ro.id DESC
                             LIMIT 1
                      ) ro ON TRUE
                      LEFT JOIN LATERAL (
                            SELECT rr.status, rr.created_at, rr.confirmed_at, rr.ended_at
                              FROM request_reservations rr
                             WHERE rr.offer_id = ro.id
                             ORDER BY rr.created_at DESC, rr.id DESC
                             LIMIT 1
                      ) rr ON TRUE
                      LEFT JOIN LATERAL (
                            SELECT out.status, out.created_at, out.updated_at
                              FROM sms_outbox out
                             WHERE out.request_id = m.request_id
                               AND out.supplier_id = m.supplier_id
                               AND out.template = 'outreach'
                             ORDER BY out.created_at DESC, out.id DESC
                             LIMIT 1
                      ) so ON m.channel = 'sms'
                     WHERE m.request_id = ?
                    UNION ALL
                    SELECT s.channel,
                           s.recipient_id,
                           s.wave,
                           s.rank_score::double precision AS rank_score,
                           s.distance_m,
                           s.skipped_at AS initial_at,
                           NULL::timestamptz AS declined_at,
                           NULL::timestamptz AS replied_at,
                           0::smallint AS hint_count,
                           NULL::timestamptz AS silence_checked_at,
                           NULL::timestamptz AS context_closed_at,
                           NULL::text AS offer_id,
                           NULL::timestamptz AS offer_at,
                           NULL::text AS res_status,
                           NULL::timestamptz AS res_created_at,
                           NULL::timestamptz AS res_confirmed_at,
                           NULL::timestamptz AS res_ended_at,
                           NULL::text AS outbox_status,
                           NULL::timestamptz AS outbox_created_at,
                           NULL::timestamptz AS outbox_updated_at,
                           s.reason AS skip_reason
                      FROM request_match_skips s
                     WHERE s.request_id = ?
                ) combined
                 ORDER BY wave ASC, initial_at ASC, rank_score DESC NULLS LAST, recipient_id ASC
                 LIMIT 64
                """, (rs, rowNum) -> mapRow(rs, now), requestId, requestId);

        jdbc.update("INSERT INTO audit_events(occurred_at,actor_id,actor_role,action,resource,resource_id,reason,request_id)"
                + " VALUES(?,?,'admin','admin.read','request_matches',?,NULL,?)",
                Timestamp.from(now), caller.userId(), requestId, MDC.get("request_id"));

        return new AdminMatchHistory(requestId, status, contacted, MatchService.ABSOLUTE_CAP, matches);
    }

    private static AdminMatch mapRow(java.sql.ResultSet rs, Instant now) throws java.sql.SQLException {
        String channel = rs.getString("channel");
        String recipientId = rs.getString("recipient_id");
        int wave = rs.getInt("wave");
        Double rankScore = rs.getObject("rank_score") == null ? null : rs.getDouble("rank_score");
        Integer distanceM = rs.getObject("distance_m") == null ? null : rs.getInt("distance_m");
        Instant notifiedAt = rs.getTimestamp("initial_at").toInstant();

        String skipReason = rs.getString("skip_reason");
        if (skipReason != null) {
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, skipReason, null, notifiedAt);
        }

        String offerId = rs.getString("offer_id");
        String resStatus = rs.getString("res_status");
        if (resStatus != null) {
            String outcome = switch (resStatus) {
                case "confirmed" -> "confirmed";
                case "released" -> "released";
                case "timed_out" -> "timed_out";
                default -> "selected";
            };
            Timestamp confirmedAt = rs.getTimestamp("res_confirmed_at");
            Timestamp endedAt = rs.getTimestamp("res_ended_at");
            Timestamp createdAt = rs.getTimestamp("res_created_at");
            Instant at = switch (outcome) {
                case "confirmed" -> confirmedAt != null ? confirmedAt.toInstant() : createdAt.toInstant();
                case "released", "timed_out" -> endedAt != null ? endedAt.toInstant() : createdAt.toInstant();
                default -> createdAt.toInstant();
            };
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, outcome, offerId, at);
        }

        if (offerId != null) {
            Instant offerAt = rs.getTimestamp("offer_at").toInstant();
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, "offered", offerId, offerAt);
        }

        Timestamp declinedAt = rs.getTimestamp("declined_at");
        if (declinedAt != null) {
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, "declined", null, declinedAt.toInstant());
        }

        String outboxStatus = rs.getString("outbox_status");
        if ("suppressed".equals(outboxStatus)) {
            Timestamp outUpdated = rs.getTimestamp("outbox_updated_at");
            Timestamp outCreated = rs.getTimestamp("outbox_created_at");
            Instant at = outUpdated != null ? outUpdated.toInstant()
                    : (outCreated != null ? outCreated.toInstant() : notifiedAt);
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, "suppressed", null, at);
        }

        Timestamp repliedAt = rs.getTimestamp("replied_at");
        int hintCount = rs.getInt("hint_count");
        if (repliedAt == null && hintCount > 0) {
            Timestamp closed = rs.getTimestamp("context_closed_at");
            Timestamp silenceChecked = rs.getTimestamp("silence_checked_at");
            Instant at = closed != null ? closed.toInstant()
                    : (silenceChecked != null ? silenceChecked.toInstant() : notifiedAt);
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, "unparseable", null, at);
        }

        Timestamp silenceChecked = rs.getTimestamp("silence_checked_at");
        if (repliedAt == null && (silenceChecked != null || !notifiedAt.plus(SILENCE_WINDOW).isAfter(now))) {
            Instant at = silenceChecked != null ? silenceChecked.toInstant() : notifiedAt.plus(SILENCE_WINDOW);
            return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, "silent", null, at);
        }

        return new AdminMatch(channel, recipientId, wave, rankScore, distanceM, "contacted", null, notifiedAt);
    }
}
