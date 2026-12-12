package app.plug.request;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.io.InputStream;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.time.temporal.ChronoUnit;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/// Deterministic inbound SMS parser for all 8 steps of contracts/messages/grammar.md (P3.S5).
/// Reads its keyword sets, price bounds, pause hours and late-reply memory from grammar.v1.json
/// shipped inside the application. Never calls a language model.
final class SmsReplyParser {
    enum ContextKind { NONE, OUTREACH, RESERVATION }

    record Context(ContextKind kind, String ref, Integer budgetCents, Instant neededBy, String timeZone, Instant receivedAt,
            Integer closedWithinHours) {
        static Context none(Instant receivedAt, Integer closedWithinHours) {
            return new Context(ContextKind.NONE, null, null, null, "UTC", receivedAt, closedWithinHours);
        }
        static Context outreach(Integer budgetCents, Instant neededBy, String timeZone, Instant receivedAt) {
            return new Context(ContextKind.OUTREACH, null, budgetCents, neededBy, timeZone, receivedAt, null);
        }
        static Context reservation(String ref, Instant receivedAt) {
            return new Context(ContextKind.RESERVATION, ref, null, null, "UTC", receivedAt, null);
        }
    }

    record ParsedReply(String result, String replyBy, Integer priceCents, Instant availableAt, boolean lateReply) {
        static ParsedReply of(String result) { return new ParsedReply(result, null, null, null, false); }
        static ParsedReply keyword(String result, String replyBy) { return new ParsedReply(result, replyBy, null, null, false); }
        static ParsedReply offer(int priceCents, Instant availableAt) {
            return new ParsedReply("offer", null, priceCents, availableAt, false);
        }
        static ParsedReply noOpenContext(boolean lateReply) { return new ParsedReply("no_open_context", null, null, null, lateReply); }
    }

    private static final Pattern PRICE = Pattern.compile("\\$?([0-9]{1,4})(?:\\.([0-9]{2}))?");
    private static final Pattern TIME_COLON = Pattern.compile("([0-9]{1,2})[:.]([0-9]{2})(AM|PM)?");
    private static final Pattern TIME_HOUR_MERIDIEM = Pattern.compile("([0-9]{1,2})(AM|PM)");

    private final SmsKeywords keywords;
    private final Set<String> offerFirst;
    private final Set<String> declineFirst;
    private final Set<String> confirmFirst;
    private final Set<String> releaseFirst;
    private final Set<String> nowWords;
    private final int minDollars;
    private final int maxDollars;
    final int outreachReplyMinutes;
    final int hintRepliesPerContext;
    final int lateReplyMemoryHours;

    static SmsReplyParser load() {
        try (InputStream in = SmsReplyParser.class.getResourceAsStream("/contracts/messages/grammar.v1.json")) {
            if (in == null) throw new IllegalStateException("contracts/messages/grammar.v1.json is missing from the application");
            return new SmsReplyParser(new ObjectMapper().readTree(in));
        } catch (IOException failure) {
            throw new IllegalStateException("contracts/messages/grammar.v1.json could not be read", failure);
        }
    }

    SmsReplyParser(JsonNode grammar) {
        this.keywords = new SmsKeywords(grammar);
        JsonNode kw = grammar.path("keywords");
        this.offerFirst = words(kw, "offer_first");
        this.declineFirst = words(kw, "decline_first");
        this.confirmFirst = words(kw, "confirm_first");
        this.releaseFirst = words(kw, "release_first");
        this.nowWords = words(kw, "now");
        JsonNode offer = grammar.path("offer");
        this.minDollars = offer.path("price_dollars").path("min").asInt(0);
        this.maxDollars = offer.path("price_dollars").path("max").asInt(0);
        if (minDollars < 1 || maxDollars < minDollars) throw new IllegalStateException("grammar.v1.json price_dollars is invalid");
        this.outreachReplyMinutes = grammar.path("outreach_reply_minutes").asInt(5);
        this.hintRepliesPerContext = grammar.path("hint_replies_per_context").asInt(1);
        this.lateReplyMemoryHours = grammar.path("late_reply_memory_hours").asInt(24);
    }

    SmsKeywords keywords() { return keywords; }

    private static Set<String> words(JsonNode keywords, String name) {
        Set<String> set = new HashSet<>();
        for (JsonNode word : keywords.path(name)) set.add(word.asText());
        if (set.isEmpty()) throw new IllegalStateException("grammar.v1.json keywords." + name + " is missing");
        return set;
    }

    ParsedReply parse(String body, Context context) {
        var step1to5 = keywords.classify(body);
        if (step1to5 != null) {
            String replyBy = switch (step1to5.result()) {
                case "stop", "start", "help" -> step1to5.plugReplies() ? "plug" : "twilio";
                default -> null;
            };
            return ParsedReply.keyword(step1to5.result(), replyBy);
        }
        if (context == null || context.kind() == ContextKind.NONE) {
            boolean late = context != null && context.closedWithinHours() != null
                    && context.closedWithinHours() <= lateReplyMemoryHours;
            return ParsedReply.noOpenContext(late);
        }
        String text = SmsKeywords.normalise(body);
        String[] raw = text.split(" ");
        String first = SmsKeywords.trimWord(raw[0]);
        return switch (context.kind()) {
            case RESERVATION -> parseReservation(raw, first, context.ref());
            case OUTREACH -> parseOutreach(raw, first, context);
            case NONE -> ParsedReply.noOpenContext(false);
        };
    }

