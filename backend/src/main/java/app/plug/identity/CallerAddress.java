package app.plug.identity;

import jakarta.servlet.http.HttpServletRequest;

// The network identity a rate limit counts against, reduced to a prefix before it is used
// or recorded. A full address is personal data (manual.docx 25.1); a prefix is enough to
// stop one network from exhausting a limit and is what the audit trail keeps.
//
// The address comes from the connection, never from a header a caller controls. A caller
// can write any X-Forwarded-For it likes, and trusting one turns every per-address limit into
// a suggestion. There are two exceptions, both off by default: one header the host itself
// writes (plug.identity.client-address-header), and a proxy listed in
// plug.identity.trusted-proxies (the staff console's server, ADR-013), whose own last hop is believed.
public final class CallerAddress {
    private static final String IPV4 = "((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(?!$)|$)){4}";

    private CallerAddress() {}

    // Proxies allowed to say whose request they are passing on (plug.identity.trusted-proxies),
    // such as the staff console's web server. Empty by default: nobody is trusted.
    private static volatile java.util.Set<String> trustedProxies = java.util.Set.of();
    private static volatile String clientAddressHeader = "";

    static void trust(java.util.Collection<String> proxies) {
        trustedProxies = java.util.Set.copyOf(proxies);
    }

    // The host must overwrite this header on every request, or callers could forge their address.
    // Fly's documentation says its proxy adds Fly-Client-IP, but not that it replaces one the caller
    // sent. That is unverified: test it first (docs/runbooks/fly-neon-staging.md).
    static void readFrom(String header) {
        clientAddressHeader = header.strip();
    }

    // What the per-address request limits count: an IPv4 address, or the /64 of an IPv6 one, because
    // one customer holds a whole /64. Never record it: the audit trail keeps prefixOf.
    public static String of(HttpServletRequest request) {
        String address = resolve(request);
        return address != null && address.indexOf(':') >= 0 ? ipv6Prefix(address, 4) : address;
    }

    private static String resolve(HttpServletRequest request) {
        String address = request.getRemoteAddr();
        String header = clientAddressHeader;
        if (!header.isEmpty()) {
            var values = java.util.Collections.list(request.getHeaders(header));
            if (values.size() == 1) address = parsedOr(values.getFirst().strip(), address);
        }
        address = parsedOr(address, address);
        if (address == null || !trustedProxies.contains(address)) return address;
        // Only a listed proxy's X-Forwarded-For counts, and only the last entry of its last line: the
        // address that proxy itself saw. Anything earlier came from the caller.
        String forwarded = String.join(",", java.util.Collections.list(request.getHeaders("X-Forwarded-For")));
        return parsedOr(forwarded.substring(forwarded.lastIndexOf(',') + 1).strip(), address);
    }

    // The IP address in one fixed spelling, or the fallback when the text is not one. An IPv4 address
    // written as IPv6 (::ffff:a.b.c.d) becomes the IPv4 address. The pattern comes first because
    // getByName looks up anything that is not a literal in DNS.
    private static String parsedOr(String text, String fallback) {
        if (text == null || !text.matches(IPV4) && !text.matches("(?=.*:)[0-9A-Fa-f.:]{2,45}")) return fallback;
        try {
            return java.net.InetAddress.getByName(text).getHostAddress();
        } catch (java.net.UnknownHostException invalid) {
            return fallback;
        }
    }

    private static String ipv6Prefix(String address, int groups) {
        String[] all = address.split(":");
        return String.join(":", java.util.Arrays.copyOf(all, Math.min(groups, all.length))) + "::/" + groups * 16;
    }

    public static String prefixOf(HttpServletRequest request) {
        String address = resolve(request);
        if (address == null || address.isBlank()) {
            return "unknown";
        }
        // IPv6: keep the first three groups, roughly the site a caller was given.
        if (address.indexOf(':') >= 0) return ipv6Prefix(address, 3);
        int lastDot = address.lastIndexOf('.');
        return lastDot < 0 ? address : address.substring(0, lastDot) + ".0/24";
    }
}
