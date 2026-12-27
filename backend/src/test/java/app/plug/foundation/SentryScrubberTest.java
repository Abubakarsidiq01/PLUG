package app.plug.foundation;

import static org.assertj.core.api.Assertions.assertThat;

import io.sentry.SentryEvent;
import io.sentry.protocol.Message;
import io.sentry.protocol.Request;
import io.sentry.protocol.SentryException;
import io.sentry.protocol.User;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

class SentryScrubberTest {
    @Test
    void stripsRequestUserAndSensitiveText() {
        var event = new SentryEvent();
        var request = new Request();
        request.setData("{\"phone\":\"+15551234567\"}");
        request.setCookies("sid=abc");
        request.setQueryString("token=abc");
        request.setHeaders(Map.of("Authorization", "Bearer abc.def", "User-Agent", "Plug/1", "X-Request-Id", "req_1"));
        event.setRequest(request);
        var user = new User();
        user.setEmail("a@b.com");
        user.setIpAddress("1.2.3.4");
        event.setUser(user);
        var message = new Message();
        message.setFormatted("call +1 (555) 123-4567 or a@b.com with Bearer abc.def-123");
        event.setMessage(message);
        var exception = new SentryException();
        exception.setValue("failed for 555-123-4567 mail x.y@z.org");
        event.setExceptions(List.of(exception));

        var out = new SentryScrubber().execute(event, new io.sentry.Hint());

        assertThat(out.getRequest().getData()).isNull();
        assertThat(out.getRequest().getCookies()).isNull();
        assertThat(out.getRequest().getQueryString()).isNull();
        assertThat(out.getRequest().getHeaders()).containsOnlyKeys("User-Agent", "X-Request-Id");
        assertThat(out.getUser()).isNull();
        assertThat(out.getMessage().getFormatted()).isEqualTo("call [phone] or [email] with [token]");
        assertThat(out.getExceptions().get(0).getValue()).isEqualTo("failed for [phone] mail [email]");
    }
}
