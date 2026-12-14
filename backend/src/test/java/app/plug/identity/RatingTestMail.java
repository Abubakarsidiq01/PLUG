package app.plug.identity;

import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;

@TestConfiguration
public class RatingTestMail {
    private String token;
    public String token() { return token; }

    @Bean @Primary StaffMailer capturedRatingMail() {
        return new StaffMailer() {
            @Override public boolean isAvailable() { return true; }
            @Override public void send(String to, String subject, String text) {
                token = text.substring(text.lastIndexOf(' ') + 1);
            }
        };
    }
}
