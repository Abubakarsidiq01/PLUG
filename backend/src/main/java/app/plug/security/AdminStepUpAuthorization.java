package app.plug.security;

import org.springframework.security.authorization.AuthorizationDecision;
import org.springframework.security.authorization.AuthorizationManager;
import org.springframework.security.web.access.intercept.RequestAuthorizationContext;

// Shared first check for reviewed admin routes. Services enforce resource-specific roles.
public final class AdminStepUpAuthorization {
    private AdminStepUpAuthorization() {}

    public static AuthorizationManager<RequestAuthorizationContext> required() {
        return (authentication, context) -> {
            var current = authentication.get();
            if (current == null || !current.isAuthenticated() || !(current.getPrincipal() instanceof PlugPrincipal principal)) {
                return new AuthorizationDecision(false);
            }
            return new AuthorizationDecision(
                    principal.hasScope(PlugPrincipal.SCOPE_ADMIN) && principal.multiFactorVerified());
        };
    }
}
