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
        String incoming = request.getHeader(HEADER);
        String requestId = isValid(incoming) ? incoming : "req_" + UUID.randomUUID();
        request.setAttribute(REQUEST_ATTRIBUTE, requestId);
        MDC.put("request_id", requestId);
        MDC.put("route", request.getMethod() + " " + safePath(request.getRequestURI()));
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
            log.info("http_request request_id={} method={} path={} status={}",
                    requestId, request.getMethod(), safePath(request.getRequestURI()), response.getStatus());
            MDC.clear();
        }
    }

    private String safeResourcePath(String path) {
        if (path.matches("/v1/me/blocks/[^/]+")) return "/v1/me/blocks/{interaction_id}";
        if (path.matches("/v1/live-checks/[^/]+/stop")) return "/v1/live-checks/{check_id}/stop";
        if (path.matches("/v1/live-checks/[^/]+")) return "/v1/live-checks/{check_id}";
        if (path.matches("/v1/scout/tasks/[^/]+/answer")) return "/v1/scout/tasks/{task_id}/answer";
        if (path.matches("/v1/requests/[^/]+")) return "/v1/requests/{request_id}";
        if (path.matches("/v1/asks/[^/]+")) return "/v1/asks/{ask_id}";
        if (path.matches("/v1/asks/[^/]+/clarifications")) return "/v1/asks/{ask_id}/clarifications";
        for (String suffix : java.util.List.of("offers", "clarifications", "cancel", "select")) {
            if (path.matches("/v1/requests/[^/]+/" + suffix)) return "/v1/requests/{request_id}/" + suffix;
        }
        for (String suffix : java.util.List.of("decline", "reservation")) {
            if (path.matches("/v1/providers/me/inbox/[^/]+/" + suffix)) return "/v1/providers/me/inbox/{match_id}/" + suffix;
        }
        if (path.matches("/v1/admin/reports/[^/]+/challenge")) return "/v1/admin/reports/{case_id}/challenge";
        if (path.matches("/v1/admin/reports/[^/]+/decision")) return "/v1/admin/reports/{case_id}/decision";
        if (path.matches("/v1/admin/staff/[^/]+/disable")) return "/v1/admin/staff/{user_id}/disable";
        if (path.matches("/v1/admin/requests/[^/]+/recovery")) return "/v1/admin/requests/{request_id}/recovery";
        if (path.matches("/v1/admin/requests/[^/]+/recovery/challenge")) return "/v1/admin/requests/{request_id}/recovery/challenge";
        if (path.matches("/v1/admin/requests/[^/]+/matches")) return "/v1/admin/requests/{request_id}/matches";
        return path.startsWith("/v1/me/sessions/") ? "/v1/me/sessions/{session_id}" : "unmapped";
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
            case "/v1/me/privacy", "/v1/me/notifications", "/v1/reports", "/health", "/health/ready", "/v1/requests", "/actuator/health",
                    "/actuator/health/readiness", "/actuator/health/liveness",
                    "/v1/auth/apple", "/v1/auth/google", "/v1/auth/phone/start", "/v1/auth/phone/verify",
                    "/v1/auth/guest", "/v1/auth/refresh", "/v1/auth/logout",
                    "/v1/providers/me/inbox", "/v1/me/devices", "/v1/me", "/v1/me/consent", "/v1/me/sessions",
                    "/v1/now", "/v1/live-checks", "/v1/scout/preferences", "/v1/scout/tasks",
                    "/v1/asks", "/v1/providers/skills", "/v1/providers/skills/propose", "/v1/providers/me",
                    "/v1/admin/recovery", "/v1/admin/reports", "/v1/admin/skills", "/v1/admin/skills/gaps", "/v1/admin/classifications", "/v1/admin/refusals",
                    "/v1/staff/login", "/v1/staff/login/verify", "/v1/staff/invites/accept",
                    "/v1/admin/staff", "/v1/admin/staff/invites" -> path;
            default -> safeResourcePath(path);
        };
    }
}
