package app.plug.supply.sms;

import app.plug.supply.sms.SmsTemplates;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Iterator;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/// P3.S9 template renderer. Every text in contracts/messages/templates.v1.json renders from its placeholders
/// to GSM-7 basic characters only and at most 306 characters; a bad template id, a missing placeholder or a
/// character outside GSM-7 is refused. terms_url and support come from configuration, never from the caller.
/// Assumed API: new SmsTemplates(String termsUrl, String support) and String render(String templateId, Map params).
/// Throws IllegalArgumentException. business is a caller-supplied param (the worker passes the supplier's name).
class SmsTemplatesTest {
    static final String GSM7_BASIC = "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ ÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡"
            + "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà";
    static final String TERMS = "plug.test/sms", SUPPORT = "help@plug.test";
    static final Pattern PLACEHOLDER = Pattern.compile("\\{([a-z_]+)}");
    final ObjectMapper mapper = new ObjectMapper();
    final SmsTemplates templates = new SmsTemplates(TERMS, SUPPORT);

    JsonNode contract() throws Exception { return mapper.readTree(Path.of("../contracts/messages/templates.v1.json").toFile()); }

    Map<String, String> longest(JsonNode contract, String body) {
        Map<String, String> params = new HashMap<>();
        Matcher m = PLACEHOLDER.matcher(body);
        while (m.find()) {
            String name = m.group(1);
            if (name.equals("terms_url") || name.equals("support")) continue;
            params.put(name, "W".repeat(contract.at("/placeholders/" + name + "/max").asInt()));
        }
        return params;
    }

    @Test void everyTemplateRendersWithItsLongestPlaceholdersToGsm7AtMost306Characters() throws Exception {
        JsonNode contract = contract();
        int rendered = 0;
        for (Iterator<Map.Entry<String, JsonNode>> it = contract.get("sms").fields(); it.hasNext();) {
            var template = it.next();
            String body = template.getValue().get("body").asText();
            String text = templates.render(template.getKey(), longest(contract, body));
            assertThat(text).as(template.getKey()).hasSizeLessThanOrEqualTo(306).doesNotContain("{").doesNotContain("}");
            for (char c : text.toCharArray()) assertThat(GSM7_BASIC.indexOf(c)).as(template.getKey() + " char " + c).isNotNegative();
            rendered++;
        }
        assertThat(rendered).isEqualTo(17);
    }

    @Test void aTemplateWithNoPlaceholdersRendersExactlyTheContractWording() throws Exception {
        JsonNode contract = contract();
        assertThat(templates.render("stop_confirm", Map.of())).isEqualTo(contract.at("/sms/stop_confirm/body").asText());
        assertThat(templates.render("offer_incomplete", Map.of())).isEqualTo(contract.at("/sms/offer_incomplete/body").asText());
    }

    @Test void termsUrlAndSupportComeFromConfigurationAndACallerValueForThemIsIgnored() {
        String confirm = templates.render("optin_confirm", Map.of("business", "Fade Factory Barbers", "terms_url", "evil.example"));
        assertThat(confirm).contains("Terms: " + TERMS).doesNotContain("evil.example");
        String help = templates.render("help", Map.of("pause", "24h", "support", "evil@evil.example"));
        assertThat(help).endsWith("Help: " + SUPPORT).doesNotContain("evil");
    }

    @Test void anUnknownTemplateIdThrows() {
        assertThatThrownBy(() -> templates.render("not_a_template", Map.of())).isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> templates.render("outreach.v1", Map.of())).isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> templates.render("provider_match", Map.of())).as("push templates are not SMS").isInstanceOf(IllegalArgumentException.class);
    }

    @Test void aMissingPlaceholderThrowsInsteadOfSendingABrokenText() {
        assertThatThrownBy(() -> templates.render("offer_received", Map.of("price", "$30"))).isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> templates.render("booked", Map.of())).isInstanceOf(IllegalArgumentException.class);
    }

    @Test void aValueOutsideGsm7IsRefusedAndNoPlaceholderIsLeftInTheText() {
        for (String bad : new String[] {"Café 😀", "It’s", "Fade – Barbers", "Hi [x]", "a€"}) {
            assertThatThrownBy(() -> templates.render("optin_confirm", Map.of("business", bad))).as(bad).isInstanceOf(IllegalArgumentException.class);
        }
    }

    @Test void aValueOnePastItsPlaceholderMaximumIsRefusedEvenWhenTheTextWouldFit() throws Exception {
        int max = contract().at("/placeholders/price/max").asInt();
        assertThatThrownBy(() -> templates.render("offer_received", Map.of("price", "9".repeat(max + 1), "time", "2:15pm")))
                .isInstanceOf(IllegalArgumentException.class);
        assertThat(templates.render("offer_received", Map.of("price", "9".repeat(max), "time", "2:15pm"))).contains("9".repeat(max));
    }

    @Test void aRenderedTextOverTheLimitIsRefused() {
        // A value past the contract maximum for its placeholder can push a text over 306 characters.
        assertThatThrownBy(() -> templates.render("optin_confirm", Map.of("business", "W".repeat(400)))).isInstanceOf(IllegalArgumentException.class);
    }
}
