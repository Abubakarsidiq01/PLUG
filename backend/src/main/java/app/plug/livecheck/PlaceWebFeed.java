package app.plug.livecheck;

import app.plug.foundation.ExternalCall;
import io.micrometer.observation.ObservationRegistry;
import org.springframework.beans.factory.annotation.Autowired;
import app.plug.livecheck.LiveCheckPolicy.Topic;
import com.fasterxml.jackson.annotation.JsonProperty;
import com.fasterxml.jackson.databind.DeserializationFeature;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.time.Clock;
import java.time.Instant;
import java.util.HashMap;
import java.util.Map;
import java.util.stream.Collectors;
import javax.net.ssl.HttpsURLConnection;
import org.springframework.scheduling.annotation.Scheduled;

/// Pull one operator-configured public catalog. Never construct an upstream request from an Ask.
/// All request handlers use the in-memory snapshot, including when the provider is unavailable.
public final class PlaceWebFeed {
    @Autowired private ObservationRegistry observations = ObservationRegistry.NOOP;

    private static final int MAX_BYTES = 262144;
    private static final int MAX_AGE_SECONDS = 86400;
    private final ObjectMapper mapper;
    private final Clock clock;
    private final String url;
    private volatile Map<Key, WebAnswer> snapshot = Map.of();

    public record WebAnswer(String headline, String summary, String sourceName, Instant retrievedAt) {
        @JsonProperty(value = "truth_label", access = JsonProperty.Access.READ_ONLY)
        public String truthLabel() { return "not_verified"; }
        @JsonProperty(value = "verified", access = JsonProperty.Access.READ_ONLY)
        public boolean verified() { return false; }
    }
    private record Key(String placeId, Topic topic) {}
    private record Entry(String placeId, Topic topic, String headline, String summary,
                         String sourceName, Instant retrievedAt) {}

    public PlaceWebFeed(ObjectMapper mapper, Clock clock, String url) {
        this.mapper = mapper;
        this.clock = clock;
        this.url = url;
    }

    @Scheduled(fixedDelay = 300000)
    public void refresh() {
        if (url.isBlank()) return;
        try {
            URI uri = URI.create(url);
            if (!"https".equalsIgnoreCase(uri.getScheme()) || uri.getHost() == null
                    || uri.getUserInfo() != null || uri.getFragment() != null) {
                snapshot = Map.of();
                return;
            }
            var connection = (HttpsURLConnection) uri.toURL().openConnection();
            try (var call = ExternalCall.start(observations, ExternalCall.Operation.PLACE_FEED)) {
                connection.setInstanceFollowRedirects(false);
                connection.setUseCaches(false);
                connection.setConnectTimeout(2000);
                connection.setReadTimeout(3000);
                connection.setRequestProperty("Accept", "application/json");
                if (connection.getResponseCode() != 200) throw new IOException("Feed unavailable");
                try (InputStream data = connection.getInputStream()) {
                    replace(data.readNBytes(MAX_BYTES + 1));
                    call.success();
                }
            } finally {
                connection.disconnect();
            }
        } catch (IOException | RuntimeException unavailable) {
            Instant now = clock.instant();
            snapshot = snapshot.entrySet().stream()
                    .filter(entry -> fresh(entry.getValue().retrievedAt(), now))
                    .collect(Collectors.toUnmodifiableMap(Map.Entry::getKey, Map.Entry::getValue));
        }
    }

    public void replace(byte[] data) {
        Map<Key, WebAnswer> next = new HashMap<>();
        try {
            if (data.length > MAX_BYTES) throw new IOException("Oversized feed");
            var entries = mapper.readerFor(Entry[].class)
                    .with(DeserializationFeature.FAIL_ON_UNKNOWN_PROPERTIES, DeserializationFeature.FAIL_ON_TRAILING_TOKENS)
                    .<Entry[]>readValue(data);
            Instant now = clock.instant();
            for (var entry : entries) {
                if (entry == null || entry.placeId() == null || !entry.placeId().matches("plc_[A-Za-z0-9-]{1,60}")
                        || entry.topic() == null || !valid(entry.headline(), 80) || !valid(entry.summary(), 400)
                        || !valid(entry.sourceName(), 120) || !fresh(entry.retrievedAt(), now)) continue;
                var answer = new WebAnswer(entry.headline(), entry.summary(), entry.sourceName(), entry.retrievedAt());
                next.merge(new Key(entry.placeId(), entry.topic()), answer,
                        (a, b) -> b.retrievedAt().isAfter(a.retrievedAt()) ? b : a);
            }
            snapshot = Map.copyOf(next);
        } catch (IOException | RuntimeException malformed) {
            snapshot = Map.of();
        }
    }

    private static boolean valid(String text, int max) {
        return text != null && !text.isBlank() && text.length() <= max
                && text.codePoints().noneMatch(Character::isISOControl);
    }

    private static boolean fresh(Instant retrieved, Instant now) {
        return retrieved != null && !retrieved.isAfter(now) && retrieved.isAfter(now.minusSeconds(MAX_AGE_SECONDS));
    }

    public WebAnswer lookup(String placeId, Topic topic, Instant now) {
        var result = snapshot.get(new Key(placeId, topic));
        return result != null && fresh(result.retrievedAt(), now) ? result : null;
    }
}
