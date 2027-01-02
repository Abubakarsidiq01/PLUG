package app.plug.request;

import app.plug.livecheck.LiveCheckPolicy;
import app.plug.livecheck.LivePlaceReader;
import app.plug.livecheck.PlaceWebFeed;

import app.plug.foundation.ApiException;
import app.plug.request.RequestPayloads.Answer;
import app.plug.request.RequestPayloads.AskBody;
import app.plug.request.RequestPayloads.AskList;
import app.plug.request.RequestPayloads.AskResult;
import app.plug.request.RequestPayloads.AskSummary;
import app.plug.request.RequestPayloads.Clarification;
import app.plug.request.RequestPayloads.Create;
import app.plug.request.RequestPayloads.PlaceProgress;
import app.plug.request.RequestPayloads.PlaceQuestion;
import app.plug.security.PlugPrincipal;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// Ask applies policy before classification. Service asks reuse the request pipeline.
/// Approved place matches can read existing evidence but never trigger outreach.
public class AskService {
    /// How long a place question stays open before it is Unknown.
    static final Duration PLACE_WINDOW = Duration.ofMinutes(10);
    /// How long an ask waits for its ask-type answer, counted from created_at.
    private static final Duration ANSWER_WINDOW = Duration.ofMinutes(30);

    private final JdbcTemplate jdbc;
    private final TransactionTemplate transaction;
    private final Clock clock;
    private final IntentAdapter intent;
    private final RestrictedIntentPolicy policy;
    private final RequestService requests;
    private final LivePlaceReader livePlaces;

    public AskService(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock,
            IntentAdapter intent, RestrictedIntentPolicy policy, RequestService requests, boolean liveChecks, PlaceWebFeed webFeed) {
        this.livePlaces = liveChecks ? new LivePlaceReader(jdbc, webFeed) : null;
        this.jdbc = jdbc;
        this.transaction = new TransactionTemplate(manager);
        this.clock = clock;
        this.intent = intent;
        this.policy = policy;
        this.requests = requests;
    }

    public AskResult create(PlugPrincipal caller, String key, AskBody body) {
        requests.requireCaller(caller);
        requests.requireConsent(caller);
        requests.refuseRestricted(caller, body.text());
        AskResult prior = requests.prepareCreate(caller, "ask", key, body, AskResult.class);
        if (prior != null) return prior;
        // Classified outside the transaction: the model call holds no row lock, and a refusal's
        // audit event is written on its own so a rollback can never erase it.
        IntentAdapter.Result result;
        try {
            result = intent.classify(body.text(), body.location(), body.timeZone(), caller.userId());
        } catch (IntentAdapter.Refused refused) {
            requests.refuse(caller, refused.rule());
            throw refused;
        }
        if (result.askType() == IntentAdapter.AskType.PLACE_QUESTION) refusePrivatePlace(caller, body.text());
        return transaction.execute(ignored -> {
            requests.lockAccount(caller);
            requests.requireConsent(caller);
            AskResult replay = requests.replay(caller, "ask", key, body, AskResult.class);
            if (replay != null) return replay;
            String id = "ask_" + UUID.randomUUID();
            Instant now = clock.instant();
            var location = body.location().rounded();
            jdbc.update("INSERT INTO asks(id,user_id,text,latitude,longitude,location_precision,time_zone,created_at,updated_at)"
                    + " VALUES(?,?,?,?,?,?,?,?,?)", id, caller.userId(), body.text(), location.latitude(),
                    location.longitude(), location.precision(), body.timeZone(), time(now), time(now));
            resolve(caller, id, body.text(), result);
            AskResult created = read(caller, id);
            requests.remember(caller, "ask", key, body, created);
            return created;
        });
    }

    public AskResult get(PlugPrincipal caller, String id) {
        return transaction.execute(ignored -> { lockOwned(caller, id); return read(caller, id); });
    }

