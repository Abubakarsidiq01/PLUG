package app.plug.identity;

import static org.assertj.core.api.Assertions.assertThat;

import app.plug.foundation.RateWindow;
import app.plug.foundation.RequestLimitsFilter;
import java.util.List;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockFilterChain;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;

/// Per-address limits count the connection, except that a listed proxy (the staff console's
/// server) may say whose request it is passing on. Nobody else can.
class CallerAddressTest {
    @AfterEach void trustNobody() {
        CallerAddress.trust(List.of());
        CallerAddress.readFrom("");
    }

    static MockHttpServletRequest from(String address, String forwarded) {
        var request = new MockHttpServletRequest();
        request.setRemoteAddr(address);
        if (forwarded != null) request.addHeader("X-Forwarded-For", forwarded);
        return request;
    }

    @Test void onlyAListedProxyCanPassOnItsCallersAddress() {
        assertThat(CallerAddress.prefixOf(from("203.0.113.9", "198.51.100.7"))).isEqualTo("203.0.113.0/24");
        CallerAddress.trust(List.of("10.0.0.5"));
        assertThat(CallerAddress.prefixOf(from("10.0.0.5", "198.51.100.7"))).isEqualTo("198.51.100.0/24");
        // The caller's own entries come first; only the proxy's last hop is believed.
        assertThat(CallerAddress.prefixOf(from("10.0.0.5", "1.2.3.4, 198.51.100.7"))).isEqualTo("198.51.100.0/24");
        assertThat(CallerAddress.prefixOf(from("10.0.0.5", "not an address"))).isEqualTo("10.0.0.0/24");
        assertThat(CallerAddress.prefixOf(from("203.0.113.9", "198.51.100.7"))).isEqualTo("203.0.113.0/24");
    }

    @Test void theProxysOwnHeaderLineIsReadLast() {
        CallerAddress.trust(List.of("10.0.0.5"));
        var twoLines = from("10.0.0.5", "1.2.3.4");
        twoLines.addHeader("X-Forwarded-For", "198.51.100.7");
        assertThat(CallerAddress.prefixOf(twoLines)).isEqualTo("198.51.100.0/24");
        // An empty last entry is not an invitation to believe the one before it.
        assertThat(CallerAddress.prefixOf(from("10.0.0.5", "1.2.3.4, "))).isEqualTo("10.0.0.0/24");
    }

    @Test void callersBehindAListedProxyDoNotShareOneRequestLimit() throws Exception {
        CallerAddress.trust(List.of("10.0.0.5"));
        var filter = new RequestLimitsFilter(1, RateWindow.MINUTE);
        for (String caller : new String[] {"198.51.100.7", "198.51.100.8"}) {
            assertThat(status(filter, from("10.0.0.5", caller))).isEqualTo(200);
            assertThat(status(filter, from("10.0.0.5", caller))).isEqualTo(429);
        }
    }

    @Test void anIpv4AddressWrittenAsIpv6IsStillThatIpv4Address() {
        CallerAddress.trust(List.of("10.0.0.5"));
        for (String mapped : new String[] {"::ffff:198.51.100.7", "::FFFF:198.51.100.7", "0:0:0:0:0:ffff:198.51.100.7",
                "::ffff:c633:6407"}) {
            assertThat(CallerAddress.prefixOf(from("10.0.0.5", mapped))).isEqualTo("198.51.100.0/24");
            assertThat(CallerAddress.of(from(mapped, null))).isEqualTo("198.51.100.7");
        }
        assertThat(CallerAddress.prefixOf(from("2001:db8:1:2::7", null))).isEqualTo("2001:db8:1::/48");
    }

    static MockHttpServletRequest throughHost(String... values) {
        var request = from("172.16.0.9", null);
        for (String value : values) request.addHeader("Fly-Client-IP", value);
        return request;
    }

    @Test void theHostsHeaderIsIgnoredUntilItIsNamed() throws Exception {
        assertThat(CallerAddress.of(throughHost("198.51.100.7"))).isEqualTo("172.16.0.9");
        var filter = new RequestLimitsFilter(1, RateWindow.MINUTE);
        assertThat(status(filter, throughHost("198.51.100.7"))).isEqualTo(200);
        assertThat(status(filter, throughHost("198.51.100.8"))).as("a forged address buys nothing").isEqualTo(429);
    }

    @Test void callersBehindTheHostHaveTheirOwnLimits() throws Exception {
        CallerAddress.readFrom("Fly-Client-IP");
        var filter = new RequestLimitsFilter(1, RateWindow.MINUTE);
        for (String caller : new String[] {"198.51.100.7", "198.51.100.8"}) {
            assertThat(status(filter, throughHost(caller))).isEqualTo(200);
            assertThat(status(filter, throughHost(caller))).isEqualTo(429);
        }
        assertThat(CallerAddress.of(throughHost("::ffff:198.51.100.7"))).isEqualTo("198.51.100.7");
        assertThat(CallerAddress.prefixOf(throughHost("198.51.100.7"))).isEqualTo("198.51.100.0/24");
    }

    @Test void aRepeatedMissingOrInvalidHostHeaderFallsBackToTheConnection() {
        CallerAddress.readFrom("Fly-Client-IP");
        assertThat(CallerAddress.of(throughHost())).isEqualTo("172.16.0.9");
        assertThat(CallerAddress.of(throughHost("198.51.100.7", "198.51.100.8"))).isEqualTo("172.16.0.9");
        for (String invalid : new String[] {"", "198.51.100.7, 198.51.100.8", "198.51.100", "198.51.100.256",
                "198.51.100.7.", "abc.de", "localhost", "::::", "1:2:3", "fe80::1%eth0"}) {
            assertThat(CallerAddress.of(throughHost(invalid))).as(invalid).isEqualTo("172.16.0.9");
        }
    }

    @Test void oneIpv6NetworkSharesOneRequestLimit() throws Exception {
        var filter = new RequestLimitsFilter(1, RateWindow.MINUTE);
        assertThat(status(filter, from("2001:db8:1:2::7", null))).isEqualTo(200);
        assertThat(status(filter, from("2001:db8:1:2:aaaa:bbbb:cccc:dddd", null))).isEqualTo(429);
        assertThat(status(filter, from("2001:db8:1:3::7", null))).isEqualTo(200);
        assertThat(CallerAddress.of(from("2001:db8::1", null))).isEqualTo("2001:db8:0:0::/64");
    }

    private static int status(RequestLimitsFilter filter, MockHttpServletRequest request) throws Exception {
        request.setMethod("POST");
        request.setRequestURI("/v1/requests");
        var response = new MockHttpServletResponse();
        filter.doFilter(request, response, new MockFilterChain());
        return response.getStatus();
    }
}
