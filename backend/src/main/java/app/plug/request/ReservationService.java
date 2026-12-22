package app.plug.request;

import app.plug.foundation.ApiException;
import app.plug.security.PlugPrincipal;
import org.springframework.boot.autoconfigure.condition.ConditionalOnExpression;
import org.springframework.stereotype.Service;

/// P3.S6 selection and the provider's reservation decision. Exists only while both
/// requests-v2 and the provider inbox are enabled; the timers live in RequestService so a
/// reservation still times out and completes with the flag turned off again.
@Service
@ConditionalOnExpression("${plug.requests-v2.enabled:false} and ${plug.provider-inbox.enabled:false}")
public class ReservationService {
    public record ProviderDecisionResult(String reservationStatus, String requestStatus) {}
    private final RequestService requests;
    private final java.util.Optional<ProviderPush> push;
    public ReservationService(RequestService requests, java.util.Optional<ProviderPush> push) {
        this.requests = requests;
        this.push = push;
    }
    public RequestPayloads.Resource select(PlugPrincipal caller, String requestId, String key, RequestPayloads.Selection selection) {
        return requests.select(caller, requestId, key, selection);
    }
    /// decision is "confirm" or "release"; the caller is the provider's own user id.
    public ProviderDecisionResult decide(String providerUserId, String matchId, String decision) {
        return requests.decide(providerUserId, matchId, decision);
    }
    public RequestPayloads.ProviderInbox inbox(PlugPrincipal caller) {
        return requests.inbox(caller);
    }
    /// Contract 0.7.0 registerDevice, after the body is validated. Push needs an Apple Developer
    /// Program team (P3-apns); until one is configured nothing is stored and the inbox works by pull.
    public ProviderPush.Device registerDevice(PlugPrincipal caller, String token, String environment) {
        requests.requireCaller(caller);
        requests.limit(requests.limiter, "devices:" + caller.userId(), 10);
        if (push.isPresent()) return push.get().register(caller, token, environment);
        throw ApiException.dependencyUnavailable("Notifications are not available yet. Your inbox still updates when you open it.", 3600);
    }
    public RequestPayloads.Offer sendOffer(PlugPrincipal caller, String requestId, String key, RequestPayloads.OfferCreate offer) {
        return requests.sendOffer(caller, requestId, key, offer);
    }
    public RequestPayloads.InboxItem decline(PlugPrincipal caller, String matchId, String reason) {
        return requests.decline(caller, matchId, reason);
    }
    public RequestPayloads.InboxItem answer(PlugPrincipal caller, String matchId, String decision) {
        return requests.answer(caller, matchId, decision);
    }
}
