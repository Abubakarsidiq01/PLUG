package app.plug.request;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.io.InputStream;
import java.text.Normalizer;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;

/// Steps 1 to 5 of the inbound grammar (contracts/messages/grammar.md): empty, opt out, opt in,
/// help, pause. The word lists come from the grammar.v1.json shipped inside the application.
/// Offer, reservation and context replies (steps 6 to 8) arrive with P3.S5.
final class SmsKeywords {
    /// The result and whether PLUG itself must reply (cases.v1 reply_by plug): Twilio answers only
    /// a message that is exactly the keyword.
    record Verdict(String result, boolean plugReplies) {}

    private final Set<String> optOutExact;
    private final Set<String> optOutAnywhere;
    private final Set<String> optInExact;
    private final Set<String> helpFirst;
    private final Set<String> pauseFirst;
    final int pauseHours;

    static SmsKeywords load() {
        try (InputStream in = SmsKeywords.class.getResourceAsStream("/contracts/messages/grammar.v1.json")) {
            if (in == null) throw new IllegalStateException("contracts/messages/grammar.v1.json is missing from the application");
            return new SmsKeywords(new ObjectMapper().readTree(in));
        } catch (IOException failure) {
            throw new IllegalStateException("contracts/messages/grammar.v1.json could not be read", failure);
        }
    }

    SmsKeywords(JsonNode grammar) {
        JsonNode keywords = grammar.path("keywords");
        optOutExact = words(keywords, "opt_out_exact");
        optOutAnywhere = words(keywords, "opt_out_anywhere");
        optInExact = words(keywords, "opt_in_exact");
        helpFirst = words(keywords, "help_first");
        pauseFirst = words(keywords, "pause_first");
        pauseHours = grammar.path("pause_hours").asInt(0);
        if (pauseHours < 1) throw new IllegalStateException("grammar.v1.json pause_hours is missing");
    }

    private static Set<String> words(JsonNode keywords, String name) {
        Set<String> set = new HashSet<>();
        for (JsonNode word : keywords.path(name)) set.add(word.asText());
        if (set.isEmpty()) throw new IllegalStateException("grammar.v1.json keywords." + name + " is missing");
        return set;
    }

    /// null means none of steps 1 to 5 matched.
    Verdict classify(String body) {
        String text = normalise(body);
        if (text.isEmpty()) return new Verdict("unparseable", false);
        String[] raw = text.split(" ");
        String[] words = new String[raw.length];
        for (int i = 0; i < raw.length; i++) words[i] = trimToLettersAndNumbers(raw[i]);
        if (optOutExact.contains(text)) return new Verdict("stop", false);
        boolean optOut = text.contains("OPT OUT");
        for (String word : words) optOut |= word.matches("\\p{L}+") && optOutAnywhere.contains(word);
        if (optOut) return new Verdict("stop", true);
        if (optInExact.contains(text)) return new Verdict("start", false);
        if (helpFirst.contains(words[0])) return new Verdict("help", !helpFirst.contains(text));
        if (pauseFirst.contains(words[0])) return new Verdict("pause", false);
        return null;
    }

    /// NFKC, upper case (ROOT), one space for each whitespace run, trimmed, trailing . and ! removed.
    static String normalise(String body) {
        String text = Normalizer.normalize(body, Normalizer.Form.NFKC).toUpperCase(Locale.ROOT).replaceAll("\\s+", " ").strip();
        int end = text.length();
        while (end > 0 && (text.charAt(end - 1) == '.' || text.charAt(end - 1) == '!')) end--;
        return text.substring(0, end).strip();
    }

    /// Drops leading and trailing code points outside \p{L} and \p{N}.
    private static String trimToLettersAndNumbers(String word) {
        int start = 0;
        int end = word.length();
        while (start < end && !letterOrNumber(word.codePointAt(start))) start += Character.charCount(word.codePointAt(start));
        while (end > start && !letterOrNumber(word.codePointBefore(end))) end -= Character.charCount(word.codePointBefore(end));
        return word.substring(start, end);
    }

    private static boolean letterOrNumber(int codePoint) {
        int type = Character.getType(codePoint);
        return Character.isLetter(codePoint) || type == Character.DECIMAL_DIGIT_NUMBER || type == Character.LETTER_NUMBER || type == Character.OTHER_NUMBER;
    }
}
