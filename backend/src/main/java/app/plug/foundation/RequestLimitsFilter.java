package app.plug.foundation;

import app.plug.identity.CallerAddress;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ReadListener;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletInputStream;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletRequestWrapper;
import jakarta.servlet.http.HttpServletResponse;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;
import org.springframework.web.util.UrlPathHelper;

@Component
@Order(Ordered.HIGHEST_PRECEDENCE + 20)
public class RequestLimitsFilter extends OncePerRequestFilter {
    private static final int MAX_BODY = 16_384;
    // Per network (a /24 or /48) and minute. An active app refreshes every 15 minutes, so 300 refreshes cover
    // about 4,500 phones behind one shared address; the token cannot be guessed, so this only bounds load.
    // Sign-ins are rare, and a bad one can make the server fetch a provider's keys, so they get far fewer.
    private static final int REFRESHES = 300;
    private static final int SIGN_INS = 30;
    private static final Set<String> SIGN_IN_PATHS =
            Set.of("/v1/auth/google", "/v1/auth/apple", "/v1/staff/invites/accept");
    // Shared with the identity module's one-time-code limits through FixedWindowLimiter,
    // so the bucket cap and sweep behaviour are defined in one place.
    private final FixedWindowLimiter limiter = new FixedWindowLimiter(4096);
    // Dedicated bucket for guest session minting so a guest flood cannot crowd out API callers.
    private final FixedWindowLimiter guestMintLimiter = new FixedWindowLimiter(4096);
    // Its own buckets, so sign-in traffic and API reads cannot use up each other's budget.
    private final FixedWindowLimiter authLimiter = new FixedWindowLimiter(4096);
    private final int limit;
    private final int guestMintLimit;
    private final RateWindow window;
    @Value("${plug.requests-v2.enabled:false}")
    private boolean requestsV2;
    @Value("${plug.supplier-messaging.enabled:false}")
    private boolean supplierMessaging;

    public RequestLimitsFilter(int limit, RateWindow window) {
        this(limit, 5, window);
    }

    @org.springframework.beans.factory.annotation.Autowired
    public RequestLimitsFilter(@Value("${plug.requests-per-minute}") int limit,
            @Value("${plug.guest-mint-per-minute:5}") int guestMintLimit, RateWindow window) {
        if (limit < 1) throw new IllegalArgumentException("The request limit must be positive.");
        if (guestMintLimit < 1) throw new IllegalArgumentException("The guest mint limit must be positive.");
        this.limit = limit;
        this.guestMintLimit = guestMintLimit;
        this.window = window;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        // Match the decoded application path, as the controller does. Comparing the
        // raw URI lets /v1/%72equests reach the same controller without these limits.
        String path = UrlPathHelper.defaultInstance.getPathWithinApplication(request);
        if (path.startsWith("/v1/auth/") || path.startsWith("/v1/staff/")) {
            if (request.getMethod().equals("POST")) {
                String network = CallerAddress.prefixOf(request);
                if (path.equals("/v1/auth/guest")
                        && refused(guestMintLimiter, network + ":guest", guestMintLimit, request, response)) return;
                if (path.equals("/v1/auth/refresh")
                        && refused(authLimiter, network + ":refresh", REFRESHES, request, response)) return;
                if (SIGN_IN_PATHS.contains(path)
                        && refused(authLimiter, network + ":sign-in", SIGN_INS, request, response)) return;
            }
            capBody(request, response, chain, MAX_BODY);
            return;
        }
        boolean v2Route = requestsV2 && (path.equals("/v1/reports") || path.equals("/v1/me/privacy")
                || path.equals("/v1/me/notifications") || path.startsWith("/v1/me/blocks/") || path.equals("/v1/now") || path.startsWith("/v1/scout/") || path.startsWith("/v1/neighbors/")
                || path.startsWith("/v1/ratings/") || path.equals("/v1/admin/reports") || path.startsWith("/v1/admin/reports/")
                || path.equals("/v1/admin/recovery") || path.matches("/v1/admin/requests/[^/]+/recovery(/challenge)?")
                || path.startsWith("/v1/admin/cases/") || path.equals("/v1/me/reputation/v2")
                || path.equals("/v1/live-checks") || path.startsWith("/v1/live-checks/") || path.startsWith("/v1/requests/") || path.equals("/v1/bookings") || path.equals("/v1/asks")
                || path.startsWith("/v1/asks/") || path.startsWith("/v1/providers/") || path.equals("/v1/me/devices"));
        // P3.S2: the public supplier opt-in shares the per-address creation budget and the body cap.
        boolean optIn = supplierMessaging && path.equals("/v1/suppliers/opt-in");
        // P3.S3: the Twilio webhooks get the 16 KiB body cap only. Every request comes from Twilio's
        // addresses, so a per-address limit would drop real replies; the signature is their gate.
        boolean webhook = path.equals("/v1/webhooks/twilio/inbound") || path.equals("/v1/webhooks/twilio/status");
        if (!path.equals("/v1/requests") && !v2Route && !optIn && !webhook) {
            chain.doFilter(request, response);
            return;
        }
        // CallerAddress believes a forwarded address only from the host's own header or a listed proxy.
        // Both entry points share one creation budget, so switching endpoints cannot double it.
        boolean creation = (requestsV2 && (path.equals("/v1/requests") || path.equals("/v1/asks")) || optIn)
                && request.getMethod().equals("POST");
        String key = CallerAddress.of(request) + (creation ? ":create" : ":read");
        if (!webhook && refused(limiter, key, creation ? 30 : limit, request, response)) return;
        capBody(request, response, chain, requestsV2 && path.equals("/v1/providers/skills") ? 98_304 : MAX_BODY);
    }

