package app.plug.request;

import app.plug.livecheck.LiveCheckPolicy;
import app.plug.livecheck.LivePlaceReader;
import app.plug.livecheck.PlaceWebFeed;

import com.fasterxml.jackson.annotation.JsonInclude;
import jakarta.validation.Valid;
import jakarta.validation.constraints.DecimalMax;
import jakarta.validation.constraints.DecimalMin;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;
import java.time.Instant;
import java.util.List;

public final class RequestPayloads {
    private RequestPayloads() {}

    public interface RequestText {
        String text();

        @com.fasterxml.jackson.annotation.JsonIgnore
        @jakarta.validation.constraints.AssertTrue(message = "Text must contain at most 500 characters.")
        default boolean isTextLengthValid() {
            String value = text();
            return value == null || value.codePointCount(0, value.length()) <= 500;
        }
    }

    @com.fasterxml.jackson.databind.annotation.JsonDeserialize(using = CreateDeserializer.class)
    public record Create(@NotBlank String text,
            @Pattern(regexp = "[a-z][a-z0-9_]{1,39}") String category,
            @Min(1) Integer budgetCents,
            @Pattern(regexp = "[A-Z]{3}") String currency,
            Instant neededBy,
            @Min(100) @Max(50000) Integer maxDistanceM, @NotNull @Valid Location location,
            @Size(min = 1, max = 64) @Pattern(regexp = "[A-Za-z0-9_+/-]+") String timeZone) implements RequestText {
        @Override public String toString() { return "Create[redacted]"; }
    }
    public static class CreateDeserializer extends com.fasterxml.jackson.databind.JsonDeserializer<Create> {
        private record Fields(String text, String category, Integer budgetCents, String currency,
                Instant neededBy, Integer maxDistanceM, Location location, String timeZone) {}
        @Override public Create deserialize(com.fasterxml.jackson.core.JsonParser parser,
                com.fasterxml.jackson.databind.DeserializationContext context) throws java.io.IOException {
            com.fasterxml.jackson.databind.JsonNode tree = parser.getCodec().readTree(parser);
            if (!tree.isObject()) throw com.fasterxml.jackson.databind.JsonMappingException.from(parser, "Expected an object");
            for (String field : List.of("category", "budget_cents", "currency", "needed_by", "max_distance_m", "time_zone")) {
                if (tree.has(field) && tree.get(field).isNull()) {
                    throw com.fasterxml.jackson.databind.JsonMappingException.from(parser, "Explicit null is not permitted");
                }
            }
            if (tree.has("needed_by") && !tree.get("needed_by").isTextual()) {
                throw com.fasterxml.jackson.databind.JsonMappingException.from(parser, "Timestamp must be an ISO-8601 string");
            }
            Fields fields = parser.getCodec().treeToValue(tree, Fields.class);
            return new Create(fields.text(), fields.category(), fields.budgetCents(), fields.currency(),
                    fields.neededBy(), fields.maxDistanceM(), fields.location(), fields.timeZone());
        }
    }
    public record Location(@NotNull @DecimalMin("-90") @DecimalMax("90") Double latitude,
            @NotNull @DecimalMin("-180") @DecimalMax("180") Double longitude,
            @NotNull @Pattern(regexp = "coarse|fine") String precision) {
        @Override public String toString() { return "Location[redacted]"; }
        public Location rounded() {
            double scale = "fine".equals(precision) ? 10000 : 1000;
            return new Location(Math.round(latitude * scale) / scale, Math.round(longitude * scale) / scale, precision);
        }
    }
    @JsonInclude(JsonInclude.Include.ALWAYS)
    public record Constraints(String category, String serviceName, List<String> skillTags, boolean licenceRequired,
            Integer budgetCents, String currency, Instant neededBy, int maxDistanceM, Location location) {}
    public record Answer(@NotBlank @Size(max = 64) @Pattern(regexp = "cla_[A-Za-z0-9-]+") String clarificationId,
            @NotBlank @Size(max = 64) @Pattern(regexp = "[a-z0-9_]+") String value) {}
    public record Progress(int contacted, int replied, int offersReady) {}
    public record Option(String value, String label) {}
    public record Clarification(String clarificationId, String field, String question, List<Option> options) {}
    public record Resource(String requestId, String status, String nextAction, String text, Constraints constraints,
            Progress progress, Clarification clarification, String noResultReason, Reservation reservation,
            Integer pollAfterSeconds, Instant createdAt, Instant updatedAt, Instant expiresAt) {
        @Override public String toString() { return "Resource[redacted]"; }
    }
    /// Contract 0.7.0 Reservation; null confirmed_at and ended_at are omitted.
    public record Reservation(String reservationId, String offerId, String status, String bookingRef,
            Instant confirmBy, Instant confirmedAt, Instant endedAt, Instant createdAt) {
        @Override public String toString() { return "Reservation[redacted]"; }
    }
    public record Selection(String offerId) {}
    /// Contract 0.7.1 InboxItem: budget_cents and needed_by are always present, null when unset. not_verified is true or absent.
    @JsonInclude(JsonInclude.Include.ALWAYS)
    public record InboxItem(String matchId, String requestId, String status, String serviceName, List<String> skillTags,
            Integer budgetCents, String currency, Instant neededBy, int distanceM, Instant respondBy, Instant notifiedAt,
            @JsonInclude(JsonInclude.Include.NON_NULL) Offer offer,
            @JsonInclude(JsonInclude.Include.NON_NULL) Reservation reservation,
            @JsonInclude(JsonInclude.Include.NON_NULL) Boolean notVerified) {
        @Override public String toString() { return "InboxItem[redacted]"; }
    }
    public record ProviderInbox(List<InboxItem> items, int notificationsPerHour) {
        @Override public String toString() { return "ProviderInbox[redacted]"; }
    }
    public record Place(String placeId, String name, String address, int distanceM) {}
    /** Manual v4 §12C: fewer than three completed jobs is "new", never a zero. */
    @JsonInclude(JsonInclude.Include.NON_NULL)
    public record ProviderScore(String state, Integer value, int completedJobs) {
        public static ProviderScore of(int completedJobs, Integer trustScore) {
            return completedJobs < 3 || trustScore == null ? new ProviderScore("new", null, completedJobs)
                    : new ProviderScore("scored", trustScore, completedJobs);
        }
    }
    /// Contract 0.7.0: distance on the offer itself, because an in-app (portal) provider's offer has
    /// no public place; it equals place.distance_m when there is one. note is portal only.
    public record Offer(String offerId, Place place, int distanceM, String note, String serviceName, int priceCents,
            String currency, Instant availableAt, Instant expiresAt, Instant observedAt, String truthLabel, String source,
            ProviderScore providerScore, ProviderPayloads.BusinessProfile business, Integer estimatedDurationM) {
        @Override public String toString() { return "Offer[redacted]"; }
    }
    /// Contract 0.7.1 ProviderOfferCreate, after the controller validated its shape.
    public record OfferCreate(int priceCents, String currency, Instant availableAt, String note, Integer estimatedDurationM) {
        public OfferCreate(int priceCents, String currency, Instant availableAt, String note) {
            this(priceCents, currency, availableAt, note, null);
        }
        @Override public String toString() { return "OfferCreate[redacted]"; }
    }
    public record Booking(Resource request, Offer offer) {}
    public record BookingList(List<Booking> items, @JsonInclude(JsonInclude.Include.NON_NULL) String nextCursor) {}
    public record Offers(String requestId, List<Offer> offers) {}

