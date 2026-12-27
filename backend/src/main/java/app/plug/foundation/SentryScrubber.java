package app.plug.foundation;

import io.sentry.Hint;
import io.sentry.SentryEvent;
import io.sentry.SentryOptions;
import io.sentry.protocol.SentryException;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;
import org.springframework.stereotype.Component;

/// Runs on every Sentry event before it leaves the process (manual §25: no sensitive value off the box).
/// Drops request body, cookies, query string, user, and every header outside a small allowlist;
/// masks phone numbers, emails and bearer tokens in the message and exception values.
@Component
public class SentryScrubber implements SentryOptions.BeforeSendCallback {
    private static final Set<String> HEADERS = Set.of("user-agent", "x-request-id");
    private static final Pattern BEARER = Pattern.compile("(?i)bearer\\s+[A-Za-z0-9._~+/=-]+");
    private static final Pattern EMAIL = Pattern.compile("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}");
    private static final Pattern PHONE = Pattern.compile("\\+?\\d[\\d\\s().-]{7,}\\d");

    @Override
    public SentryEvent execute(SentryEvent event, Hint hint) {
        var request = event.getRequest();
        if (request != null) {
            request.setData(null);
            request.setCookies(null);
            request.setQueryString(null);
            request.setEnvs(null);
            Map<String, String> kept = new LinkedHashMap<>();
            if (request.getHeaders() != null) {
                request.getHeaders().forEach((name, value) -> {
                    if (HEADERS.contains(name.toLowerCase(java.util.Locale.ROOT))) kept.put(name, value);
                });
            }
            request.setHeaders(kept);
        }
        event.setUser(null);
        event.setBreadcrumbs(null);
        var message = event.getMessage();
        if (message != null) {
            message.setMessage(scrub(message.getMessage()));
            message.setFormatted(scrub(message.getFormatted()));
            message.setParams(null);
        }
        if (event.getExceptions() != null) {
            for (SentryException exception : event.getExceptions()) exception.setValue(scrub(exception.getValue()));
        }
        return event;
    }

    static String scrub(String text) {
        if (text == null) return null;
        String out = BEARER.matcher(text).replaceAll("[token]");
        out = EMAIL.matcher(out).replaceAll("[email]");
        return PHONE.matcher(out).replaceAll("[phone]");
    }
}
