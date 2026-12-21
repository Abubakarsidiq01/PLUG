package app.plug.request;

import app.plug.foundation.ApiException;
import java.util.regex.Pattern;

final class IdempotencyKey {
    private static final Pattern FORMAT = Pattern.compile("[A-Za-z0-9_-]{16,128}");

    private IdempotencyKey() {}

    static boolean valid(String key) {
        return key != null && FORMAT.matcher(key).matches();
    }

    static void require(String key) {
        require(key, "Provide a valid idempotency key.");
    }

    static void require(String key, String message) {
        if (!valid(key)) throw ApiException.validation("Idempotency-Key", "invalid", message);
    }
}
