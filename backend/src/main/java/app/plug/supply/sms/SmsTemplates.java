package app.plug.supply.sms;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/// The SMS texts of contracts/messages/templates.v1.json, shipped inside the application (P3.S9).
/// terms_url and support come from configuration only; every other placeholder from the caller. A
/// text is refused (IllegalArgumentException) for an unknown id, a missing placeholder, a value longer
/// than the contract's maximum for its placeholder, a character outside the GSM-7 basic set or more than
/// 306 characters. No message names a value.
public final class SmsTemplates {
    static final int MAX_CHARS = 306;
    private static final String GSM7_BASIC = "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ ÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡"
            + "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà";
    private static final Pattern PLACEHOLDER = Pattern.compile("\\{([a-z_]+)}");
    private final Map<String, String> bodies = new HashMap<>();
    private final Map<String, Integer> maxima = new HashMap<>();
    private final String termsUrl;
    private final String support;

    SmsTemplates(String termsUrl, String support) {
        this.termsUrl = termsUrl;
        this.support = support;
        try (InputStream in = SmsTemplates.class.getResourceAsStream("/contracts/messages/templates.v1.json")) {
            if (in == null) throw new IllegalStateException("contracts/messages/templates.v1.json is missing from the application");
            var contract = new ObjectMapper().readTree(in);
            contract.path("sms").fields().forEachRemaining(t -> bodies.put(t.getKey(), t.getValue().path("body").asText()));
            contract.path("placeholders").fields().forEachRemaining(p -> maxima.put(p.getKey(), p.getValue().path("max").asInt(0)));
        } catch (IOException failure) {
            throw new IllegalStateException("contracts/messages/templates.v1.json could not be read", failure);
        }
        if (bodies.isEmpty()) throw new IllegalStateException("contracts/messages/templates.v1.json has no sms templates");
    }

    String render(String templateId, Map<String, String> params) {
        String body = bodies.get(templateId);
        if (body == null) throw new IllegalArgumentException("Unknown SMS template.");
        Matcher m = PLACEHOLDER.matcher(body);
        var out = new StringBuilder();
        while (m.find()) {
            String name = m.group(1);
            String value = switch (name) {
                case "terms_url" -> termsUrl;
                case "support" -> support;
                default -> params.get(name);
            };
            if (value == null || value.isBlank()) throw new IllegalArgumentException("Missing placeholder " + name + ".");
            // The contract maximum for each placeholder; one with no stated maximum is refused rather than unbounded.
            if (value.length() > maxima.getOrDefault(name, 0)) throw new IllegalArgumentException("Placeholder " + name + " is too long.");
            m.appendReplacement(out, Matcher.quoteReplacement(value));
        }
        m.appendTail(out);
        String text = out.toString();
        for (int i = 0; i < text.length(); i++) {
            if (GSM7_BASIC.indexOf(text.charAt(i)) < 0) throw new IllegalArgumentException("A character is outside GSM-7.");
        }
        if (text.length() > MAX_CHARS) throw new IllegalArgumentException("The text is longer than " + MAX_CHARS + " characters.");
        return text;
    }

    @Override public String toString() { return "SmsTemplates"; }
}
