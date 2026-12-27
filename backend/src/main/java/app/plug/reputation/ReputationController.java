package app.plug.reputation;

import app.plug.request.RequestService;

import app.plug.security.PlugPrincipal;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@ConditionalOnProperty(name = {"plug.requests-v2.enabled", "plug.ratings.enabled"}, havingValue = "true")
public class ReputationController {
    private final RequestService requests;
    private final ReputationLedger ledger;

    ReputationController(RequestService requests, ReputationLedger ledger) {
        this.requests = requests;
        this.ledger = ledger;
    }

    @GetMapping("/v1/me/reputation/v2")
    public ReputationV2.Profile profile(@AuthenticationPrincipal PlugPrincipal caller) {
        requests.requireCaller(caller);
        requests.requireConsent(caller);
        return ledger.refresh(caller.userId(), "profile_read");
    }
}
