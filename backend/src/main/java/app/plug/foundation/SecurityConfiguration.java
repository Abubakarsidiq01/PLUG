package app.plug.foundation;

import app.plug.security.AdminStepUpAuthorization;
import app.plug.security.PlugPrincipal;
import app.plug.security.SessionAuthenticationFilter;
import app.plug.security.SessionAuthenticator;
import jakarta.servlet.http.HttpServletRequest;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Profile;
import org.springframework.core.annotation.Order;
import org.springframework.http.HttpMethod;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.http.SessionCreationPolicy;
import org.springframework.security.oauth2.core.OAuth2Error;
import org.springframework.security.oauth2.core.OAuth2TokenValidatorResult;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.security.oauth2.jwt.JwtValidators;
import org.springframework.security.oauth2.jwt.NimbusJwtDecoder;
import org.springframework.security.oauth2.core.DelegatingOAuth2TokenValidator;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.security.authorization.AuthorizationDecision;
import org.springframework.security.authorization.AuthorizationManager;
import org.springframework.security.web.authentication.AnonymousAuthenticationFilter;
import org.springframework.security.web.access.intercept.RequestAuthorizationContext;

@Configuration
public class SecurityConfiguration {
    @Value("${plug.requests-v2.enabled:false}")
    private boolean requestsV2;
    @Value("${plug.neighbors.enabled:false}")
    private boolean neighbors;
    @Value("${plug.request-recovery.enabled:false}")
    private boolean recoveryEnabled;
    private HttpSecurity base(HttpSecurity http) throws Exception {
        // This API uses explicit bearer headers, not browser cookies or sessions, so a
        // cross-site request cannot carry a caller's credentials in the first place.
        return http.csrf(csrf -> csrf.ignoringRequestMatchers("/v1/**"))
                .sessionManagement(session -> session.sessionCreationPolicy(SessionCreationPolicy.STATELESS))
                .requestCache(cache -> cache.disable())
                .formLogin(form -> form.disable()).httpBasic(basic -> basic.disable())
                .exceptionHandling(errors -> errors
                        .authenticationEntryPoint((request, response, exception) ->
                                HttpErrors.write(request, response, 401, "unauthenticated", "Authentication is required."))
                        .accessDeniedHandler((request, response, exception) ->
                                HttpErrors.write(request, response, 403, "forbidden", "This operation is not allowed.")));
    }