    // Answers 429 and returns true when this key has used up its window.
    private boolean refused(FixedWindowLimiter counter, String key, int maximum, HttpServletRequest request,
            HttpServletResponse response) throws IOException {
        if (counter.tryConsume(key, maximum, window.length())) return false;
        int retryAfter = (int) counter.secondsUntilReset(key, window.length());
        response.setHeader("Retry-After", String.valueOf(retryAfter));
        HttpErrors.write(request, response, 429, "rate_limited", "Too many requests. Try again shortly.",
                List.of(), retryAfter);
        return true;
    }

    private static void capBody(HttpServletRequest request, HttpServletResponse response, FilterChain chain, int bodyLimit)
            throws ServletException, IOException {
        if (!request.getMethod().equals("POST") && !request.getMethod().equals("PUT")) {
            chain.doFilter(request, response);
            return;
        }
        // Read one extra byte to detect oversized chunked requests as well as declared lengths.
        // "payload_too_large" is not in the frozen error-code vocabulary (manual.docx §18.2), so this
        // maps to validation_failed with a details entry that names the actual problem.
        if (request.getContentLengthLong() > bodyLimit) {
            tooLarge(request, response);
            return;
        }
        byte[] body = request.getInputStream().readNBytes(bodyLimit + 1);
        if (body.length > bodyLimit) {
            tooLarge(request, response);
            return;
        }
        chain.doFilter(new HttpServletRequestWrapper(request) {
            @Override
            public ServletInputStream getInputStream() {
                var input = new ByteArrayInputStream(body);
                return new ServletInputStream() {
                    @Override public int read() { return input.read(); }
                    @Override public boolean isFinished() { return input.available() == 0; }
                    @Override public boolean isReady() { return true; }
                    @Override public void setReadListener(ReadListener listener) {
                        throw new UnsupportedOperationException("Request intake uses blocking reads.");
                    }
                };
            }
        }, response);
    }

    private static void tooLarge(HttpServletRequest request, HttpServletResponse response) throws IOException {
        HttpErrors.write(request, response, 413, "validation_failed", "The request body is too large.",
                List.of(Map.of("field", "body", "code", "too_large")), null);
    }
}