    /// The caller's asks as GET /v1/asks/{id} would settle them now, whether or not the worker has run.
    /// It writes nothing. A place question is open until its window ends, and an unclassified ask until
    /// ANSWER_WINDOW ends.
    private static final String OWN_ASKS = """
            SELECT id,ask_type,text,place_question_id,created_at,state FROM (
                SELECT a.id, a.ask_type, a.text, a.place_question_id, a.created_at, s.state,
                       CASE WHEN a.place_question_id IS NOT NULL THEN CASE WHEN p.expires_at>? THEN 'active' ELSE 'past' END
                            WHEN s.state IN ('completed','expired') THEN 'past'
                            WHEN s.state='canceled' THEN 'canceled'
                            ELSE 'active' END AS scope
                FROM asks a
                LEFT JOIN place_questions p ON p.id=a.place_question_id
                LEFT JOIN requests r ON r.id=a.request_id
                LEFT JOIN\s""" + RequestService.LATEST_RESERVATION + """
                LEFT JOIN request_offers o ON o.id=v.offer_id AND o.request_id=r.id
                CROSS JOIN LATERAL (SELECT EXISTS (
                    SELECT 1 FROM request_offers live WHERE live.request_id=r.id AND\s""" + RequestService.choosable("live") + """
                      AND (r.status<>'user_selected' OR live.id IS DISTINCT FROM v.offer_id)) AS live) offers
                CROSS JOIN LATERAL (SELECT CASE
                    WHEN p.id IS NOT NULL THEN p.status
                    WHEN r.id IS NULL THEN CASE WHEN a.created_at<=? THEN 'expired' ELSE 'draft' END
                    WHEN r.status='user_selected' AND v.status='pending' AND v.confirm_by<=?
                        THEN CASE WHEN offers.live AND r.expires_at>? THEN 'ranked' ELSE 'expired' END
                    WHEN r.status='confirmed' AND v.status='confirmed' AND NOT v.outcome_required
                        AND o.available_at + interval '3 hours'<=? THEN 'completed'
                    WHEN r.status='ranked' AND NOT offers.live THEN 'expired'
                    WHEN r.status IN ('draft','submitted','routed','awaiting_responses','ranked') AND r.expires_at<=? THEN 'expired'
                    ELSE r.status END AS state) s
                WHERE a.user_id=? AND NOT coalesce(o.source<>'seed' AND\s""" + RequestService.LISTED_BOOKING + """
            ,false)) own WHERE scope=?""";

    public AskList list(PlugPrincipal caller, String rawScope, String rawLimit, String cursor) {
        requests.requireCaller(caller);
        requests.limit(requests.limiter, "asks:" + caller.userId(), 60);
        String scope = rawScope == null ? "active" : rawScope;
        if (!List.of("active", "past", "canceled").contains(scope)) {
            throw ApiException.validation("scope", "invalid", "Use active, past or canceled.");
        }
        int pageSize = RequestService.pageSize(rawLimit);
        Instant instant = clock.instant();
        Timestamp now = time(instant);
        List<Object> params = new ArrayList<>(List.of(now, now, time(instant.minus(ANSWER_WINDOW)), now, now, now, now,
                caller.userId(), now, now, scope));
        return transaction.execute(ignored -> {
            requests.lockAccount(caller);
            String seek = "";
            if (cursor != null) {
                if (!cursor.matches("ask_[A-Za-z0-9-]{1,60}")) throw invalidCursor();
                // The boundary is the ask's own time, so a state change between pages cannot move it.
                params.add(jdbc.queryForList("SELECT created_at FROM asks WHERE id=? AND user_id=?", Timestamp.class,
                        cursor, caller.userId()).stream().findFirst().orElseThrow(AskService::invalidCursor));
                params.add(cursor);
                seek = " AND (created_at,id) < (?,?)";
            }
            params.add(pageSize + 1);
            // shortcut: up to two small reads per place question on the page, batch them if a page gets slow.
            // A sparse scope reads all of that person's asks to fill a page, store the state if someone has thousands.
            List<AskSummary> items = new ArrayList<>(jdbc.query(OWN_ASKS + seek + " ORDER BY created_at DESC,id DESC LIMIT ?",
                    (rs, n) -> new AskSummary(rs.getString("id"), rs.getString("ask_type"), rs.getString("text"),
                            rs.getString("place_question_id") == null ? rs.getString("state")
                                    : place(rs.getString("place_question_id"), false).status(),
                            rs.getTimestamp("created_at").toInstant()), params.toArray()));
            boolean more = items.size() > pageSize;
            if (more) items.removeLast();
            return new AskList(items, more ? items.getLast().askId() : null);
        });
    }