    // Manual v4 §12A: the single ask entry point.
    public record AskBody(@NotBlank String text, @NotNull @Valid Location location,
            @Size(min = 1, max = 64) @Pattern(regexp = "[A-Za-z0-9_+/-]+") String timeZone) implements RequestText {
        @Override public String toString() { return "AskBody[redacted]"; }
    }
    @JsonInclude(JsonInclude.Include.ALWAYS)
    public record PlaceProgress(int notified, int opened, int answered) {}
    @JsonInclude(JsonInclude.Include.ALWAYS)
    public record PlaceQuestion(String questionId, String text, String placeName, String status, PlaceProgress progress,
            LiveCheckPolicy.Answer answer, PlaceWebFeed.WebAnswer webAnswer, Instant createdAt, Instant expiresAt,
            @JsonInclude(JsonInclude.Include.NON_NULL) LivePlaceReader.Context liveContext) {
        @Override public String toString() { return "PlaceQuestion[redacted]"; }
    }
    @JsonInclude(JsonInclude.Include.NON_NULL)
    public record AskResult(String askId, @JsonInclude(JsonInclude.Include.ALWAYS) String askType, Resource request,
            PlaceQuestion placeQuestion, Clarification clarification, Instant createdAt) {
        @Override public String toString() { return "AskResult[redacted]"; }
    }
    /// Contract 0.16.0 AskSummary: enough to show a row and reopen it through GET /v1/asks/{id}.
    public record AskSummary(String askId, @JsonInclude(JsonInclude.Include.ALWAYS) String askType, String text,
            String state, Instant createdAt) {
        @Override public String toString() { return "AskSummary[redacted]"; }
    }
    public record AskList(List<AskSummary> items, @JsonInclude(JsonInclude.Include.NON_NULL) String nextCursor) {}
}
