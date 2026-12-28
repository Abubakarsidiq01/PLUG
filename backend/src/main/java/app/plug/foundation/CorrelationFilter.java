package app.plug.foundation;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.slf4j.MDC;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

// Every request gets an ID. It goes into the MDC, into every log line, into the response
// header, and into the client's diagnostics. This filter is what makes "find the same
// request in both logs" possible at the connected checkpoint. Header name and semantics
// follow the frozen Phase 0 contract: manual.docx §19.2.
@Component
@Order(Ordered.HIGHEST_PRECEDENCE + 10)
public class CorrelationFilter extends OncePerRequestFilter {
    public static final String HEADER = "X-Request-Id";
    public static final String REQUEST_ATTRIBUTE = "requestId";

    private static final Logger log = LoggerFactory.getLogger(CorrelationFilter.class);

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        long started = System.nanoTime();
        String route = safePath(request.getRequestURI());
        String incoming = request.getHeader(HEADER);
        String requestId = isValid(incoming) ? incoming : "req_" + UUID.randomUUID();
        request.setAttribute(REQUEST_ATTRIBUTE, requestId);
        MDC.put("request_id", requestId);
        MDC.put("route", request.getMethod() + " " + route);
        response.setHeader(HEADER, requestId);
        response.setHeader("Cache-Control", "no-store");
        response.setHeader("X-Content-Type-Options", "nosniff");
        response.setHeader("X-Frame-Options", "DENY");
        response.setHeader("Referrer-Policy", "no-referrer");
        response.setHeader("Permissions-Policy", "camera=(), microphone=(), geolocation=()");
        response.setHeader("Cross-Origin-Resource-Policy", "same-origin");
        if (request.isSecure()) response.setHeader("Strict-Transport-Security", "max-age=31536000");
        response.setHeader("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'");
        try {
            chain.doFilter(request, response);
        } finally {
            log.info("http_request request_id={} method={} path={} status={} duration_ms={}",
                    requestId, request.getMethod(), route, response.getStatus(),
                    (System.nanoTime() - started) / 1_000_000.0);
            MDC.clear();
        }
    }

    private record Route(String template, java.util.regex.Pattern pattern) {
        Route(String template) {
            this(template, java.util.regex.Pattern.compile(template.replaceAll("[{][a-z_]+[}]", "[^/]+")));
        }
    }

    private static final java.util.List<Route> RESOURCES = java.util.List.of(
            new Route("/v1/requests/{request_id}"),
            new Route("/v1/requests/{request_id}/clarifications"),
            new Route("/v1/requests/{request_id}/offers"),
            new Route("/v1/requests/{request_id}/cancel"),
            new Route("/v1/asks/{ask_id}"),
            new Route("/v1/asks/{ask_id}/clarifications"),
            new Route("/v1/me/sessions/{session_id}"),
            new Route("/v1/admin/staff/{user_id}/disable"),
            new Route("/v1/ratings/{rating_id}/disputes"),
            new Route("/v1/admin/requests/{request_id}/recovery/challenge"),
            new Route("/v1/admin/requests/{request_id}/recovery"),
            new Route("/v1/admin/reports/{case_id}/challenge"),
            new Route("/v1/admin/reports/{case_id}/decision"),
            new Route("/v1/admin/cases/{case_id}/challenge"),
            new Route("/v1/admin/cases/{case_id}/decision"),
            new Route("/v1/requests/{request_id}/outcome"),
            new Route("/v1/requests/{request_id}/rating"),
            new Route("/v1/requests/{request_id}/select"),
            new Route("/v1/providers/me/inbox/{match_id}/decline"),
            new Route("/v1/providers/me/inbox/{match_id}/reservation"),
            new Route("/v1/admin/suppliers/{supplier_id}"),
            new Route("/v1/admin/suppliers/{supplier_id}/verification"),
            new Route("/v1/admin/requests/{request_id}/matches"),
            new Route("/v1/admin/providers/{user_id}/standing"),
            new Route("/v1/live-checks/{check_id}"),
            new Route("/v1/live-checks/{check_id}/stop"),
            new Route("/v1/scout/tasks/{task_id}/answer"),
            new Route("/v1/me/blocks/{interaction_id}"),
            new Route("/v1/neighbors/me/asks/{ask_id}/reply"),
            new Route("/v1/requests/{request_id}/neighbor-replies"),
            new Route("/v1/requests/{request_id}/neighbor-replies/{reply_id}/accept"),
            new Route("/v1/neighbors/replies/{reply_id}/messages"),
            new Route("/v1/neighbors/replies/{reply_id}/messages/close"));

    private String safeResourcePath(String path) {
        for (Route route : RESOURCES) {
            if (route.pattern().matcher(path).matches()) return route.template();
        }
        return "unmapped";
    }

    // Never trust a client-supplied ID into logs without constraining it.
    private boolean isValid(String value) {
        return value != null && value.length() <= 64 && value.matches("[A-Za-z0-9_\\-]+");
    }

    private String safePath(String path) {
        // Unknown paths may contain private information or log-control characters. A route
        // is only ever logged once it appears here, which also keeps identifiers out of the
        // log: /v1/me/sessions/ses_... collapses to its template rather than the real id.
        return switch (path) {
            case "/v1/me/reputation/v2", "/v1/providers/me/ratings", "/v1/admin/ratings",
                    "/v1/suppliers/opt-in", "/v1/webhooks/twilio/inbound", "/v1/webhooks/twilio/status",
                    "/v1/admin/suppliers", "/v1/admin/messages", "/v1/admin/opt-outs",
                    "/v1/admin/providers", "/v1/live-checks/trends", "/v1/live-checks/places",
                    "/v1/me/privacy", "/v1/me/notifications", "/v1/reports", "/health", "/health/ready", "/v1/bookings", "/v1/requests", "/actuator/health",
                    "/actuator/health/readiness", "/actuator/health/liveness",
                    "/v1/auth/apple", "/v1/auth/google", "/v1/auth/phone/start", "/v1/auth/phone/verify",
                    "/v1/auth/guest", "/v1/auth/refresh", "/v1/auth/logout",
                    "/v1/providers/me/inbox", "/v1/me/devices", "/v1/me", "/v1/me/consent", "/v1/me/sessions",
                    "/v1/now", "/v1/live-checks", "/v1/scout/preferences", "/v1/neighbors/me/preferences", "/v1/neighbors/me/asks", "/v1/scout/tasks",
                    "/v1/asks", "/v1/providers/skills", "/v1/providers/skills/propose", "/v1/providers/me",
                    "/v1/admin/recovery", "/v1/admin/reports", "/v1/admin/skills", "/v1/admin/skills/gaps", "/v1/admin/classifications", "/v1/admin/refusals",
                    "/v1/staff/login", "/v1/staff/login/verify", "/v1/staff/invites/accept",
                    "/v1/admin/staff", "/v1/admin/staff/invites" -> path;
            default -> safeResourcePath(path);
        };
    }
}