    private static ApiException invalidCursor() {
        return ApiException.validation("cursor", "invalid", "Refresh your asks to start again.");
    }

    public AskResult clarify(PlugPrincipal caller, String id, String key, Answer answer) {
        boolean place = IntentAdapter.PLACE_OPTION.value().equals(answer.value());
        if (place) {
            requests.requireCaller(caller);
            jdbc.queryForList("SELECT text FROM asks WHERE id=? AND user_id=?", String.class, id, caller.userId())
                    .forEach(text -> refusePrivatePlace(caller, text));
        }
        var plan = transaction.execute(ignored -> lockAnswer(caller, id, key, answer));
        if (plan.completed() != null) return plan.completed();
        requests.limitCaller(caller, "clarify:" + caller.userId(), 10, 4);

        // The model can take seconds. Release both row locks and the connection while it runs.
        IntentAdapter.Result extracted;
        try {
            extracted = place ? intent.placeAnswer(plan.input()) : intent.extract(plan.input());
        } catch (IntentAdapter.Refused refused) {
            requests.refuse(caller, refused.rule());
            throw refused;
        }
        return transaction.execute(ignored -> {
            var current = lockAnswer(caller, id, key, answer);
            if (current.completed() != null) return current.completed();
            if (!plan.input().equals(current.input())) throw staleAnswer();
            return finishAnswer(caller, id, key, answer, current.input().text(), extracted);
        });
    }

    private record AnswerPlan(AskResult completed, Create input) {}

    private AnswerPlan lockAnswer(PlugPrincipal caller, String id, String key, Answer answer) {
        requests.lockAccount(caller);
        requests.requireConsent(caller);
        lockOwned(caller, id);
        AskResult replay = requests.replay(caller, "ask-clarify:" + id, key, answer, AskResult.class);
        if (replay != null) return new AnswerPlan(replay, null);
        var row = jdbc.queryForMap("SELECT text,latitude,longitude,location_precision,time_zone,created_at,clarification_id,"
                + " clarification_options::text AS options FROM asks WHERE id=?", id);
        if (!answer.clarificationId().equals(row.get("clarification_id"))) throw staleAnswer();
        if (!clock.instant().isBefore(((Timestamp) row.get("created_at")).toInstant().plus(ANSWER_WINDOW))) {
            throw requests.stateConflict("clarification_id", "not_awaiting_clarification", "This ask expired. Ask again.");
        }
        if (requests.decodeOptions((String) row.get("options")).stream().noneMatch(o -> o.value().equals(answer.value()))) {
            throw ApiException.validation("value", "not_an_option", "Choose one of the offered options.");
        }
        var location = new RequestPayloads.Location((Double) row.get("latitude"), (Double) row.get("longitude"),
                (String) row.get("location_precision"));
        return new AnswerPlan(null, new Create((String) row.get("text"), answer.value(), null, null, null, null,
                location, (String) row.get("time_zone")));
    }

    private ApiException staleAnswer() {
        return requests.stateConflict("clarification_id", "not_awaiting_clarification", "This ask is not awaiting that answer.");
    }

    private AskResult finishAnswer(PlugPrincipal caller, String id, String key, Answer answer, String text,
            IntentAdapter.Result extracted) {
        jdbc.update("UPDATE asks SET clarification_id=NULL,clarification_options=NULL,updated_at=? WHERE id=?",
                time(clock.instant()), id);
        resolve(caller, id, text, extracted);
        AskResult result = read(caller, id);
        requests.remember(caller, "ask-clarify:" + id, key, answer, result);
        return result;
    }