    private ParsedReply parseReservation(String[] raw, String first, String ref) {
        if (confirmFirst.contains(first)) return ParsedReply.of(matchesOptionalRef(raw, ref) ? "confirm" : "unparseable");
        if (releaseFirst.contains(first)) return ParsedReply.of(matchesOptionalRef(raw, ref) ? "release" : "unparseable");
        return ParsedReply.of("unparseable");
    }

    private static boolean matchesOptionalRef(String[] raw, String ref) {
        if (raw.length == 1) return true;
        if (raw.length != 2 || ref == null) return false;
        return SmsKeywords.trimWord(raw[1]).equals(ref.toUpperCase(Locale.ROOT));
    }

    private ParsedReply parseOutreach(String[] raw, String first, Context context) {
        if (declineFirst.contains(first)) return ParsedReply.of("decline");
        if (!offerFirst.contains(first)) return ParsedReply.of("unparseable");
        if (raw.length == 1) return ParsedReply.of("incomplete");
        if (raw.length == 2) {
            if (parsePriceCents(raw[1]) != null || parseTime(raw[1], null, context) != null) {
                return ParsedReply.of("incomplete");
            }
            return ParsedReply.of("unparseable");
        }
        if (raw.length == 3) {
            Integer price = parsePriceCents(raw[1]);
            Instant time = parseTime(raw[2], null, context);
            if (price != null && time != null) return validateOffer(price, time, context);
            // "YES 3 PM" has a two-token time and no price.
            if (parseTime(raw[1], raw[2], context) != null) return ParsedReply.of("incomplete");
            return ParsedReply.of("unparseable");
        }
        if (raw.length == 4) {
            Integer price = parsePriceCents(raw[1]);
            Instant time = parseTime(raw[2], raw[3], context);
            if (price != null && time != null) return validateOffer(price, time, context);
            return ParsedReply.of("unparseable");
        }
        return ParsedReply.of("unparseable");
    }

    private ParsedReply validateOffer(int priceCents, Instant availableAt, Context context) {
        if (context.budgetCents() != null && priceCents > context.budgetCents()) return ParsedReply.of("over_budget");
        if (context.neededBy() != null && availableAt.isAfter(context.neededBy())) return ParsedReply.of("outside_window");
        return ParsedReply.offer(priceCents, availableAt);
    }

    private Integer parsePriceCents(String token) {
        Matcher m = PRICE.matcher(token);
        if (!m.matches()) return null;
        int dollars = Integer.parseInt(m.group(1));
        int cents = m.group(2) == null ? 0 : Integer.parseInt(m.group(2));
        int total = dollars * 100 + cents;
        if (total < minDollars * 100 || total > maxDollars * 100) return null;
        return total;
    }

    private Instant parseTime(String first, String second, Context context) {
        Instant received = context.receivedAt();
        if (second == null) {
            if (nowWords.contains(first)) {
                Instant floor = received.truncatedTo(ChronoUnit.MINUTES);
                return floor.isBefore(received) ? floor.plus(1, ChronoUnit.MINUTES) : floor;
            }
            return parseClock(first, context);
        }
        if (!second.equals("AM") && !second.equals("PM")) return null;
        // Two-token time may not already carry a meridiem on the first token.
        if (first.endsWith("AM") || first.endsWith("PM")) return null;
        return parseClock(first + second, context);
    }

    private Instant parseClock(String token, Context context) {
        List<LocalTime> candidates;
        Matcher colon = TIME_COLON.matcher(token);
        if (colon.matches()) {
            int hour = Integer.parseInt(colon.group(1));
            int minute = Integer.parseInt(colon.group(2));
            String meridiem = colon.group(3);
            if (minute > 59) return null;
            if (meridiem != null) {
                if (hour < 1 || hour > 12) return null;
                candidates = List.of(LocalTime.of(to24Hour(hour, meridiem), minute));
            } else if (hour == 0 || (hour >= 13 && hour <= 23)) {
                candidates = List.of(LocalTime.of(hour, minute));
            } else if (hour >= 1 && hour <= 12) {
                candidates = List.of(LocalTime.of(hour % 12, minute), LocalTime.of((hour % 12) + 12, minute));
            } else {
                return null;
            }
        } else {
            Matcher bare = TIME_HOUR_MERIDIEM.matcher(token);
            if (!bare.matches()) return null;
            int hour = Integer.parseInt(bare.group(1));
            if (hour < 1 || hour > 12) return null;
            candidates = List.of(LocalTime.of(to24Hour(hour, bare.group(2)), 0));
        }
        ZoneId zone;
        try { zone = ZoneId.of(context.timeZone() == null ? "UTC" : context.timeZone()); }
        catch (RuntimeException invalid) { zone = ZoneId.of("UTC"); }
        Instant replyMinute = context.receivedAt().truncatedTo(ChronoUnit.MINUTES);
        LocalDate baseDate = context.receivedAt().atZone(zone).toLocalDate();
        Instant best = null;
        for (LocalDate day : List.of(baseDate, baseDate.plusDays(1))) {
            for (LocalTime time : candidates) {
                Instant instant = ZonedDateTime.of(day, time, zone).toInstant();
                if (!instant.isBefore(replyMinute) && (best == null || instant.isBefore(best))) best = instant;
            }
        }
        return best;
    }

    private static int to24Hour(int hour12, String meridiem) {
        int h = hour12 % 12;
        return meridiem.equals("PM") ? h + 12 : h;
    }
}
