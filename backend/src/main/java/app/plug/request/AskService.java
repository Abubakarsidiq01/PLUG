package app.plug.request;

import app.plug.livecheck.LiveCheckPolicy;
import app.plug.livecheck.LivePlaceReader;
import app.plug.livecheck.PlaceWebFeed;

import app.plug.foundation.ApiException;
import app.plug.request.RequestPayloads.Answer;
import app.plug.request.RequestPayloads.AskBody;
import app.plug.request.RequestPayloads.AskResult;
import app.plug.request.RequestPayloads.Clarification;
import app.plug.request.RequestPayloads.Create;
import app.plug.request.RequestPayloads.PlaceProgress;
import app.plug.request.RequestPayloads.PlaceQuestion;
import app.plug.security.PlugPrincipal;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.UUID;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// Ask applies policy before classification. Service asks reuse the request pipeline.
/// Approved place matches can read existing evidence but never trigger outreach.
public class AskService {
    /// How long a place question stays open before it is Unknown.
    static final Duration PLACE_WINDOW = Duration.ofMinutes(10);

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

    public AskResult clarify(PlugPrincipal caller, String id, String key, Answer answer) {
        if (IntentAdapter.PLACE_OPTION.value().equals(answer.value())) {
            requests.requireCaller(caller);
            jdbc.queryForList("SELECT text FROM asks WHERE id=? AND user_id=?", String.class, id, caller.userId())
                    .forEach(text -> refusePrivatePlace(caller, text));
        }
        var plan = transaction.execute(ignored -> {
            var current = lockAnswer(caller, id, key, answer);
            if (current.completed() != null || !IntentAdapter.PLACE_OPTION.value().equals(answer.value())) return current;
            // Place answers are local. Resolve them in this transaction as before.
            String text = current.input().text();
            var place = new IntentAdapter.Result(IntentAdapter.AskType.PLACE_QUESTION, null, null, null,
                    IntentAdapter.placeName(text));
            return new AnswerPlan(finishAnswer(caller, id, key, answer, text, place), null);
        });
        if (plan.completed() != null) return plan.completed();

        // The model can take seconds. Release both row locks and the connection while it runs.
        var extracted = intent.extract(plan.input());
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
        var row = jdbc.queryForMap("SELECT text,latitude,longitude,location_precision,time_zone,clarification_id,"
                + " clarification_options::text AS options FROM asks WHERE id=?", id);
        if (!answer.clarificationId().equals(row.get("clarification_id"))) throw staleAnswer();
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
        if ("place_question".equals(type)) return new AskResult(id, type, null, place((String) row.get("place_question_id")), null, created);
        Clarification question = new Clarification((String) row.get("clarification_id"), "ask",
                "What would you like PLUG to do?", requests.decodeOptions((String) row.get("options")));
        return new AskResult(id, null, null, null, question, created);
    }

    private PlaceQuestion place(String id) {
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
                        !deadline.isAfter(now) && rs.getInt("answered") == 0 && "unknown".equals(rs.getString("status")));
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