    private void resolve(PlugPrincipal caller, String id, String text, IntentAdapter.Result result) {
        Instant now = clock.instant();
        switch (result.askType()) {
            case PLACE_QUESTION -> {
                String questionId = "plq_" + UUID.randomUUID();
                var row = jdbc.queryForMap("SELECT latitude,longitude FROM asks WHERE id=?", id);
                jdbc.update("INSERT INTO place_questions(id,user_id,text,place_name,status,latitude,longitude,created_at,expires_at)"
                        + " VALUES(?,?,?,?,'unknown',?,?,?,?)", questionId, caller.userId(), text, result.placeName(),
                        row.get("latitude"), row.get("longitude"), time(now), time(now.plus(PLACE_WINDOW)));
                jdbc.update("UPDATE asks SET ask_type='place_question',place_question_id=?,updated_at=? WHERE id=?",
                        questionId, time(now), id);
            }
            case SERVICE_REQUEST -> {
                var request = requests.insert(caller, text, result);
                jdbc.update("UPDATE asks SET ask_type='service_request',request_id=?,updated_at=? WHERE id=?",
                        request.requestId(), time(now), id);
            }
            case UNCLEAR -> jdbc.update("UPDATE asks SET clarification_id=?,clarification_options=?::jsonb,updated_at=? WHERE id=?",
                    "cla_" + UUID.randomUUID(), requests.encode(result.clarificationOptions()), time(now), id);
        }
    }

    /// A place question must be about a public place, with no exception path (§19A.1).
    private void refusePrivatePlace(PlugPrincipal caller, String text) {
        policy.placeRefusal(text).ifPresent(rule -> requests.refuse(caller, rule));
    }

    private AskResult read(PlugPrincipal caller, String id) {
        var row = jdbc.queryForMap("SELECT ask_type,request_id,place_question_id,clarification_id,clarification_options::text"
                + " AS options,created_at FROM asks WHERE id=?", id);
        Instant created = ((Timestamp) row.get("created_at")).toInstant();
        String type = (String) row.get("ask_type");
        if ("service_request".equals(type)) {
            return new AskResult(id, type, requests.get(caller, (String) row.get("request_id")), null, null, created);
        }
        if ("place_question".equals(type)) return new AskResult(id, type, null, place((String) row.get("place_question_id"), true), null, created);
        Clarification question = new Clarification((String) row.get("clarification_id"), "ask",
                "What would you like PLUG to do?", requests.decodeOptions((String) row.get("options")));
        return new AskResult(id, null, null, null, question, created);
    }

    /// Lists pass allowWeb false: only an opened question may cost a web lookup.
    private PlaceQuestion place(String id, boolean allowWeb) {
        return jdbc.queryForObject("SELECT text,place_name,status,notified,opened,answered,created_at,expires_at"
                + " FROM place_questions WHERE id=?", (rs, n) -> {
            String text = rs.getString("text");
            String name = rs.getString("place_name");
            var context = livePlaces == null ? null : livePlaces.match(text).orElse(null);
            LiveCheckPolicy.Answer answer = null;
            PlaceWebFeed.WebAnswer web = null;
            Instant now = clock.instant();
            Instant deadline = rs.getTimestamp("expires_at").toInstant();
            if (context != null && context.places().size() == 1) {
                var selected = context.places().getFirst();
                name = selected.name();
                var evidence = livePlaces.evidence(selected.placeId(), context.topic(), now,
                        allowWeb && !deadline.isAfter(now) && rs.getInt("answered") == 0 && "unknown".equals(rs.getString("status")));
                answer = evidence.answer();
                web = evidence.webAnswer();
            }
            // Progress counts only outreach from this Ask, never earlier public reports.
            return new PlaceQuestion(id, text, name, answer == null ? rs.getString("status") : "answered",
                    new PlaceProgress(rs.getInt("notified"), rs.getInt("opened"), rs.getInt("answered")), answer, web,
                    rs.getTimestamp("created_at").toInstant(), deadline, context);
        }, id);
    }

    private void lockOwned(PlugPrincipal caller, String id) {
        requests.requireCaller(caller);
        if (id.length() > 64 || !id.matches("ask_[A-Za-z0-9-]+") || jdbc.queryForList(
                "SELECT id FROM asks WHERE id=? AND user_id=? FOR UPDATE", id, caller.userId()).isEmpty()) {
            throw ApiException.notFound("Ask not found.");
        }
    }


    private static Timestamp time(Instant instant) { return Timestamp.from(instant); }
}
