package app.plug.foundation;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;

import org.junit.jupiter.api.Test;
import org.slf4j.MDC;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;

@org.junit.jupiter.api.extension.ExtendWith(org.springframework.boot.test.system.OutputCaptureExtension.class)
class CorrelationFilterTest {
    @Test void timingsUseOnlySafeRoutes(org.springframework.boot.test.system.CapturedOutput logs) throws Exception {
        assertRoute("/v1/live-checks/places", "/v1/live-checks/places");
        assertRoute("/v1/admin/providers/private123/standing", "/v1/admin/providers/{user_id}/standing");
        assertRoute("/v1/ratings/private123/disputes", "/v1/ratings/{rating_id}/disputes");
        org.assertj.core.api.Assertions.assertThat(logs.getAll())
                .contains("status=200 duration_ms=").doesNotContain("private123");
    }

    @Test
    void bookingRoutesExposeOnlyTheirTemplates() throws Exception {
        assertRoute("/v1/providers/me/inbox", "/v1/providers/me/inbox");
        assertRoute("/v1/requests/req_private/select", "/v1/requests/{request_id}/select");
        assertRoute("/v1/providers/me/inbox/mat_private/reservation", "/v1/providers/me/inbox/{match_id}/reservation");
        assertRoute("/v1/providers/me/inbox/mat_private/decline", "/v1/providers/me/inbox/{match_id}/decline");
        assertRoute("/v1/providers/me/inbox/mat_private/unknown", "unmapped");
    }

    private void assertRoute(String path, String expected) throws Exception {
        var request = new MockHttpServletRequest("POST", path);
        new CorrelationFilter().doFilter(request, new MockHttpServletResponse(),
                (req, res) -> assertEquals("POST " + expected, MDC.get("route")));
    }

    @Test
    void unknownPathsAreRedactedThroughoutTheRequest() throws Exception {
        var request = new MockHttpServletRequest("GET", "/private/customer-phone-number");
        request.addHeader("X-Request-Id", "invalid\r\nidentifier");
        var response = new MockHttpServletResponse();
        new CorrelationFilter().doFilter(request, response, (req, res) -> {
            assertEquals("GET unmapped", MDC.get("route"));
            assertNotNull(MDC.get("request_id"));
            assertEquals(MDC.get("request_id"), response.getHeader("X-Request-Id"));
        });
        assertNull(MDC.get("request_id"));
        assertNull(MDC.get("route"));
    }
}
