package app.plug.request;

import app.plug.supply.sms.SmsWebhookService;

import app.plug.reputation.ReputationLedger;
import app.plug.reputation.TrustScore;

import app.plug.foundation.ApiException;
import app.plug.foundation.FixedWindowLimiter;
import app.plug.foundation.RateWindow;
import app.plug.security.PlugPrincipal;
import app.plug.request.RequestPayloads.Answer;
import app.plug.request.RequestPayloads.Clarification;
import app.plug.request.RequestPayloads.Constraints;
import app.plug.request.RequestPayloads.Create;
import app.plug.request.RequestPayloads.Location;
import app.plug.request.RequestPayloads.Offer;
import app.plug.request.RequestPayloads.Offers;
import app.plug.request.RequestPayloads.Option;
import app.plug.request.RequestPayloads.Place;
import app.plug.request.RequestPayloads.Progress;
import app.plug.request.RequestPayloads.Reservation;
import app.plug.request.RequestPayloads.Resource;
import app.plug.request.RequestPayloads.Selection;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.HexFormat;
import java.util.List;
import java.util.UUID;
import org.slf4j.MDC;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

@Service
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
public class RequestService implements app.plug.identity.LiveWork {
    private final JdbcTemplate jdbc;
    private final TransactionTemplate transaction;
    private final ObjectMapper mapper;
    private final Clock clock;
    private final IntentAdapter intent;
    private final RestrictedIntentPolicy policy;
    private final MatchService matches;
    private final String consent;
    final TrustScore scores;
    @Value("${plug.verified-outcomes.enabled:true}")
    private boolean verifiedOutcomes;
    @Value("${plug.demo-suppliers.enabled:true}")
    private boolean demoSuppliers;
    private ReputationLedger reputation;

    @org.springframework.beans.factory.annotation.Autowired(required = false)
    void setReputation(ReputationLedger ledger) { this.reputation = ledger; }
    private RoutedRequestHook routedHook;
    @org.springframework.beans.factory.annotation.Autowired(required = false)
    void setRoutedHook(RoutedRequestHook hook) { this.routedHook = hook; }

