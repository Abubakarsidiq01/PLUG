package app.plug.request;

import app.plug.security.PlugPrincipal;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.CacheControl;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RestController;

/// Owner-only fan-out history per request (contract listRequestMatches, P3-admin-matches).
/// SecurityConfiguration enforces admin scope and completed second factor under /v1/admin/**.
@RestController
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
public class AdminMatchesController {
    private final AdminMatchesService matches;

    public AdminMatchesController(AdminMatchesService matches) { this.matches = matches; }

    @GetMapping("/v1/admin/requests/{requestId}/matches")
    ResponseEntity<AdminMatchesService.AdminMatchHistory> list(@AuthenticationPrincipal PlugPrincipal caller,
            @PathVariable String requestId) {
        return ResponseEntity.ok().cacheControl(CacheControl.noStore())
                .body(matches.history(caller, requestId));
    }
}
