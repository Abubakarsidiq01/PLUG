package app.plug.foundation;

import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.mock.web.MockFilterChain;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RateLimitTest {
    @Test
    void newClientsCannotGrowTheTrackingTableWithoutLimit() throws Exception {
        var filter = new RequestLimitsFilter(2, RateWindow.MINUTE);
        for (int i = 0; i <= 4096; i++) {
            var request = new MockHttpServletRequest("POST", "/v1/requests");
            request.setRemoteAddr("client-" + i);
            var response = new MockHttpServletResponse();
            filter.doFilter(request, response, new MockFilterChain());
            assertEquals(i == 4096 ? 429 : 200, response.getStatus());
        }
    }

    @Test
    void forwardedHeadersCannotBypassTheLimit() throws Exception {
        var filter = new RequestLimitsFilter(2, RateWindow.MINUTE);
        for (int i = 0; i < 3; i++) {
            var request = new MockHttpServletRequest("POST", "/v1/requests");
            request.setRemoteAddr("127.0.0.1");
            request.addHeader("X-Forwarded-For", "10.0.0." + i);
            request.setContent("{}".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            var response = new MockHttpServletResponse();
            filter.doFilter(request, response, new MockFilterChain());
            assertEquals(i == 2 ? 429 : 200, response.getStatus());
            if (i == 2) {
                // Retry-After is the time left on this bucket, never more than the window.
                int retryAfter = Integer.parseInt(response.getHeader("Retry-After"));
                assertTrue(retryAfter >= 1 && retryAfter <= RateWindow.MINUTE.retryAfterSeconds());
                assertTrue(response.getContentAsString().contains("\"retry_after_seconds\":" + retryAfter));
            }
        }
    }

    private static int post(RequestLimitsFilter filter, String path, int bytes) throws Exception {
        var request = new MockHttpServletRequest("POST", path);
        request.setRemoteAddr("203.0.113.9");
        request.setContent(new byte[bytes]);
        var response = new MockHttpServletResponse();
        filter.doFilter(request, response, new MockFilterChain());
        return response.getStatus();
    }

    @Test
    void signInsAreLimitedPerNetworkAndNeverUseUpTheRefreshBudget() throws Exception {
        var filter = new RequestLimitsFilter(2, RateWindow.MINUTE);
        String[] signIns = {"/v1/auth/google", "/v1/auth/apple", "/v1/staff/invites/accept"};
        for (int i = 0; i < 30; i++) assertEquals(200, post(filter, signIns[i % 3], 2));
        for (String path : signIns) assertEquals(429, post(filter, path, 2));
        for (int i = 0; i < 300; i++) assertEquals(200, post(filter, "/v1/auth/refresh", 2));
        assertEquals(429, post(filter, "/v1/auth/refresh", 2));
    }

    @Test
    void everyAuthAndStaffRouteCapsItsBody() throws Exception {
        var filter = new RequestLimitsFilter(2, RateWindow.MINUTE);
        for (String path : new String[] {"/v1/auth/google", "/v1/auth/apple", "/v1/auth/refresh", "/v1/auth/guest",
                "/v1/auth/phone/start", "/v1/auth/phone/verify", "/v1/auth/logout", "/v1/staff/login",
                "/v1/staff/login/verify", "/v1/staff/invites/accept"}) {
            assertEquals(200, post(filter, path, 16_384), path);
            assertEquals(413, post(filter, path, 16_385), path);
        }
    }
}