    public void refreshReputation(String provider, String cause) {
        if (reputation != null && provider != null && provider.startsWith("usr_")) reputation.refresh(provider, cause);
    }
    final FixedWindowLimiter limiter = new FixedWindowLimiter(4096);
    // Dedicated limiter for guest callers so guest traffic cannot fill the member bucket.
    final FixedWindowLimiter guestLimiter = new FixedWindowLimiter(4096);
    final RateWindow window;
    public RequestService(JdbcTemplate jdbc, PlatformTransactionManager manager, ObjectMapper mapper, RequestClock clock,
            IntentAdapter intent, RestrictedIntentPolicy policy, MatchService matches, RateWindow window,
            @Value("${plug.identity.consent-version}") String consent) {
        this.jdbc = jdbc;
        this.transaction = new TransactionTemplate(manager);
        this.mapper = mapper;
        this.clock = clock.clock();
        this.intent = intent;
        this.policy = policy;
        this.matches = matches;
        this.consent = consent;
        this.window = window;
        this.scores = new TrustScore(jdbc, this.clock);
    }
    // Retry-After is the time left on this caller's bucket, not the whole window.
    void limit(FixedWindowLimiter bucket, String key, int maximum) {
        if (!bucket.tryConsume(key, maximum, window.length())) {
            throw ApiException.rateLimited((int) bucket.secondsUntilReset(key, window.length()));
        }
    }
    public void limitCaller(PlugPrincipal caller, String key, int memberMaximum, int guestMaximum) {
        boolean member = caller.hasScope(PlugPrincipal.SCOPE_MEMBER);
        limit(member ? limiter : guestLimiter, key, member ? memberMaximum : guestMaximum);
    }
    public Resource create(PlugPrincipal caller, String key, Create input) {
        requireCaller(caller);
        requireConsent(caller);
        refuseRestricted(caller, input.text());
        Resource prior = prepareCreate(caller, "create", key, input, Resource.class);
        if (prior != null) return prior;
        // A slow provider must not hold the account lock or a database connection.
        IntentAdapter.Result extracted;
        try {
            extracted = intent.extract(input, caller.userId());
        } catch (IntentAdapter.Refused refused) {
            refuse(caller, refused.rule());
            throw refused;
        }
        return transaction.execute(ignored -> {
            lockAccount(caller);
            requireConsent(caller);
            Resource replay = replay(caller, "create", key, input, Resource.class);
            if (replay != null) return replay;
            Resource result = insert(caller, input.text(), extracted);
            remember(caller, "create", key, input, result);
            return result;
        });
    }
    /// Cheap admission before external classification. The final transaction checks replay
    /// again: concurrent retries may both classify, but can only persist one result.
    <T> T prepareCreate(PlugPrincipal caller, String operation, String key, Object input, Class<T> type) {
        return transaction.execute(ignored -> {
            lockAccount(caller);
            requireConsent(caller);
            T prior = replay(caller, operation, key, input, type);
            if (prior != null) return prior;
            limitCaller(caller, caller.userId(), 10, 4);
            return null;
        });
    }
    /// The restricted-intent policy runs first, before any extraction (manual v4 §19A.1).
    /// A refused ask creates nothing but its audit event, whose reason names the rule.
    void refuseRestricted(PlugPrincipal caller, String text) {
        var refusal = policy.refusal(text);
        if (refusal.isPresent()) refuse(caller, refusal.get());
    }
    void refuse(PlugPrincipal caller, String rule) {
        limit(limiter, caller.userId(), 10);
        jdbc.update("INSERT INTO audit_events(actor_id,actor_role,action,resource,resource_id,reason,request_id)"
                + " VALUES(?,?,'request.restricted','request','none',?,?)",
                caller.userId(), "customer", "restricted_intent:" + rule, MDC.get("request_id"));
        throw ApiException.requestError(422, "restricted_intent", null, null, "PLUG can't help with this request.");
    }
    /// Creates the request inside the caller's transaction. Used by POST /v1/requests and by
    /// the ask entry point, so both produce exactly the same request.
    Resource insert(PlugPrincipal caller, String text, IntentAdapter.Result extracted) {
        {
            Constraints constraints = extracted.constraints();
            Instant now = clock.instant();
            String id = "req_" + UUID.randomUUID();
            String clarification = constraints.category() == null ? "cla_" + UUID.randomUUID() : null;
            Instant expires = constraints.neededBy() == null ? now.plus(Duration.ofMinutes(30)) : constraints.neededBy();
            jdbc.update("INSERT INTO requests(id,user_id,text,status,clarification_id,clarification_options,"
                    + "created_at,updated_at,expires_at) VALUES(?,?,?,?,?,?::jsonb,?,?,?)", id, caller.userId(), text,
                    clarification == null ? "submitted" : "draft", clarification,
                    clarification == null ? null : encode(extracted.clarificationOptions()), time(now), time(now), time(expires));
            jdbc.update("INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,"
                    + "budget_cents,currency,needed_by,max_distance_m,latitude,longitude,precision) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", id,
                    constraints.category(), constraints.serviceName(), constraints.skillTags().toArray(String[]::new),
                    constraints.licenceRequired(),
                    constraints.budgetCents(), constraints.currency(), time(constraints.neededBy()),
                    constraints.maxDistanceM(), constraints.location().latitude(), constraints.location().longitude(),
                    constraints.location().precision());
            return read(id);
        }
    }
    public Resource get(PlugPrincipal caller, String id) {
        return transaction.execute(ignored -> { lockOwned(caller, id); return expireAndRead(id); });
    }
    public Resource clarify(PlugPrincipal caller, String id, String key, Answer answer) {
        Resource waiting = transaction.execute(ignored -> lockDraft(caller, id, key, answer));
        if (!waiting.status().equals("draft")) return waiting;
        limitCaller(caller, "clarify:" + caller.userId(), 10, 4);
        // The model can take seconds. Release both row locks and the connection while it runs.
        try {
            intent.check(waiting.text());
        } catch (IntentAdapter.Refused refused) {
            refuse(caller, refused.rule());
            throw refused;
        }
        return transaction.execute(ignored -> {
            // Answered, canceled or expired meanwhile: replay or refuse, as for any late answer.
            Resource current = lockDraft(caller, id, key, answer);
            if (!current.status().equals("draft")) return current;
            var skill = intent.vocabulary().get(answer.value());
            jdbc.update("UPDATE request_constraints SET category=?,service_name=?,skill_tags=?,licence_required=? WHERE request_id=?",
                    skill.tag(), skill.display(), new String[] {skill.tag()}, skill.requiresLicence(), id);
            transition(id, "submitted", null);
            Resource result = read(id);
            remember(caller, "clarify:" + id, key, answer, result);
            return result;
        });
    }
    /// The draft this answer fits, or the submitted request an earlier use of the key produced.
    private Resource lockDraft(PlugPrincipal caller, String id, String key, Answer answer) {
        // Account first is the common lock ordering for all idempotency writers.
        lockAccount(caller);
        requireConsent(caller);
        lockOwned(caller, id);
        Resource replay = replay(caller, "clarify:" + id, key, answer, Resource.class);
        if (replay != null) return replay;
        Resource current = expireAndRead(id);
        if (!current.status().equals("draft") || !current.clarification().clarificationId().equals(answer.clarificationId())) {
            throw stateConflict("clarification_id", "not_awaiting_clarification", "This request is not awaiting that clarification.");
        }
        if (current.clarification().options().stream().noneMatch(option -> option.value().equals(answer.value()))
                || !intent.vocabulary().contains(answer.value())) {
            throw ApiException.validation("value", "not_an_option", "Choose one of the offered options.");
        }
        return current;
    }
    public Resource cancel(PlugPrincipal caller, String id) {
        return cancel(caller, id, null);
    }
    public Resource cancel(PlugPrincipal caller, String id, String expectedState) {
        return transaction.execute(ignored -> {
            lockOwned(caller, id);
            if (expectedState != null && !List.of("none", "pending", "confirmed").contains(expectedState)) {
                throw ApiException.validation("If-Booking-State", "invalid", "Use none, pending or confirmed.");
            }
            Resource current = expireAndRead(id);
            if (current.status().equals("canceled")) return current;
            if (!RequestStateMachine.allows(current.status(), "canceled", false)) {
                throw stateConflict("request_id", "not_cancelable", "This request can no longer be canceled.");
            }
            if (current.status().equals("confirmed") && jdbc.queryForObject("SELECT EXISTS(SELECT 1 FROM request_reservations v"
                    + " JOIN request_offers o ON o.id=v.offer_id WHERE v.request_id=? AND v.status='confirmed'"
                    + " AND o.available_at + make_interval(mins => o.estimated_duration_m) <= ?)", Boolean.class, id, time(clock.instant()))) {
                throw stateConflict("request_id", "not_cancelable", "This booking is over and can no longer be canceled.");
            }
            // Compare after taking the same request lock as selection and provider confirmation.
            String actualState = switch (current.status()) {
                case "user_selected" -> "pending";
                case "confirmed" -> "confirmed";
                default -> "none";
            };
            if (expectedState != null && !expectedState.equals(actualState)) {
                throw stateConflict("request_id", "booking_changed", "The booking changed. Review it before canceling.");
            }
            boolean wasConfirmed = "confirmed".equals(current.status());
            transition(id, "canceled", null);
            if (wasConfirmed) {
                Timestamp now = time(clock.instant());
                jdbc.update("INSERT INTO customer_cancellations(user_id,request_id,canceled_at) VALUES(?,?,?)"
                        + " ON CONFLICT (request_id) DO NOTHING", caller.userId(), id, now);
                jdbc.update("INSERT INTO audit_events(occurred_at,actor_id,actor_role,action,resource,resource_id,request_id)"
                        + " VALUES(?,?,'customer','booking.late_canceled','request',?,?)",
                        now, caller.userId(), id, MDC.get("request_id"));
            }
            // Contract Reservation: confirmed_at only while confirmed, ended_at once ended.
            for (var canceled : jdbc.queryForList("UPDATE request_reservations SET status='canceled',confirmed_at=NULL,ended_at=?"
                    + " WHERE request_id=? AND status IN ('pending','confirmed') RETURNING provider_id,booking_ref",
                    time(clock.instant()), id)) {
                String actor = (String) canceled.get("provider_id");
                scores.recompute(actor, "reservation_canceled");
                if (actor != null && actor.startsWith("sup_")) {
                    queueSupplierSms(actor, "reservation_canceled", id, java.util.Map.of("ref", (String) canceled.get("booking_ref")));
                }
            }
            return read(id);
        });
    }
    private static final String BOOKING_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
    private final SecureRandom random = new SecureRandom();
    /// P3.S6 selectOffer. The account lock serialises a caller's selections, so a race has one
    /// winner; the partial unique index on live reservations is the backstop.
    Resource select(PlugPrincipal caller, String id, String key, Selection selection) {
        return transaction.execute(ignored -> {
            lockAccount(caller);
            requireConsent(caller);
            // A stored answer is the caller's own, so a retry replays it without spending budget.
            Resource replay = replay(caller, "select:" + id, key, selection, Resource.class);
            if (replay != null) return replay;
            // Before the ownership check, so probing other people's ids spends the caller's budget.
            limit(limiter, "select:" + caller.userId(), 10);
            // The third newest of the last 30 days: choosing opens again when it is 30 days old.
            Duration window = Duration.ofDays(30);
            var thirdCancel = jdbc.queryForList("SELECT canceled_at FROM customer_cancellations WHERE user_id=? AND canceled_at>?"
                    + " ORDER BY canceled_at DESC OFFSET 2 LIMIT 1", Timestamp.class, caller.userId(), time(clock.instant().minus(window)));
            if (!thirdCancel.isEmpty()) {
                Duration left = Duration.between(clock.instant(), thirdCancel.getFirst().toInstant().plus(window));
                throw ApiException.rateLimited((int) left.toSeconds() + 1);
            }
            lockOwned(caller, id);
            String state = expireAndRead(id).status();
            if (List.of("user_selected", "confirmed", "completed").contains(state)) {
                throw stateConflict("offer_id", "already_selected", "You already chose an offer for this request.");
            }
            if (!state.equals("ranked")) throw stateConflict("request_id", "not_selectable", "This request is not ready for a choice.");
            Instant now = clock.instant();
            var offers = jdbc.queryForList("SELECT available_at,price_cents,provider_id,supplier_id,source FROM request_offers"
                    + " WHERE id=? AND request_id=? AND " + choosable("request_offers"), selection.offerId(), id, time(now));
            if (offers.isEmpty()) {
                throw stateConflict("offer_id", "offer_unavailable", "That offer is no longer available. Choose another.");
            }
            var chosenOffer = offers.getFirst();
            String offerSupplier = (String) chosenOffer.get("supplier_id");
            String offerProvider = (String) chosenOffer.get("provider_id");
            if (offerProvider != null && offerProvider.startsWith("usr_")) {
                // Lock order matches setStanding() and updateBlock(): users -> requests -> provider_profiles.
                var profile = jdbc.queryForList(
                        "SELECT standing, retired_at FROM provider_profiles WHERE user_id=? FOR SHARE", offerProvider);
                if (profile.isEmpty() || !"active".equals(profile.getFirst().get("standing"))
                        || profile.getFirst().get("retired_at") != null) {
                    throw stateConflict("offer_id", "not_selectable", "This provider is no longer accepting bookings.");
                }
                boolean blocked = Boolean.TRUE.equals(jdbc.queryForObject("""
                        SELECT EXISTS(SELECT 1 FROM live_blocks
                            WHERE (blocker=? AND blocked=?) OR (blocker=? AND blocked=?))
                        """, Boolean.class, caller.userId(), offerProvider, offerProvider, caller.userId()));
                if (blocked) {
                    throw stateConflict("offer_id", "not_selectable", "This offer is no longer available.");
                }
            }
            String reservationActor = offerProvider != null ? offerProvider : offerSupplier;
            Instant available = ((Timestamp) chosenOffer.get("available_at")).toInstant();
            // Owner rule (contract 0.7.1): min(now + 20 min, max(available_at, now + 10 min)).
            Instant floor = now.plus(Duration.ofMinutes(10));
            Instant cap = now.plus(Duration.ofMinutes(20));
            Instant confirmBy = available.isAfter(floor) ? (available.isBefore(cap) ? available : cap) : floor;
            StringBuilder ref = new StringBuilder();
            for (int n = 0; n < 4; n++) ref.append(BOOKING_ALPHABET.charAt(random.nextInt(BOOKING_ALPHABET.length())));
            jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at,outcome_required)"
                    + " VALUES(?,?,?,?,'pending',?,?,?,?)", "rsv_" + UUID.randomUUID(), id, selection.offerId(),
                    reservationActor, ref.toString(),
                    time(confirmBy), time(now), verifiedOutcomes && reservationActor != null);
            if (offerSupplier != null) {
                String zone = jdbc.queryForObject("SELECT time_zone FROM suppliers WHERE id=?", String.class, offerSupplier);
                int minutes = (int) Math.max(1, Math.min(99, Duration.between(now, confirmBy).toMinutes()));
                queueSupplierSms(offerSupplier, "reservation_request", id, java.util.Map.of(
                        "price", SmsWebhookService.priceText(((Number) chosenOffer.get("price_cents")).intValue()),
                        "time", SmsWebhookService.slotTimeText(available, now, zone),
                        "ref", ref.toString(),
                        "minutes", String.valueOf(minutes)));
            }
            transition(id, "user_selected", null);
            Resource result = read(id);
            remember(caller, "select:" + id, key, selection, result);
            return result;
        });
    }
    /// The provider's answer to a pending reservation, on a match they own. Only "confirm"
    /// moves a request to confirmed (manual v4 19.6). The HTTP route calls it through answer().
    ReservationService.ProviderDecisionResult decide(String provider, String matchId, String decision) {
        if (!List.of("confirm", "release").contains(decision)) {
            throw ApiException.validation("decision", "invalid", "Choose confirm or release.");
        }
        if (provider == null || matchId == null || matchId.length() > 64 || !matchId.matches("mat_[A-Za-z0-9-]+")) {
            throw ApiException.notFound("Match not found.");
        }
        limit(limiter, "reservation:" + provider, 30);
        return transaction.execute(ignored -> {
            requireActiveStanding(provider);
            var match = jdbc.queryForList("SELECT request_id FROM request_matches WHERE match_id=? AND provider_id=? AND NOT safety_closed",
                    String.class, matchId, provider);
            if (match.isEmpty()) throw ApiException.notFound("Match not found.");
            String id = match.getFirst();
            // Request first, then match: the same order every request-level writer uses.
            jdbc.queryForList("SELECT id FROM requests WHERE id=? FOR UPDATE", id);
            jdbc.queryForList("SELECT match_id FROM request_matches WHERE match_id=? FOR UPDATE", matchId);
            expireAndRead(id);
            var rows = jdbc.queryForList("SELECT v.id,v.offer_id,v.status,v.confirm_by,o.available_at,o.estimated_duration_m"
                    + " FROM request_reservations v LEFT JOIN request_offers o ON o.id=v.offer_id"
                    + " WHERE v.request_id=? AND v.provider_id=? ORDER BY v.created_at DESC,v.id DESC LIMIT 1", id, provider);
            if (rows.isEmpty()) throw stateConflict("match_id", "no_reservation", "There is no reservation waiting for you.");
            var row = rows.getFirst();
            String current = (String) row.get("status");
            String wanted = decision.equals("confirm") ? "confirmed" : "released";
            Instant now = clock.instant();
            if (current.equals(wanted)) return new ReservationService.ProviderDecisionResult(current, status(id));
            if (!current.equals("pending") || !now.isBefore(((Timestamp) row.get("confirm_by")).toInstant())) {
                throw stateConflict("match_id", "reservation_closed", "This reservation is closed.");
            }
            if (wanted.equals("confirmed")) {
                // Serialize cross-request confirms for this provider. Lock order: requests -> request_matches -> provider_profiles.
                var profile = jdbc.queryForList(
                        "SELECT standing, retired_at FROM provider_profiles WHERE user_id=? FOR UPDATE", provider);
                if (profile.isEmpty() || !"active".equals(profile.getFirst().get("standing"))
                        || profile.getFirst().get("retired_at") != null) {
                    throw ApiException.forbidden("This operation is not allowed.");
                }
                Instant availableAt = row.get("available_at") == null ? null : ((Timestamp) row.get("available_at")).toInstant();
                int durationMinutes = row.get("estimated_duration_m") == null ? 60 : ((Number) row.get("estimated_duration_m")).intValue();
                if (availableAt != null && !availableAt.isAfter(now)) {
                    throw stateConflict("match_id", "reservation_closed", "This appointment time has already passed.");
                }
                if (availableAt != null && hasOverlappingConfirmedBooking(jdbc, provider, (String) row.get("id"), availableAt, durationMinutes)) {
                    throw stateConflict("match_id", "reservation_closed", "This time overlaps another confirmed booking.");
                }
                jdbc.update("UPDATE request_reservations SET status='confirmed',confirmed_at=? WHERE id=?", time(now), row.get("id"));
                transition(id, "confirmed", null, true);
                scores.recompute(provider, "reservation_confirmed");
            } else {
                endReservation(id, (String) row.get("id"), (String) row.get("offer_id"), "released", now);
                scores.recompute(provider, "reservation_released");
            }
            return new ReservationService.ProviderDecisionResult(wanted, status(id));
        });
    }
    /// Contract 0.7.1 answerReservation. Account, then request, then match: the common lock order.
    /// The match row's foreign key means only a provider with a profile can own one.
    RequestPayloads.InboxItem answer(PlugPrincipal caller, String matchId, String decision) {
        return transaction.execute(ignored -> {
            lockAccount(caller);
            // Release stays open, so a provider with old terms can always free the customer.
            if ("confirm".equals(decision)) requireConsent(caller);
            // decide refuses a suspended provider (403).
            decide(caller.userId(), matchId, decision);
            return inboxItem(caller.userId(), matchId);
        });
    }
    private static final List<String> LIVE = List.of("submitted", "routed", "awaiting_responses", "ranked");
    /// Contract 0.7.1 sendProviderOffer, the in-app path. The caller is a provider matched to the
    /// request; anyone else, the asker included, gets the same 404 as a request that does not exist.
    Offer sendOffer(PlugPrincipal caller, String id, String key, RequestPayloads.OfferCreate input) {
        return transaction.execute(ignored -> {
            lockAccount(caller);
            requireConsent(caller);
            Offer replay = replay(caller, "offer:" + id, key, input, Offer.class);
            if (replay != null) return replay;
            // Before the match lookup, so probing request ids spends the caller's budget.
            limit(limiter, "offer:" + caller.userId(), 10);
            requireActiveStanding(caller.userId());
            List<String> matched = id.length() > 64 || !id.matches("req_[A-Za-z0-9-]+") ? List.of()
                    : jdbc.queryForList("SELECT m.match_id FROM request_matches m JOIN requests r ON r.id=m.request_id"
                            + " WHERE m.request_id=? AND m.provider_id=? AND NOT m.safety_closed AND r.user_id<>?", String.class, id, caller.userId(), caller.userId());
            if (matched.isEmpty()) throw ApiException.notFound("Request not found.");
            // Request first, then match: the same order every request-level writer uses.
            jdbc.queryForList("SELECT id FROM requests WHERE id=? FOR UPDATE", id);
            var match = jdbc.queryForMap("SELECT distance_m,declined_at FROM request_matches WHERE match_id=? FOR UPDATE",
                    matched.getFirst());
            Resource current = expireAndRead(id);
            // A declined match is closed to this provider (contract 0.7.1 declineMatch).
            if (!LIVE.contains(current.status()) || match.get("declined_at") != null) {
                throw stateConflict("request_id", "request_closed", "This request has closed.");
            }
            Constraints c = current.constraints();
            Instant now = clock.instant();
            Instant available = input.availableAt();
            // Closer than this the customer could not choose it (choosable).
            if (!available.isAfter(now.plus(Duration.ofMinutes(10))) || available.isAfter(now.plus(Duration.ofDays(7)))
                    || (c.neededBy() != null && available.isAfter(c.neededBy()))) {
                throw ApiException.validation("available_at", "outside_window", "Choose a time more than 10 minutes from now and before the customer needs it.");
            }
            int durationMinutes = input.estimatedDurationM() != null
                    ? input.estimatedDurationM() : defaultDurationMinutes(c.skillTags());
            if (hasOverlappingConfirmedBooking(jdbc, caller.userId(), "", available, durationMinutes)) {
                throw stateConflict("request_id", "slot_conflict", "You already have a confirmed booking during that time.");
            }
            String offerId = "off_" + UUID.randomUUID();
            // Owner decision 2026-11-17: a portal offer is valid until 15 minutes after its slot starts.
            // One portal offer per provider per request: the unique index is the guard, so a second is 409.
            try {
                jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                        + "observed_at,truth_label,source,provider_id,note,distance_m,estimated_duration_m) "
                        + "VALUES(?,?,?,?,?,?,?,?,'confirmed','portal',?,?,?,?)",
                        offerId, id, c.serviceName(), input.priceCents(), input.currency(), time(available),
                        time(available.plus(Duration.ofMinutes(15))), time(now), caller.userId(), input.note(),
                        roundedDistance((Integer) match.get("distance_m")), durationMinutes);
            } catch (org.springframework.dao.DuplicateKeyException clash) {
                throw stateConflict("request_id", "already_offered", "You already sent an offer for this request.");
            }
            jdbc.update("UPDATE request_matches SET replied_at=? WHERE match_id=?", time(now), matched.getFirst());
            // Before the read, so the returned offer carries the score this offer produced.
            scores.recompute(caller.userId(), "offer_sent");
            Offer result = jdbc.queryForObject(OFFER_SELECT + " WHERE o.id=?", OFFER_ROW, offerId);
            remember(caller, "offer:" + id, key, input, result);
            return result;
        });
    }
    /// Contract 0.7.1 declineMatch. Free and recorded as a reply, never a penalty: replied_at is set
    /// with the decline. Account, then request, then match: the common lock order.
    RequestPayloads.InboxItem decline(PlugPrincipal caller, String matchId, String reason) {
        requireCaller(caller);
        // Before the match lookup, so probing match ids spends the caller's budget.
        limit(limiter, "decline:" + caller.userId(), 30);
        if (matchId == null || matchId.length() > 64 || !matchId.matches("mat_[A-Za-z0-9-]+")) throw ApiException.notFound("Match not found.");
        return transaction.execute(ignored -> {
            lockAccount(caller);
            requireActiveStanding(caller.userId());
            var match = jdbc.queryForList("SELECT request_id FROM request_matches WHERE match_id=? AND provider_id=? AND NOT safety_closed",
                    String.class, matchId, caller.userId());
            if (match.isEmpty()) throw ApiException.notFound("Match not found.");
            String id = match.getFirst();
            jdbc.queryForList("SELECT id FROM requests WHERE id=? FOR UPDATE", id);
            var row = jdbc.queryForMap("SELECT declined_at FROM request_matches WHERE match_id=? FOR UPDATE", matchId);
            // Declining again returns the first decline unchanged.
            if (row.get("declined_at") != null) return inboxItem(caller.userId(), matchId);
            expireAndRead(id);
            boolean offered = jdbc.queryForObject("SELECT count(*) FROM request_offers WHERE request_id=? AND provider_id=?",
                    Integer.class, id, caller.userId()) > 0;
            if (offered || !LIVE.contains(status(id))) throw stateConflict("match_id", "request_closed", "This request has closed.");
            Instant now = clock.instant();
            jdbc.update("UPDATE request_matches SET declined_at=?,replied_at=?,decline_reason=? WHERE match_id=?",
                    time(now), time(now), reason, matchId);
            scores.recompute(caller.userId(), "match_declined");
            return inboxItem(caller.userId(), matchId);
        });
    }
    /// The facts responsiveness rests on (manual v4 §12C.2, ScoreComponent.basis): matches answered by
    /// respond_by (an offer or a decline) and matches left silent (no reply by then). Nothing else counts.
    public record Responsiveness(int answered, int silent) {}
    /// One query (TrustScore.responsiveness), the same answer inboxItem's MatchStatus gives.
    Responsiveness responsiveness(String provider) { return scores.responsiveness(provider); }
    /// P3.S14: a suspended provider may not offer, decline or answer a reservation (contract 403).
    public void requireActiveStanding(String provider) {
        if (jdbc.queryForObject("SELECT count(*) FROM suspended_people WHERE user_id=?",
                Integer.class, provider) > 0) {
            throw ApiException.forbidden("This operation is not allowed.");
        }
    }
    void closeInteractions(String first, String second) {
        // Serialize against dispatch before closing invitations. Never touch other customers.
        // Lock requests, not profiles: dispatch holds a request while it waits for profiles, so the reverse order deadlocks.
        jdbc.queryForList("SELECT id FROM requests WHERE user_id IN (?,?)"
                + " AND status NOT IN ('completed','confirmed','expired','canceled','blocked') ORDER BY id FOR UPDATE", first, second);
        jdbc.update("""
                UPDATE scout_tasks t SET canceled=true FROM live_checks c WHERE c.id=t.check_id AND t.reply IS NULL
                AND ((t.scout=? AND c.requester=?) OR (t.scout=? AND c.requester=?))
                """, first, second, second, first);
        var pairs = jdbc.queryForList("""
                SELECT r.id,m.provider_id FROM requests r JOIN request_matches m ON m.request_id=r.id
                WHERE ((r.user_id=? AND m.provider_id=?) OR (r.user_id=? AND m.provider_id=?))
                AND r.status NOT IN ('completed','confirmed','expired','canceled','blocked')
                ORDER BY r.id FOR UPDATE OF r
                """, first, second, second, first);
        for (var pair : pairs) {
            String id = (String) pair.get("id");
            String provider = (String) pair.get("provider_id");
            jdbc.update("UPDATE request_matches SET safety_closed=true WHERE request_id=? AND provider_id=?", id, provider);
            closeOffers(id, provider, clock.instant());
        }
    }

    /// P3.S14 suspension, in the owner's transaction: every live offer of the provider is withdrawn and
    /// every pending reservation released, so askers get their other offers back. A confirmed booking
    /// stands. Requests are locked first, in id order, as every request-level writer does; select()
    /// locks the offer's provider profile FOR SHARE to serialize against suspension.
    void suspend(String provider) {
        Instant now = clock.instant();
        List<String> ids = jdbc.queryForList("SELECT request_id FROM request_offers WHERE provider_id=? AND withdrawn_at IS NULL"
                + " AND expires_at>? UNION SELECT request_id FROM request_reservations WHERE provider_id=? AND status='pending' ORDER BY 1",
                String.class, provider, time(now), provider);
        for (String id : ids) jdbc.queryForList("SELECT id FROM requests WHERE id=? FOR UPDATE", id);
        for (String id : ids) closeOffers(id, provider, now);
        // A suspended provider is not offered neighbor asks: clear the opt-in and the stored area.
        // last_area_change_at holds no coordinates and stays, so reinstatement cannot reset the area-change limit.
        jdbc.update("UPDATE neighbor_preferences SET area=NULL, area_updated_at=NULL, adult_confirmed_at=NULL WHERE user_id=?", provider);
    }

    /// Account deletion: nothing of this person's may keep running, as a customer or as a provider. Every
    /// affected request is locked in one id-ordered statement, so two people deleting at once cannot deadlock.
    /// Nobody's score is recomputed: a canceled or released booking counts for neither side.
    /// A booking whose slot has passed is left to settle by its own rules.
    @Override
    public void end(String user) {
        Instant now = clock.instant();
        var live = jdbc.queryForList("""
                SELECT r.id, r.status, r.user_id=? OR EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=r.id
                         AND v.provider_id=? AND v.status='confirmed') AS booked, r.user_id=? AS owned FROM requests r
                WHERE r.status IN ('draft','submitted','routed','awaiting_responses','ranked','user_selected','confirmed')
                AND (r.user_id=?
                  OR EXISTS (SELECT 1 FROM request_offers o WHERE o.request_id=r.id AND o.provider_id=? AND o.withdrawn_at IS NULL)
                  OR EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=r.id AND v.provider_id=?
                             AND v.status IN ('pending','confirmed')))
                ORDER BY r.id FOR UPDATE OF r
                """, user, user, user, user, user, user);
        // Unanswered invitations close silently; the silence worker skips closed ones.
        jdbc.update("UPDATE request_matches SET safety_closed=true WHERE provider_id=? AND replied_at IS NULL", user);
        for (var row : live) {
            String id = (String) row.get("id");
            String state = (String) row.get("status");
            if (state.equals("confirmed") && (Boolean) row.get("booked")) {
                if (!slotPassed(id, now)) cancelForDeletion(id, now);
            } else if ((Boolean) row.get("owned")) {
                cancelForDeletion(id, now);
            } else {
                jdbc.update("UPDATE request_offers SET withdrawn_at=? WHERE request_id=? AND provider_id=? AND withdrawn_at IS NULL",
                        time(now), id, user);
                for (var pending : jdbc.queryForList("SELECT id,offer_id FROM request_reservations WHERE request_id=? AND provider_id=?"
                        + " AND status='pending'", id, user)) {
                    endReservation(id, (String) pending.get("id"), (String) pending.get("offer_id"), "released", now);
                }
            }
        }
    }

    private boolean slotPassed(String id, Instant now) {
        return jdbc.queryForObject("SELECT count(*) FROM request_reservations v JOIN request_offers o ON o.id=v.offer_id"
                + " WHERE v.request_id=? AND v.status='confirmed' AND o.available_at<=?", Integer.class, id, time(now)) > 0;
    }

    private void cancelForDeletion(String id, Instant now) {
        transition(id, "canceled", null);
        for (var ended : jdbc.queryForList("UPDATE request_reservations SET status='canceled',confirmed_at=NULL,ended_at=?"
                + " WHERE request_id=? AND status IN ('pending','confirmed') RETURNING provider_id,booking_ref", time(now), id)) {
            String actor = (String) ended.get("provider_id");
            if (actor != null && actor.startsWith("sup_")) {
                queueSupplierSms(actor, "reservation_canceled", id, java.util.Map.of("ref", (String) ended.get("booking_ref")));
            }
        }
        // An invitation still waiting to be texted must not reach a business about a closed account.
        jdbc.update("UPDATE sms_outbox SET status='suppressed',updated_at=? WHERE request_id=? AND template='outreach'"
                + " AND status='queued' AND lease_until IS NULL", time(now), id);
    }

    private void closeOffers(String id, String provider, Instant now) {
        expireAndRead(id);
        jdbc.update("UPDATE request_offers o SET withdrawn_at=? WHERE request_id=? AND provider_id=? AND withdrawn_at IS NULL"
                + " AND NOT EXISTS (SELECT 1 FROM request_reservations v WHERE v.offer_id=o.id AND v.status='confirmed')",
                time(now), id, provider);
        for (var pending : jdbc.queryForList("SELECT id,offer_id FROM request_reservations WHERE request_id=? AND provider_id=?"
                + " AND status='pending'", id, provider)) {
            endReservation(id, (String) pending.get("id"), (String) pending.get("offer_id"), "released", now);
        }
    }
    /// Contract 0.7.1 getProviderInbox: open items first, then the caller's own bookings until seven
    /// days after the job (an offer can be for a week ahead), completed ones after the others, then the last
    /// seven days; newest first, at most 50. Only the caller's own matches; a caller with no provider profile is 404.
    RequestPayloads.ProviderInbox inbox(PlugPrincipal caller) {
        requireCaller(caller);
        limit(limiter, "inbox:" + caller.userId(), 30);
        Instant now = clock.instant();
        return transaction.execute(ignored -> {
            // The same account check as answerReservation: 401 for an inactive account.
            lockAccount(caller);
            if (jdbc.queryForObject("SELECT count(*) FROM provider_profiles WHERE user_id=?", Integer.class, caller.userId()) == 0) {
                throw ApiException.notFound("You have not offered a service yet.");
            }
            Timestamp weekAgo = time(now.minus(Duration.ofDays(7)));
            // Rank before limiting so an older open match cannot be displaced by a closed one.
            var items = jdbc.query(INBOX_SELECT + """
                    WHERE m.provider_id=? AND NOT m.safety_closed AND (m.notified_at>? OR m.request_id IN (
                        SELECT b.request_id FROM request_reservations b JOIN request_offers job ON job.id=b.offer_id
                        WHERE b.provider_id=? AND b.status IN ('pending','confirmed') AND job.available_at>?))
                    ORDER BY CASE WHEN m.replied_at IS NULL AND m.notified_at>?
                        AND r.status IN ('submitted','routed','awaiting_responses','ranked')
                        AND o.id IS NULL AND v.id IS NULL AND other.chosen IS NULL THEN 0
                        WHEN v.status IN ('pending','confirmed') AND o.available_at>?
                        THEN CASE WHEN r.status='completed' THEN 2 ELSE 1 END ELSE 3 END,
                        m.notified_at DESC,m.match_id LIMIT 50
                    """, (rs, row) -> inboxRow(rs, now), time(now), caller.userId(),
                    weekAgo, caller.userId(), weekAgo, time(now.minus(REPLY_WINDOW)), weekAgo);
            return new RequestPayloads.ProviderInbox(items, MatchService.NOTIFICATIONS_PER_HOUR);
        });
    }
    /// Contract 0.7.1: respond_by is notified_at plus this outreach reply window.
    public static final Duration REPLY_WINDOW = Duration.ofMinutes(5);
    /// The provider's view of one match: never the asker's words, location or identity.
    RequestPayloads.InboxItem inboxItem(String provider, String matchId) {
        Instant now = clock.instant();
        return jdbc.queryForObject(INBOX_SELECT + " WHERE m.match_id=? AND m.provider_id=?",
                (rs, row) -> inboxRow(rs, now), time(now), matchId, provider);
    }

    private static RequestPayloads.InboxItem inboxRow(ResultSet rs, Instant now) throws SQLException {
        String requestId = rs.getString("request_id");
        Reservation reservation = rs.getString("reservation_id") == null ? null : new Reservation(
                rs.getString("reservation_id"), rs.getString("offer_id"), rs.getString("reservation_status"),
                rs.getString("booking_ref"), instant(rs, "confirm_by"), instant(rs, "confirmed_at"),
                instant(rs, "ended_at"), instant(rs, "created_at"));
        // A pending reservation past confirm_by reads as the timeout settleReservation will write, so the
        // list takes no request or match lock and never waits for the worker.
        if (reservation != null && reservation.status().equals("pending") && !now.isBefore(reservation.confirmBy())) {
            reservation = new Reservation(reservation.reservationId(), reservation.offerId(), "timed_out", reservation.bookingRef(),
                    reservation.confirmBy(), null, reservation.confirmBy(), reservation.createdAt());
        }
        // A released or timed-out offer is withdrawn but still shown, as in the contract examples.
        Offer found = rs.getString("id") == null ? null : OFFER_ROW.mapRow(rs, 0);
        // The provider sees the asker's distance only to the nearest 500 m (§25 data minimisation).
        // A portal offer's distance was rounded when it was written.
        Offer offer = found == null || found.place() == null ? found : new Offer(found.offerId(),
                new RequestPayloads.Place(found.place().placeId(), found.place().name(), found.place().address(),
                        roundedDistance(found.place().distanceM())), roundedDistance(found.distanceM()), found.note(),
                found.serviceName(), found.priceCents(), found.currency(), found.availableAt(), found.expiresAt(),
                found.observedAt(), found.truthLabel(), found.source(), found.providerScore(), found.business(),
                found.estimatedDurationM());
        Instant notifiedAt = instant(rs, "notified_at");
        Instant respondBy = notifiedAt.plus(REPLY_WINDOW);
        String request = rs.getString("status");
        boolean live = List.of("submitted", "routed", "awaiting_responses", "ranked").contains(request);
        // Contract 0.7.1 MatchStatus.
        String status = reservation != null ? switch (reservation.status()) {
            case "pending" -> "selected";
            case "confirmed" -> "confirmed";
            case "released", "timed_out" -> "not_chosen";
            case "canceled" -> "closed";
            default -> throw new IllegalStateException("Unknown reservation status");
        } : offer != null ? (request.equals("canceled") ? "closed"
                : live && offer.expiresAt().isAfter(now) ? "offered" : "not_chosen")
        // A decline is a reply, never silence, whatever the request did afterwards.
        : rs.getTimestamp("declined_at") != null ? "declined"
        // Silent so far. Whether the reply window closed before the request did decides silence.
        : silentStatus(instant(rs, "chosen"), request, instant(rs, "updated_at"), instant(rs, "request_expires_at"), respondBy, now);
        return new RequestPayloads.InboxItem(rs.getString("match_id"), requestId, status, rs.getString("match_service"),
                List.of((String[]) rs.getArray("skill_tags").getArray()), (Integer) rs.getObject("budget_cents"),
                rs.getString("match_currency"), instant(rs, "needed_by"), roundedDistance(rs.getInt("distance_m")),
                respondBy, notifiedAt, offer, reservation, rs.getBoolean("not_verified") ? true : null);
    }
    /// MatchStatus for a provider who neither offered nor replied (contract 0.7.1).
    private static String silentStatus(Instant chosen, String request, Instant updatedAt, Instant expiresAt,
            Instant respondBy, Instant now) {
        if (chosen != null) return chosen.isBefore(respondBy) ? "not_chosen" : "expired";
        // Canceled is terminal and only transition() writes updated_at, so it is the cancel time.
        if (request.equals("canceled")) return updatedAt.isBefore(respondBy) ? "closed" : "expired";
        // Expiry is lazy, so updated_at is when someone looked; the request ended no later than that or
        // its deadline. Ended inside the window is closed. shortcut: a ranked request whose offers ran
        // out is expired only when next read, so a slow worker can count that late look as silence.
        if (request.equals("expired")) {
            Instant ended = expiresAt.isBefore(updatedAt) ? expiresAt : updatedAt;
            return ended.isBefore(respondBy) ? "closed" : "expired";
        }
        if (!List.of("submitted", "routed", "awaiting_responses", "ranked").contains(request)) return "closed";
        return now.isBefore(respondBy) ? "open" : "expired";
    }
    private static int roundedDistance(int metres) { return (int) Math.min(80_000, Math.round(metres / 500.0) * 500); }
    public static int defaultDurationMinutes(List<String> skillTags) {
        if (skillTags == null) return 60;
        for (String tag : skillTags) {
            if (List.of("house_cleaning", "moving_help", "painting", "braids", "wig_install", "lawn_care").contains(tag)) {
                return 180;
            }
            if (List.of("handyman", "furniture_assembly", "plumbing_minor", "electrical", "auto_repair").contains(tag)) {
                return 120;
            }
        }
        return 60;
    }
    /// Release or timeout: the offer is withdrawn and the asker gets the other live offers back.
    private void endReservation(String id, String reservationId, String offerId, String outcome, Instant endedAt) {
        jdbc.update("UPDATE request_reservations SET status=?,ended_at=? WHERE id=?", outcome, time(endedAt), reservationId);
        if (offerId != null) jdbc.update("UPDATE request_offers SET withdrawn_at=? WHERE id=? AND withdrawn_at IS NULL", time(endedAt), offerId);
        if (progress(id).offersReady() > 0) transition(id, "ranked", null);
        else transition(id, "expired", "not_confirmed");
    }
    static final String ANSWERS_DUE =
            "(o.available_at + make_interval(mins => o.estimated_duration_m) + interval '48 hours')";
    /// Confirmed reservation v of offer o is complete; binds now three times. An enrolled booking completes
    /// when one side said so in time and the other stayed silent.
    private static final String COMPLETION_DUE = "((NOT v.outcome_required AND o.available_at + interval '3 hours' <= ?)"
            + " OR (v.outcome_required AND v.customer_outcome='completed' AND v.provider_outcome IS NULL"
            + " AND v.customer_outcome_at <= " + ANSWERS_DUE + " AND v.customer_outcome_at + interval '48 hours' <= ?)"
            + " OR (v.outcome_required AND v.customer_outcome IS NULL AND v.provider_outcome='completed'"
            + " AND v.provider_outcome_at <= " + ANSWERS_DUE + " AND " + ANSWERS_DUE + " <= ?))";
    /// A confirmed booking closed as not verified; binds now once. Worked out on read, so a late answer is still taken.
    /// It stays open while COMPLETION_DUE is going to complete it.
    static final String NOT_VERIFIED = "(v.outcome_required AND " + ANSWERS_DUE + " <= ? AND (CASE"
            + " WHEN v.provider_outcome IS NULL THEN v.customer_outcome='completed' AND v.customer_outcome_at <= " + ANSWERS_DUE
            + " WHEN v.customer_outcome IS NULL THEN v.provider_outcome='completed' AND v.provider_outcome_at <= " + ANSWERS_DUE
            + " END) IS NOT TRUE)";
    /// Reservation timers, run under the request lock: timeout at confirm_by, then COMPLETION_DUE.
    private void settleReservation(String id) {
        Instant now = clock.instant();
        String state = status(id);
        if (state.equals("user_selected")) {
            var due = jdbc.queryForList("SELECT id,offer_id,confirm_by,provider_id,booking_ref FROM request_reservations"
                    + " WHERE request_id=? AND status='pending' AND confirm_by<=?", id, time(now));
            if (!due.isEmpty()) {
                var row = due.getFirst();
                String actor = (String) row.get("provider_id");
                endReservation(id, (String) row.get("id"), (String) row.get("offer_id"), "timed_out",
                        ((Timestamp) row.get("confirm_by")).toInstant());
                scores.recompute(actor, "reservation_timed_out");
                if (actor != null && actor.startsWith("sup_")) {
                    queueSupplierSms(actor, "reservation_timed_out", id, java.util.Map.of("ref", (String) row.get("booking_ref")));
                }
            }
        } else if (state.equals("confirmed")) {
            var done = jdbc.queryForList("SELECT v.provider_id FROM request_reservations v"
                    + " JOIN request_offers o ON o.id=v.offer_id WHERE v.request_id=? AND v.status='confirmed'"
                    + " AND " + COMPLETION_DUE, id, time(now), time(now), time(now));
            if (!done.isEmpty()) {
                completeJob(id, (String) done.getFirst().get("provider_id"));
            }
        }
    }
    // Call only under the request row lock, after checking the completion policy.
    void completeJob(String id, String provider) {
        transition(id, "completed", null);
        scores.recompute(provider, "job_completed");
        refreshReputation(provider, "job_completed");
    }
    /// Checks whether the confirming provider/supplier already has another confirmed booking whose duration overlaps.
    public static boolean hasOverlappingConfirmedBooking(JdbcTemplate jdbc, String actorId, String reservationId,
            Instant availableAt, int durationMinutes) {
        return jdbc.queryForObject("""
                SELECT count(*) FROM request_reservations v
                  JOIN request_offers o ON o.id = v.offer_id
                  JOIN requests r ON r.id = v.request_id
                 WHERE v.provider_id = ? AND v.id <> ?
                   AND v.status = 'confirmed' AND r.status = 'confirmed'
                   AND o.available_at < ? AND o.available_at + make_interval(mins => o.estimated_duration_m) > ?
                """, Integer.class, actorId, reservationId,
                time(availableAt.plus(Duration.ofMinutes(durationMinutes))), time(availableAt)) > 0;
    }
    /// The latest reservation of request r, as v. Shared by the bookings and asks lists.
    static final String LATEST_RESERVATION = """
            LATERAL (
                SELECT history.id, history.status, history.booking_ref, history.confirm_by,
                       history.confirmed_at, history.ended_at, history.created_at, history.offer_id,
                       history.outcome_required, history.customer_outcome, history.customer_outcome_at,
                       history.provider_outcome, history.provider_outcome_at
                FROM request_reservations history WHERE history.request_id=r.id
                ORDER BY (history.status IN ('pending','confirmed')) DESC,history.created_at DESC,history.id DESC LIMIT 1
            ) v ON true
            """;
    /// Request r with reservation v and offer o is listed by GET /v1/bookings; binds now twice.
    /// GET /v1/asks leaves out exactly these, so an ask is never in both lists or in neither.
    static final String LISTED_BOOKING = "((r.status='user_selected' AND v.status='pending' AND v.confirm_by>?)"
            + " OR (r.status='confirmed' AND v.status='confirmed' AND (v.outcome_required OR o.available_at + interval '3 hours'>?))"
            + " OR (r.status='completed' AND v.status='confirmed')"
            + " OR (r.status='expired' AND v.status IN ('released','timed_out'))"
            + " OR (r.status='canceled' AND v.status IN ('canceled','released','timed_out')))";
    static int pageSize(String rawLimit) {
        if (rawLimit == null) return 20;
        if (!rawLimit.matches("[1-9]|1[0-9]|20")) {
            throw ApiException.validation("limit", "invalid", "Choose a limit between 1 and 20.");
        }
        return Integer.parseInt(rawLimit);
    }
    /// One snapshot of the customer's bookings. Default scope=active, limit=20. The worker settles elapsed reservations.
    /// Selection pins the terms even after the offer leaves the open-offers list.
    public RequestPayloads.BookingList bookings(PlugPrincipal caller) {
        return bookings(caller, null, null, null);
    }
    public RequestPayloads.BookingList bookings(PlugPrincipal caller, String rawScope, String rawLimit, String cursor) {
        requireCaller(caller);
        limit(limiter, "bookings:" + caller.userId(), 60);
        String scope = rawScope == null ? "active" : rawScope;
        if (!List.of("active", "past", "canceled", "all").contains(scope)) {
            throw ApiException.validation("scope", "invalid", "Use active, past, canceled or all.");
        }
        int pageSize = pageSize(rawLimit);
        Timestamp now = time(clock.instant());
        String filter = switch (scope) {
            case "active" -> " AND v.status IN ('pending','confirmed') AND ("
                    + "(r.status='user_selected' AND v.status='pending' AND v.confirm_by>?)"
                    + " OR (r.status='confirmed' AND v.status='confirmed' AND (v.outcome_required OR o.available_at + interval '3 hours'>?)))"
                    + " AND NOT (v.status='confirmed' AND " + NOT_VERIFIED + ")";
            case "past" -> " AND ((r.status='completed' AND v.status='confirmed')"
                    + " OR (r.status='confirmed' AND v.status='confirmed' AND " + NOT_VERIFIED + ")"
                    + " OR (r.status='expired' AND v.status IN ('released','timed_out')))";
            case "canceled" -> " AND r.status='canceled' AND v.status IN ('canceled','released','timed_out')";
            case "all" -> " AND " + LISTED_BOOKING;
            default -> throw new IllegalStateException("Unexpected scope");
        };
        List<Object> params = new java.util.ArrayList<>();
        params.add(now);
        params.add(caller.userId());
        if (scope.equals("active") || scope.equals("all")) {
            params.add(now);
            params.add(now);
        }
        if (scope.equals("active") || scope.equals("past")) params.add(now);
        return transaction.execute(ignored -> {
            // The same account check as inbox(): 401 for an inactive account.
            lockAccount(caller);
            String seek = "";
            if (cursor != null) {
                if (!cursor.matches("rsv_[A-Za-z0-9-]{1,60}")) throw invalidBookingCursor();
                // Keep full database precision. A reservation changing status between pages
                // must not invalidate the boundary or shift unrelated rows.
                Timestamp boundary = jdbc.queryForList("""
                        SELECT v.created_at FROM request_reservations v JOIN requests r ON r.id=v.request_id
                        WHERE v.id=? AND r.user_id=?
                        """, Timestamp.class, cursor, caller.userId()).stream().findFirst()
                        .orElseThrow(RequestService::invalidBookingCursor);
                seek = " AND (v.created_at,v.id) < (?,?)";
                params.add(boundary);
                params.add(cursor);
            }
            params.add(pageSize + 1);
            var items = jdbc.query("SELECT " + OFFER_FIELDS + """
                    , r.id AS request_id, r.status, r.text, r.no_result_reason, r.created_at, r.updated_at, r.expires_at AS request_expiry,
                      c.category, c.service_name AS requested_service, c.skill_tags, c.licence_required, c.budget_cents,
                      c.currency AS requested_currency, c.needed_by, c.max_distance_m, c.latitude, c.longitude, c.precision,
                      v.id AS reservation_id, v.status AS booking_status, v.booking_ref, v.confirm_by, v.confirmed_at,
                      v.ended_at, v.created_at AS selected_at, contacts.contacted, contacts.replied,
                      (SELECT count(*) FROM request_offers a WHERE a.request_id=r.id AND\s""" + choosable("a") + """
                    ) AS offers_ready
                    FROM requests r JOIN request_constraints c ON c.request_id=r.id
                    JOIN\s""" + LATEST_RESERVATION + """
                    JOIN request_offers o ON o.id=v.offer_id AND o.request_id=r.id
                    CROSS JOIN LATERAL (
                        SELECT count(*) AS contacted, count(replied_at) AS replied FROM (
                            SELECT replied_at FROM request_seed_work WHERE request_id=r.id
                            UNION ALL SELECT replied_at FROM request_matches WHERE request_id=r.id
                        ) responses
                    ) contacts
                    """ + OFFER_JOINS + " WHERE r.user_id=? AND o.source <> 'seed'" + filter + seek
                    + " ORDER BY v.created_at DESC,v.id DESC LIMIT ?", (rs, row) -> {
                        var offer = OFFER_ROW.mapRow(rs, row);
                        var reservation = new Reservation(rs.getString("reservation_id"), rs.getString("id"),
                                rs.getString("booking_status"), rs.getString("booking_ref"), instant(rs, "confirm_by"),
                                instant(rs, "confirmed_at"), instant(rs, "ended_at"), instant(rs, "selected_at"));
                        var progress = new Progress(rs.getInt("contacted"), rs.getInt("replied"), rs.getInt("offers_ready"));
                        String state = rs.getString("status");
                        var request = new Resource(rs.getString("request_id"), state, RequestStateMachine.action(state),
                                rs.getString("text"), constraints(rs), progress, null, rs.getString("no_result_reason"), reservation,
                                state.equals("user_selected") ? 5 : null, instant(rs, "created_at"), instant(rs, "updated_at"),
                                instant(rs, "request_expiry"));
                        return new RequestPayloads.Booking(request, offer);
                    }, params.toArray());
            boolean more = items.size() > pageSize;
            if (more) items.removeLast();
            return new RequestPayloads.BookingList(items, more ? items.getLast().request().reservation().reservationId() : null);
        });
    }

    private static ApiException invalidBookingCursor() {
        return ApiException.validation("cursor", "invalid", "Refresh your bookings to start again.");
    }

    public Offers offers(PlugPrincipal caller, String id) {
        return transaction.execute(ignored -> {
            lockOwned(caller, id);
            String status = expireAndRead(id).status();
            return new Offers(id, List.of("awaiting_responses", "ranked").contains(status) ? listOffers(id) : List.of());
        });
    }
    public void requireCaller(PlugPrincipal caller) {
        if (caller == null) throw ApiException.unauthenticated("Sign in to continue.");
        if (!caller.hasScope("guest") && !caller.hasScope("member")) throw ApiException.forbidden("This operation is not allowed.");
    }
    public void lockAccount(PlugPrincipal caller) {
        requireCaller(caller);
        // NO KEY: a plain FOR UPDATE blocks other transactions' foreign key checks on this user, which deadlocks with the worker.
        if (jdbc.queryForList("SELECT id FROM users WHERE id=? AND status='active' FOR NO KEY UPDATE", caller.userId()).isEmpty()) {
            throw ApiException.unauthenticated("Sign in to continue.");
        }
    }
    public void requireConsent(PlugPrincipal caller) {
        if (jdbc.queryForObject("SELECT count(*) FROM consents WHERE user_id=? AND version=?", Integer.class,
                caller.userId(), consent) == 0) {
            throw ApiException.requestError(403, "forbidden", "consent", "consent_required", "Accept the current terms to continue.");
        }
    }
    private void lockOwned(PlugPrincipal caller, String id) {
        requireCaller(caller);
        if (id.length() > 64 || !id.matches("req_[A-Za-z0-9-]+") || jdbc.queryForList(
                "SELECT id FROM requests WHERE id=? AND user_id=? FOR UPDATE", id, caller.userId()).isEmpty()) {
            throw ApiException.notFound("Request not found.");
        }
    }
    public <T> T replay(PlugPrincipal caller, String operation, String key, Object input, Class<T> type) {
        if (key == null) return null;
        jdbc.update("DELETE FROM request_idempotency WHERE user_id=? AND operation=? AND key_hash=? AND created_at<=?",
                caller.userId(), operation, digest(key), time(clock.instant().minus(Duration.ofHours(24))));
        var rows = jdbc.queryForList("SELECT body_hash,response::text FROM request_idempotency"
                + " WHERE user_id=? AND operation=? AND key_hash=?", caller.userId(), operation, digest(key));
        if (rows.isEmpty()) return null;
        if (!rows.getFirst().get("body_hash").equals(digest(encode(input)))) {
            throw stateConflict("Idempotency-Key", "idempotency_key_reused", "Use a new idempotency key for a different request.");
        }
        try { return mapper.readValue((String) rows.getFirst().get("response"), type); }
        catch (com.fasterxml.jackson.core.JsonProcessingException corrupt) { throw new IllegalStateException("Invalid stored response"); }
    }
    public void remember(PlugPrincipal caller, String operation, String key, Object input, Object response) {
        if (key != null) jdbc.update("INSERT INTO request_idempotency VALUES(?,?,?,?,?::jsonb,?)", caller.userId(),
                operation, digest(key), digest(encode(input)), encode(response), time(clock.instant()));
    }
    private void queueSupplierSms(String supplierId, String template, String requestId, java.util.Map<String, String> params) {
        Timestamp now = time(clock.instant());
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,created_at,request_id,params,next_attempt_at)"
                + " VALUES(?,?,?,'queued',?,?,?::jsonb,?)",
                "msg_" + UUID.randomUUID(), supplierId, template, now, requestId, encode(params), now);
    }
    String encode(Object value) {
        try { return mapper.writeValueAsString(value); }
        catch (com.fasterxml.jackson.core.JsonProcessingException failure) { throw new IllegalStateException("Cannot encode request"); }
    }
    private static String digest(String value) {
        try { return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(value.getBytes(StandardCharsets.UTF_8))); }
        catch (java.security.NoSuchAlgorithmException impossible) { throw new IllegalStateException(impossible); }
    }
    ApiException stateConflict(String field, String code, String message) {
        return ApiException.requestError(409, "conflict", field, code, message);
    }
    private String status(String id) { return jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, id); }
    private void transition(String id, String next, String reason) { transition(id, next, reason, false); }
    /// supplierEvent is true only on the provider's confirm (decide); nothing else may confirm.
    private void transition(String id, String next, String reason, boolean supplierEvent) {
        RequestStateMachine.require(status(id), next, supplierEvent);
        jdbc.update("UPDATE requests SET revision=revision+1,status=?,no_result_reason=?,updated_at=? WHERE id=?", next, reason, time(clock.instant()), id);
    }
    // Caller holds the request lock. Only an expiry transition invalidates the post-settlement snapshot.
    private Resource expireAndRead(String id) {
        settleReservation(id);
        Resource resource = read(id);
        if (!List.of("draft", "submitted", "routed", "awaiting_responses", "ranked").contains(resource.status())) return resource;
        boolean deadline = !resource.expiresAt().isAfter(clock.instant());
        boolean offersGone = resource.status().equals("ranked") && resource.progress().offersReady() == 0;
        if (!deadline && !offersGone) return resource;
        if (resource.status().equals("submitted")) transition(id, "routed", null);
        String reason = resource.status().equals("draft") ? "clarification_unanswered"
                : resource.progress().contacted() == 0 ? "no_coverage" : "no_offers";
        transition(id, "expired", reason);
        return read(id);
    }
    private static Constraints constraints(ResultSet rs) throws SQLException {
        return new Constraints(rs.getString("category"), rs.getString("requested_service"),
                List.of((String[]) rs.getArray("skill_tags").getArray()), rs.getBoolean("licence_required"),
                (Integer) rs.getObject("budget_cents"),
                rs.getString("requested_currency"), instant(rs, "needed_by"), rs.getInt("max_distance_m"),
                new Location(rs.getDouble("latitude"), rs.getDouble("longitude"), rs.getString("precision")));
    }
    Resource read(String id) {
        return jdbc.queryForObject("SELECT r.status,r.text,r.clarification_id,r.clarification_options,"
                + "r.no_result_reason,r.created_at,r.updated_at,r.expires_at,c.category,c.service_name AS requested_service,c.skill_tags,c.licence_required,c.budget_cents,c.currency AS requested_currency,c.needed_by,c.max_distance_m,"
                + "c.latitude,c.longitude,c.precision FROM requests r JOIN request_constraints c ON c.request_id=r.id WHERE r.id=?",
                (rs, row) -> {
                    String state = rs.getString("status");
                    String action = RequestStateMachine.action(state);
                    Constraints constraints = constraints(rs);
                    Clarification question = state.equals("draft") ? new Clarification(rs.getString("clarification_id"), "category",
                            "What should PLUG look for?", decodeOptions(rs.getString("clarification_options"))) : null;
                    Integer poll = switch (action) {
                        case "wait_for_offers" -> 1;
                        case "await_supplier_confirmation" -> 5;
                        default -> null;
                    };
                    return new Resource(id, state, action, rs.getString("text"), constraints, progress(id), question,
                            rs.getString("no_result_reason"), reservation(id), poll,
                            instant(rs, "created_at"), instant(rs, "updated_at"), instant(rs, "expires_at"));
                }, id);
    }
    private Reservation reservation(String id) {
        return jdbc.query("SELECT id,offer_id,status,booking_ref,confirm_by,confirmed_at,ended_at,created_at"
                + " FROM request_reservations WHERE request_id=?"
                + " ORDER BY (status IN ('pending','confirmed')) DESC,created_at DESC,id DESC LIMIT 1",
                RESERVATION_ROW, id).stream().findFirst().orElse(null);
    }
    private static final org.springframework.jdbc.core.RowMapper<Reservation> RESERVATION_ROW = (rs, row) -> new Reservation(
            rs.getString("id"), rs.getString("offer_id"), rs.getString("status"), rs.getString("booking_ref"),
            instant(rs, "confirm_by"), instant(rs, "confirmed_at"), instant(rs, "ended_at"), instant(rs, "created_at"));
    private Progress progress(String id) {
        return jdbc.queryForObject("""
                SELECT count(*) AS contacted, count(replied_at) AS replied,
                       (SELECT count(*) FROM request_offers
                        WHERE request_id=? AND\s""" + choosable("request_offers") + """
                    ) AS offers_ready
                FROM (
                    SELECT replied_at FROM request_seed_work WHERE request_id=?
                    UNION ALL
                    SELECT replied_at FROM request_matches WHERE request_id=?
                ) contacts
                """, (rs, row) -> new Progress(rs.getInt("contacted"), rs.getInt("replied"), rs.getInt("offers_ready")),
                id, time(clock.instant()), id, id);
    }
    /// An offer the customer may still choose at the bound instant. A real offer that starts within 10
    /// minutes is not: its provider could no longer get 10 minutes to confirm before the start.
    public static String choosable(String offer) {
        return offer + ".withdrawn_at IS NULL AND least(" + offer + ".expires_at, CASE WHEN " + offer + ".source='seed' THEN "
                + offer + ".expires_at ELSE " + offer + ".available_at - interval '10 minutes' END) > ?";
    }
    private List<Offer> listOffers(String id) {
        return jdbc.query(OFFER_SELECT + " WHERE o.request_id=? AND " + choosable("o")
                + " ORDER BY o.available_at,o.price_cents,offer_distance_m,o.id LIMIT 20", OFFER_ROW, id, time(clock.instant()));
    }
    /// Seed offers take their place and distance from the seed work; portal offers have neither and
    /// carry their own rounded distance.
    private static final ProviderPayloads.BusinessProfile DELETED_ACCOUNT =
            new ProviderPayloads.BusinessProfile("Deleted account", null, null, null);
    private static final String OFFER_FIELDS = "o.id,o.place_id,o.note,o.service_name,o.price_cents,o.currency,"
            + "o.available_at,o.expires_at,o.observed_at,o.truth_label,o.source,o.estimated_duration_m,p.name,p.address,"
            + "COALESCE(w.distance_m,o.distance_m) AS offer_distance_m,"
            + "b.business,b.retired_at IS NOT NULL AS provider_left,COALESCE(ps.completed_jobs, (SELECT count(*) FROM request_reservations v JOIN requests r ON r.id=v.request_id"
            + " WHERE v.provider_id=o.supplier_id AND v.status='confirmed' AND r.status='completed')) AS completed_jobs,ps.trust_score";
    private static final String OFFER_JOINS = " LEFT JOIN places p ON p.id=o.place_id"
            + " LEFT JOIN request_seed_work w ON w.request_id=o.request_id AND w.place_id=o.place_id"
            + " LEFT JOIN provider_profiles b ON b.user_id=o.provider_id LEFT JOIN provider_scores ps ON ps.user_id=o.provider_id";
    private static final String OFFER_SELECT = "SELECT " + OFFER_FIELDS + " FROM request_offers o" + OFFER_JOINS;

    // At most one row per match. A reservation pins the original offer even after withdrawal.
    // Only the time of another provider's selection may affect the silent-match status.
    /// Binds now first.
    private static final String INBOX_SELECT = """
            SELECT m.match_id,m.request_id,m.distance_m,m.notified_at,m.declined_at,r.status,r.updated_at,r.expires_at AS request_expires_at,
                   c.service_name AS match_service,c.skill_tags,c.budget_cents,c.currency AS match_currency,c.needed_by,
                   v.id AS reservation_id,v.offer_id,v.status AS reservation_status,v.booking_ref,v.confirm_by,
                   v.confirmed_at,v.ended_at,v.created_at,other.chosen,
                   (r.status='confirmed' AND v.status='confirmed' AND\s""" + NOT_VERIFIED + """
            ) AS not_verified,
            """ + OFFER_FIELDS + """
             FROM request_matches m
             JOIN requests r ON r.id=m.request_id
             JOIN request_constraints c ON c.request_id=m.request_id
             LEFT JOIN LATERAL (
                 SELECT id,offer_id,status,booking_ref,confirm_by,confirmed_at,ended_at,created_at,outcome_required,
                        customer_outcome,customer_outcome_at,provider_outcome,provider_outcome_at
                 FROM request_reservations WHERE request_id=m.request_id AND provider_id=m.provider_id
                 ORDER BY created_at DESC,id DESC LIMIT 1
             ) v ON true
             LEFT JOIN LATERAL (
                 SELECT min(created_at) AS chosen FROM request_reservations
                 WHERE request_id=m.request_id AND provider_id IS DISTINCT FROM m.provider_id
             ) other ON true
             LEFT JOIN request_offers o ON o.id = CASE WHEN v.id IS NOT NULL THEN v.offer_id ELSE (
                 SELECT id FROM request_offers WHERE request_id=m.request_id AND provider_id=m.provider_id
                 ORDER BY observed_at DESC,id DESC LIMIT 1
             ) END
            """ + OFFER_JOINS + "\n";
    private static final org.springframework.jdbc.core.RowMapper<Offer> OFFER_ROW = (rs, row) -> new Offer(rs.getString("id"),
            rs.getString("place_id") == null ? null
                    : new Place(rs.getString("place_id"), rs.getString("name"), rs.getString("address"), rs.getInt("offer_distance_m")),
            rs.getInt("offer_distance_m"), rs.getString("note"), rs.getString("service_name"), rs.getInt("price_cents"),
            rs.getString("currency"), instant(rs, "available_at"), instant(rs, "expires_at"), instant(rs, "observed_at"),
            rs.getString("truth_label"), rs.getString("source"),
            // Seeded demo suppliers have no completed PLUG jobs: New, never a zero.
            RequestPayloads.ProviderScore.of(rs.getInt("completed_jobs"), (Integer) rs.getObject("trust_score")),
            rs.getBoolean("provider_left") ? DELETED_ACCOUNT : BusinessProfiles.read(rs.getString("business")),
            "portal".equals(rs.getString("source")) ? rs.getInt("estimated_duration_m") : null);
    List<Option> decodeOptions(String stored) {
        try { return List.of(mapper.readValue(stored, Option[].class)); }
        catch (com.fasterxml.jackson.core.JsonProcessingException failure) { throw new IllegalStateException("options"); }
    }
    static Timestamp time(Instant instant) { return instant == null ? null : Timestamp.from(instant); }
    private static Instant instant(ResultSet rs, String name) throws SQLException {
        Timestamp value = rs.getTimestamp(name);
        return value == null ? null : value.toInstant();
    }
    // Each invocation performs bounded units of persisted work under the same row lock as
    // cancellation, one transaction per request: matching locks provider rows in id order within a
    // request, so a transaction never holds two requests' provider locks (no cross-worker deadlock).
    // Multiple instances skip locked rows; a restart resumes from the DB.
    public void workOnce() {
        List<String> done = new java.util.ArrayList<>();
        for (int n = 0; n < 20; n++) {
            String worked = transaction.execute(ignored -> {
                Instant now = clock.instant();
                List<String> ids = jdbc.queryForList("SELECT id FROM requests WHERE (status IN"
                        + " ('submitted','routed','awaiting_responses')"
                        + " OR (status IN ('draft','ranked') AND expires_at<=?)"
                        + " OR (status='ranked' AND NOT EXISTS (SELECT 1 FROM request_offers o WHERE o.request_id=requests.id"
                        + " AND " + choosable("o") + "))"
                        // A ranked request may still be owed an expansion wave until t+300s (P3.S15).
                        + " OR (status='ranked' AND created_at>?)"
                        + " OR (status='user_selected' AND EXISTS (SELECT 1 FROM request_reservations v WHERE v.request_id=requests.id"
                        + " AND v.status='pending' AND v.confirm_by<=?))"
                        + " OR (status='confirmed' AND EXISTS (SELECT 1 FROM request_reservations v JOIN request_offers o ON o.id=v.offer_id"
                        + " WHERE v.request_id=requests.id AND v.status='confirmed' AND " + COMPLETION_DUE + ")))"
                        + " AND NOT (id = ANY(?)) ORDER BY greatest(updated_at,worker_checked_at),id LIMIT 1 FOR UPDATE SKIP LOCKED", String.class,
                        time(now), time(now), time(now.minus(MatchService.FANOUT_STOP)), time(now), time(now), time(now), time(now),
                        (Object) done.toArray(String[]::new));
                if (ids.isEmpty()) return null;
                String id = ids.getFirst();
                Resource resource = expireAndRead(id);
                switch (resource.status()) {
                    case "submitted" -> route(resource);
                    case "routed" -> transition(id, "awaiting_responses", null);
                    case "awaiting_responses" -> {
                        matches.expand(resource);
                        reply(read(id));
                    }
                    case "ranked" -> matches.expand(resource);
                    default -> { }
                }
                // Rotate even when no reply arrived. Otherwise one full waiting batch blocks new work.
                jdbc.update("UPDATE requests SET worker_checked_at=clock_timestamp() WHERE id=?", id);
                return id;
            });
            if (worked == null) break;
            done.add(worked);
        }
        // Silence (P3.S13): each match past respond_by with no reply is scored once. Its own transaction,
        // and SKIP LOCKED, so a provider's concurrent offer or decline is never waited on.
        transaction.executeWithoutResult(ignored -> {
            Instant now = clock.instant();
            List<String> providers = jdbc.queryForList("UPDATE request_matches SET silence_checked_at=? WHERE match_id IN"
                    + " (SELECT match_id FROM request_matches WHERE NOT safety_closed AND replied_at IS NULL AND silence_checked_at IS NULL"
                    + " AND provider_id IS NOT NULL AND notified_at<=? ORDER BY notified_at LIMIT 50 FOR UPDATE SKIP LOCKED)"
                    + " RETURNING provider_id",
                    String.class, time(now), time(now.minus(REPLY_WINDOW)));
            providers.stream().distinct().sorted().forEach(provider -> scores.recompute(provider, "silence_detected"));
        });
    }
    // Recovery holds the same request lock as workOnce and uses exactly its first wave.
    String retryRouting(String id) {
        route(read(id));
        return status(id);
    }

    private void route(Resource resource) {
        Constraints c = resource.constraints();
        jdbc.update("INSERT INTO request_seed_work(request_id,place_id,distance_m)"
                + " SELECT ?,p.id,round(ST_Distance(p.location,ST_SetSRID(ST_MakePoint(?,?),4326)::geography))::integer"
                + " FROM places p JOIN supplier_seeds s ON s.place_id=p.id WHERE p.category = ANY(?) AND s.enabled AND ?"
                + " AND ST_DWithin(p.location,ST_SetSRID(ST_MakePoint(?,?),4326)::geography,?)"
                + " ORDER BY p.location <-> ST_SetSRID(ST_MakePoint(?,?),4326)::geography,p.id LIMIT 50",
                resource.requestId(), c.location().longitude(), c.location().latitude(), c.skillTags().toArray(String[]::new), demoSuppliers,
                c.location().longitude(), c.location().latitude(), c.maxDistanceM(), c.location().longitude(), c.location().latitude());
        // Real providers who opted in: their skills, inside their own radius, available in the window.
        matches.notify(resource);
        transition(resource.requestId(), "routed", null);
        if (progress(resource.requestId()).contacted() == 0) transition(resource.requestId(), "expired", "no_coverage");
        // Neighbor help runs alongside the provider flow and never changes it; a request that just expired reaches nobody.
        else if (routedHook != null) neighborFanOut(resource);
    }
    /// A savepoint keeps a failed fan-out from aborting the routing transaction. Only the exception
    /// class is logged: database messages can carry row values (location, service name).
    private void neighborFanOut(Resource resource) {
        jdbc.execute("SAVEPOINT neighbor_fan_out");
        try {
            routedHook.routed(resource);
            jdbc.execute("RELEASE SAVEPOINT neighbor_fan_out");
        } catch (RuntimeException e) {
            jdbc.execute("ROLLBACK TO SAVEPOINT neighbor_fan_out");
            org.slf4j.LoggerFactory.getLogger(RequestService.class).warn("neighbor fan-out skipped: {}", e.getClass().getSimpleName());
        }
    }
    private void reply(Resource resource) {
        String id = resource.requestId();
        var rows = jdbc.queryForList("SELECT w.place_id,s.service_name,s.price_cents,s.available_after_minutes,s.valid_for_minutes"
                + " FROM request_seed_work w JOIN supplier_seeds s ON s.place_id=w.place_id"
                + " WHERE w.request_id=? AND w.replied_at IS NULL ORDER BY w.distance_m,w.place_id LIMIT 1", id);
        if (!rows.isEmpty()) {
            var row = rows.getFirst();
            Instant now = clock.instant();
            // Synthetic availability comes from the seeded schedule and the creation instant,
            // not a model, a polling timer, or a claim about real supplier confirmation.
            Instant available = resource.createdAt().plusSeconds(((Integer) row.get("available_after_minutes")) * 60L);
            Instant expires = available.plusSeconds(((Integer) row.get("valid_for_minutes")) * 60L);
            int price = (Integer) row.get("price_cents");
            Constraints c = resource.constraints();
            if (available.isAfter(now) && (c.budgetCents() == null || price <= c.budgetCents())
                    && (c.neededBy() == null || !available.isAfter(c.neededBy())) && progress(id).offersReady() < 20) {
                jdbc.update("INSERT INTO request_offers(id,request_id,place_id,service_name,price_cents,currency,"
                        + "available_at,expires_at,observed_at,truth_label,source) VALUES(?,?,?,?,?,'USD',?,?,?,'estimated','seed')",
                        "off_" + UUID.randomUUID(),
                        id, row.get("place_id"), row.get("service_name"), price, time(available), time(expires), time(now));
            }
            jdbc.update("UPDATE request_seed_work SET replied_at=? WHERE request_id=? AND place_id=?", time(now), id, row.get("place_id"));
            jdbc.update("UPDATE requests SET updated_at=? WHERE id=?", time(now), id);
        }
        Progress progress = progress(id);
        int seedsWaiting = jdbc.queryForObject("SELECT count(*) FROM request_seed_work WHERE request_id=? AND replied_at IS NULL",
                Integer.class, id);
        // Matched providers answer from their inbox in Phase 3; until then they count as
        // contacted, not replied, and a request with no offers waits for its deadline.
        if (seedsWaiting == 0 && progress.offersReady() > 0) transition(id, "ranked", null);
        // Everyone answered without an offer: no_offers, unless a later fan-out wave is still due.
        else if (progress.replied() == progress.contacted() && !matches.wavesPending(resource)) transition(id, "expired", "no_offers");
    }
}
