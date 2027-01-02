package app.plug.identity;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.catchThrowableOfType;

import com.sun.net.httpserver.HttpServer;
import java.net.InetSocketAddress;
import java.net.URI;
import org.junit.jupiter.api.Test;

class StaffMailerTest {
    @Test
    void refusedAndUnreachableMailHaveFixedCategories() throws Exception {
        var server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", exchange -> {
            exchange.sendResponseHeaders(422, -1);
            exchange.close();
        });
        server.start();
        var mailer = new StaffMailer.Resend("test-key", "PLUG <staff@example.com>",
                URI.create("http://127.0.0.1:" + server.getAddress().getPort() + "/"));
        assertThat(reason(mailer)).isEqualTo("refused_422");
        server.stop(0);
        assertThat(reason(mailer)).isEqualTo("unreachable");
    }

    private static String reason(StaffMailer mailer) {
        return catchThrowableOfType(StaffMailer.Undelivered.class,
                () -> mailer.send("person@example.com", "subject", "text")).reason();
    }
}
