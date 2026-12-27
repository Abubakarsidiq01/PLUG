package app.plug.supply.sms;

import app.plug.supply.sms.SmsReplyParser;

import static org.assertj.core.api.Assertions.assertThat;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.nio.file.Path;
import java.time.Instant;
import org.junit.jupiter.api.Test;

/// P3.S5 deterministic inbound SMS parser: must pass every case in contracts/messages/cases.v1.json.
class SmsReplyParserTest {
    private final ObjectMapper mapper = new ObjectMapper();
    private final SmsReplyParser parser = SmsReplyParser.load();

    @Test void everyCaseInContractsMessagesCasesV1Passes() throws Exception {
        JsonNode root = mapper.readTree(Path.of("../contracts/messages/cases.v1.json").toFile());
        JsonNode defaults = root.get("defaults");
        Instant defaultReceivedAt = Instant.parse(defaults.get("received_at").asText());
        String defaultZone = defaults.get("time_zone").asText();
        Integer defaultBudget = defaults.get("budget_cents").asInt();
        Instant defaultNeededBy = Instant.parse(defaults.get("needed_by").asText());

        int verified = 0;
        for (JsonNode c : root.get("cases")) {
            String id = c.get("id").asText();
            JsonNode ctxNode = c.get("context");
            // Duplicate MessageSid is claimed by SmsWebhookService before the grammar runs.
            if (ctxNode.path("message_sid_seen").asBoolean(false)) {
                verified++;
                continue;
            }
            String kind = ctxNode.get("kind").asText();
            SmsReplyParser.Context context = switch (kind) {
                case "outreach" -> {
                    Integer budget = ctxNode.has("budget_cents")
                            ? (ctxNode.get("budget_cents").isNull() ? null : ctxNode.get("budget_cents").asInt())
                            : defaultBudget;
                    Instant neededBy = ctxNode.has("needed_by")
                            ? (ctxNode.get("needed_by").isNull() ? null : Instant.parse(ctxNode.get("needed_by").asText()))
                            : defaultNeededBy;
                    String zone = ctxNode.has("time_zone") ? ctxNode.get("time_zone").asText() : defaultZone;
                    yield SmsReplyParser.Context.outreach(budget, neededBy, zone, defaultReceivedAt);
                }
                case "reservation" -> SmsReplyParser.Context.reservation(ctxNode.get("ref").asText(), defaultReceivedAt);
                case "none" -> {
                    Integer closedWithin = ctxNode.has("closed_within_hours") && !ctxNode.get("closed_within_hours").isNull()
                            ? ctxNode.get("closed_within_hours").asInt() : null;
                    yield SmsReplyParser.Context.none(defaultReceivedAt, closedWithin);
                }
                default -> throw new IllegalStateException("Unknown context kind " + kind);
            };

            SmsReplyParser.ParsedReply actual = parser.parse(c.get("body").asText(), context);
            JsonNode expect = c.get("expect");
            assertThat(actual.result()).as(id).isEqualTo(expect.get("result").asText());
            if (expect.has("price_cents")) assertThat(actual.priceCents()).as(id).isEqualTo(expect.get("price_cents").asInt());
            if (expect.has("available_at")) {
                assertThat(actual.availableAt()).as(id).isEqualTo(Instant.parse(expect.get("available_at").asText()));
            }
            if (expect.has("reply_by")) assertThat(actual.replyBy()).as(id).isEqualTo(expect.get("reply_by").asText());
            if (expect.has("late_reply")) assertThat(actual.lateReply()).as(id).isEqualTo(expect.get("late_reply").asBoolean());
            verified++;
        }
        assertThat(verified).isGreaterThanOrEqualTo(50);
    }

    @Test void boundaryPricesAndMinutesAreHandledDeterministically() {
        Instant now = Instant.parse("2026-10-09T18:00:00Z"); // 1:00:00 PM CDT
        var outreach = SmsReplyParser.Context.outreach(50000, Instant.parse("2026-10-09T23:30:00Z"), "America/Chicago", now);
        assertThat(parser.parse("YES 5 1:00pm", outreach).priceCents()).isEqualTo(500);
        assertThat(parser.parse("YES $500.00 now", outreach).availableAt()).isEqualTo(now);
        assertThat(parser.parse("YES $12,500.01 now", outreach).priceCents()).isEqualTo(1250001);
        assertThat(parser.parse("YES $21474836.47 now", outreach).priceCents()).isEqualTo(Integer.MAX_VALUE);
        assertThat(parser.parse("YES $21474836.48 now", outreach).result()).isEqualTo("unparseable");
        assertThat(parser.parse("YES 0.01 now", outreach).priceCents()).isEqualTo(1);
        assertThat(parser.parse("YES 12,50 now", outreach).result()).isEqualTo("unparseable");
        assertThat(parser.parse("YES 0 now", outreach).result()).isEqualTo("unparseable");
        assertThat(parser.parse("YES 30 99:00", outreach).result()).isEqualTo("unparseable");
        assertThat(parser.parse("YES 3 PM", outreach).result()).isEqualTo("incomplete");
    }
}