    // The identity routes, expressed once so the local and staging chains cannot drift
    // apart. Everything not named here falls through to denyAll: a route added without a
    // rule is refused rather than quietly published (manual.docx 19.4).
    private void identityRules(
            org.springframework.security.config.annotation.web.configurers.AuthorizeHttpRequestsConfigurer<HttpSecurity>
                    .AuthorizationManagerRequestMatcherRegistry auth) {
        if (requestsV2 && recoveryEnabled) {
            auth.requestMatchers(HttpMethod.GET, "/v1/admin/recovery").access(AdminStepUpAuthorization.required())
                .requestMatchers(HttpMethod.POST, "/v1/admin/requests/{requestId}/recovery/challenge",
                        "/v1/admin/requests/{requestId}/recovery").access(AdminStepUpAuthorization.required());
        }
        if (requestsV2) {
            // Every /v1/neighbors controller must carry the same @ConditionalOnProperty as this gate.
            // Flag off: permit every caller so the missing handler answers 404, never 403.
            auth.requestMatchers("/v1/neighbors/**", "/v1/requests/*/neighbor-replies", "/v1/requests/*/neighbor-replies/*/accept").access((authentication, context) -> new AuthorizationDecision(
                    !neighbors || authentication.get().getAuthorities().stream()
                            .anyMatch(a -> a.getAuthority().equals("SCOPE_" + PlugPrincipal.SCOPE_MEMBER))));
        }
        if (requestsV2) {
            auth.requestMatchers(HttpMethod.GET, "/v1/me/notifications", "/v1/me/privacy", "/v1/me/blocks/*")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.PUT, "/v1/me/notifications", "/v1/me/privacy", "/v1/me/blocks/*")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.POST, "/v1/reports").hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers("/v1/scout/**").hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers("/v1/now", "/v1/live-checks", "/v1/live-checks/**")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.POST, "/v1/requests", "/v1/requests/*/clarifications", "/v1/requests/*/cancel")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.POST,
                            // P3.S6, P3.S10, P3.S11 and P3.S12: require a verified member account.
                            "/v1/requests/*/select", "/v1/requests/*/offers", "/v1/providers/me/inbox/*/reservation",
                            "/v1/providers/me/inbox/*/decline",
                            "/v1/me/devices")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers(HttpMethod.GET, "/v1/me/reputation/v2", "/v1/providers/me/ratings")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers(HttpMethod.POST, "/v1/ratings/*/disputes")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers(HttpMethod.POST, "/v1/requests/*/rating", "/v1/requests/*/outcome", "/v1/requests/*/messages")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers(HttpMethod.GET, "/v1/requests/*/rating", "/v1/requests/*/outcome", "/v1/requests/*/messages")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers(HttpMethod.GET, "/v1/bookings", "/v1/requests/*", "/v1/requests/*/offers")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.GET, "/v1/providers/me/inbox")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                // Manual v4 Phase 2: guests may ask; provider onboarding requires a verified member account.
                .requestMatchers(HttpMethod.POST, "/v1/asks", "/v1/asks/*/clarifications")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.POST, "/v1/providers/skills", "/v1/providers/skills/propose")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                .requestMatchers(HttpMethod.GET, "/v1/asks", "/v1/asks/*")
                    .hasAnyAuthority("SCOPE_guest", "SCOPE_member")
                .requestMatchers(HttpMethod.GET, "/v1/providers/me")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER);
        }
        auth.requestMatchers(HttpMethod.POST, "/v1/auth/apple", "/v1/auth/google", "/v1/auth/phone/start", "/v1/auth/phone/verify",
                        "/v1/auth/guest", "/v1/auth/refresh").permitAll()
                // Staff sign-in (ADR-013): reachable without a session, limited per email,
                // address and challenge. The session it issues is the only way into /v1/admin.
                .requestMatchers(HttpMethod.POST, "/v1/staff/login", "/v1/staff/login/verify", "/v1/staff/invites/accept")
                    .permitAll()
                // P3.S2 public supplier opt-in (contract 0.7.7). No session by design; with supplier_messaging
                // off there is no handler, so it is 404. The admin supplier routes fall under /v1/admin below.
                .requestMatchers(HttpMethod.POST, "/v1/suppliers/opt-in").permitAll()
                // P3.S3 Twilio webhooks (contract 0.7.7): no session; the controller checks X-Twilio-Signature
                // before anything else and answers 403 without it.
                .requestMatchers(HttpMethod.POST, "/v1/webhooks/twilio/inbound", "/v1/webhooks/twilio/status").permitAll()
                .requestMatchers(HttpMethod.POST, "/v1/auth/logout", "/v1/me/consent").authenticated()
                .requestMatchers(HttpMethod.GET, "/v1/me").authenticated()
                .requestMatchers(HttpMethod.DELETE, "/v1/me").hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                // Listing and remotely revoking sessions is an account-security capability.
                // A guest's identity is one device credential, so there is no second session
                // for it to manage and POST /v1/auth/logout already ends the one it has.
                .requestMatchers("/v1/me/sessions", "/v1/me/sessions/*")
                    .hasAuthority("SCOPE_" + PlugPrincipal.SCOPE_MEMBER)
                // Only reviewed operations get through to the service-level role checks.
                // New admin endpoints fall through to denyAll in both security chains.
                .requestMatchers(HttpMethod.GET, "/v1/admin/staff", "/v1/admin/providers", "/v1/admin/ratings", "/v1/admin/reports",
                        "/v1/admin/requests/{requestId}/matches", "/v1/admin/skills",
                        "/v1/admin/skills/gaps", "/v1/admin/classifications", "/v1/admin/refusals",
                        "/v1/admin/suppliers", "/v1/admin/suppliers/{supplierId}",
                        "/v1/admin/opt-outs", "/v1/admin/messages")
                    .access(AdminStepUpAuthorization.required())
                .requestMatchers(HttpMethod.POST, "/v1/admin/staff/invites", "/v1/admin/cases/{caseId}/decision",
                        "/v1/admin/cases/{caseId}/challenge",
                        "/v1/admin/reports/{caseId}/challenge", "/v1/admin/reports/{caseId}/decision",
                        "/v1/admin/staff/{userId}/disable", "/v1/admin/providers/{userId}/standing",
                        "/v1/admin/providers/{userId}/licence",
                        "/v1/admin/suppliers", "/v1/admin/suppliers/{supplierId}",
                        "/v1/admin/suppliers/{supplierId}/verification")
                    .access(AdminStepUpAuthorization.required());
    }

    // Built here rather than registered as a bean on purpose. Spring Boot adds any Filter
    // bean to the servlet container's own chain as well, where it would run before the
    // security chain, have its work discarded when the security context is established, and
    // then be skipped inside the chain because OncePerRequestFilter had already seen the
    // request. Constructing it in place keeps it in exactly one chain.
    private SessionAuthenticationFilter sessionFilter(ObjectProvider<SessionAuthenticator> authenticator) {
        return new SessionAuthenticationFilter(authenticator, (request, response) ->
                HttpErrors.write(request, response, 500, "internal_error", "The request could not be completed."));
    }

    @Bean
    @Profile("!staging")
    SecurityFilterChain local(HttpSecurity http, ObjectProvider<SessionAuthenticator> authenticator)
            throws Exception {
        return base(http).authorizeHttpRequests(auth -> {
            auth.requestMatchers(HttpMethod.GET, "/health").permitAll()
                    .requestMatchers(HttpMethod.GET, "/health/ready", "/actuator/health",
                            "/actuator/health/readiness", "/actuator/health/liveness")
                        .access(directProbeOnly());
            if (!requestsV2) auth.requestMatchers(HttpMethod.POST, "/v1/requests").permitAll();
            identityRules(auth);
            auth.anyRequest().denyAll();
        }).addFilterBefore(sessionFilter(authenticator), AnonymousAuthenticationFilter.class).build();
    }

    // Phase 0 froze POST /v1/requests behind an externally issued JWT with a write scope.
    // That route keeps its own chain so the resource-server filter only ever sees tokens
    // meant for it: a PLUG session token is opaque, and a JWT decoder asked to read one
    // would reject the caller before the identity routes got a chance to look.
    @Bean
    @Profile("staging")
    @Order(1)
    @org.springframework.boot.autoconfigure.condition.ConditionalOnProperty(
            prefix = "plug.requests-v2", name = "enabled", havingValue = "false", matchIfMissing = true)
    SecurityFilterChain stagingRequests(HttpSecurity http) throws Exception {
        return base(http).securityMatcher("/v1/requests")
                .authorizeHttpRequests(auth -> auth.anyRequest().hasAuthority("SCOPE_plug.requests.write"))
                .oauth2ResourceServer(resource -> resource.jwt(jwt -> {})
                        .authenticationEntryPoint((request, response, exception) ->
                                HttpErrors.write(request, response, 401, "unauthenticated", "A valid access token is required.")))
                .build();
    }

    @Bean
    @Profile("staging")
    @Order(2)
    SecurityFilterChain staging(HttpSecurity http, ObjectProvider<SessionAuthenticator> authenticator)
            throws Exception {
        // Infrastructure still restricts direct probes. Forwarded requests (including
        // the Phase 0 Quick Tunnel) must not expose operational dependency details.
        return base(http).authorizeHttpRequests(auth -> {
            auth.requestMatchers(HttpMethod.GET, "/health").permitAll()
                    .requestMatchers(HttpMethod.GET, "/health/ready", "/actuator/health",
                            "/actuator/health/readiness", "/actuator/health/liveness")
                        .access(directProbeOnly());
            identityRules(auth);
            auth.anyRequest().denyAll();
        }).addFilterBefore(sessionFilter(authenticator), AnonymousAuthenticationFilter.class).build();
    }

    private AuthorizationManager<RequestAuthorizationContext> directProbeOnly() {
        return (authentication, context) -> {
            HttpServletRequest request = context.getRequest();
            // These untrusted headers can only deny access, never establish trust or
            // bypass authentication. Keep forwarded-header rewriting disabled so the
            // application can see them; enforce network restrictions at real ingress.
            boolean forwarded = request.getHeader("Forwarded") != null
                    || request.getHeader("X-Forwarded-For") != null
                    || request.getHeader("X-Forwarded-Host") != null
                    || request.getHeader("X-Forwarded-Proto") != null
                    || request.getHeader("CF-Connecting-IP") != null;
            return new AuthorizationDecision(!forwarded);
        };
    }

    @Bean
    @Profile("staging")
    @org.springframework.boot.autoconfigure.condition.ConditionalOnProperty(
            prefix = "plug.requests-v2", name = "enabled", havingValue = "false", matchIfMissing = true)
    JwtDecoder decoder(@Value("${spring.security.oauth2.resourceserver.jwt.issuer-uri}") String issuer,
            @Value("${plug.jwt-audience}") String audience) {
        if (!issuer.startsWith("https://") || audience.isBlank()) {
            throw new IllegalArgumentException("Staging requires an HTTPS token issuer and an audience.");
        }
        var decoder = NimbusJwtDecoder.withIssuerLocation(issuer).build();
        decoder.setJwtValidator(validators(issuer, audience));
        return decoder;
    }

    // Shared by the staging resource server and by Apple identity-token verification in the
    // identity module. Both need the same four answers — signature, issuer, audience and
    // expiry — and a second copy of this is a second place for one of them to go missing.
    public static org.springframework.security.oauth2.core.OAuth2TokenValidator<org.springframework.security.oauth2.jwt.Jwt>
            validators(String issuer, String audience) {
        return new DelegatingOAuth2TokenValidator<>(JwtValidators.createDefaultWithIssuer(issuer),
                token -> token.getExpiresAt() != null && token.getAudience() != null && token.getAudience().contains(audience)
                        ? OAuth2TokenValidatorResult.success()
                        : OAuth2TokenValidatorResult.failure(new OAuth2Error("invalid_token")));
    }
}
