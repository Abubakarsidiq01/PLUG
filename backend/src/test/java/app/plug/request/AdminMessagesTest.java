package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// P3.S9 GET /v1/admin/messages (contract listMessages, AdminMessage, AdminMessagePage). Staff with a second
/// factor read sent and received messages newest first: masked numbers, the template id or parse result, never a
/// body; every read is audited as admin.read; per-staff limit of 30 reads; filters supplier_id, request_id, direction.
/// Assumed: sms_outbox occurred_at = coalesce(updated_at, created_at); sms_inbound_log gains request_id and offer_id
/// (V17, no foreign keys); sms_outbox.request_id has no foreign key; template_id is "<template>.v1".
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real", "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006", "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example",
        "plug.supplier-messaging.sender-delay-ms=3600000"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
class AdminMessagesTest extends TwilioWebhookBase {
    static final String PATH = "/v1/admin/messages";
    private final List<String> staff = new ArrayList<>();
    private final List<String> inboundIds = new ArrayList<>();

    @AfterEach void removeStaffAndInbound() {
        for (String id : inboundIds) jdbc.update("DELETE FROM sms_inbound_log WHERE id=?", id);
        for (String id : staff) jdbc.update("DELETE FROM users WHERE id=?", id);
    }

    PlugPrincipal staffMember(boolean secondFactor) {
        String id = "usr_staff-" + UUID.randomUUID();
        jdbc.update("INSERT INTO users(id,account_type) VALUES(?,'staff')", id);
        jdbc.update("INSERT INTO staff_accounts(user_id,email,password_hash,role) VALUES(?,?,'not-a-real-hash','staff')", id,
                id.substring(4, 24).toLowerCase() + "@example.com");
        staff.add(id);
        return new PlugPrincipal(id, "ses_staff", Set.of(PlugPrincipal.SCOPE_ADMIN), secondFactor);
    }
    ResultActions get(PlugPrincipal who, String query) throws Exception {
        var request = MockMvcRequestBuilders.get(PATH + query).with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; });
        if (who != null) request.with(authentication(new UsernamePasswordAuthenticationToken(who, null, List.of())));
        return mvc.perform(request);
    }
    JsonNode page(ResultActions result) throws Exception {
        JsonNode body = mapper.readTree(result.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate(body.has("error") ? "Error" : "AdminMessagePage", body);
        return body;
    }
    Sup supplier() throws Exception { return seed("granted"); }
    String outbound(Sup s, String template, String status, String errorCode, String requestId, int minutesAgo) {
        String id = "msg_" + UUID.randomUUID();
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,error_code,request_id,params,created_at,updated_at) VALUES(?,?,?,?,?,?,"
                + "'{\"service\":\"Zephyrwick cut\"}'::jsonb,now() - make_interval(mins => ?),now() - make_interval(mins => ?))",
                id, s.id(), template, status, errorCode, requestId, minutesAgo, minutesAgo);
        return id;
    }
    String inbound(Sup s, String parseResult, String requestId, String offerId, int minutesAgo) {
        String id = "msg_" + UUID.randomUUID();
        jdbc.update("INSERT INTO sms_inbound_log(id,supplier_id,parse_result,created_at,request_id,offer_id) VALUES(?,?,?,now() - make_interval(mins => ?),?,?)",
                id, s.id(), parseResult, minutesAgo, requestId, offerId);
        inboundIds.add(id);
        return id;
    }
    static String mask(String phone) { return "+1 *** *** **" + phone.substring(phone.length() - 2); }
    JsonNode byId(JsonNode page, String id) {
        for (JsonNode item : page.get("items")) if (item.get("message_id").asText().equals(id)) return item;
        return null;
    }
    int readAudits(PlugPrincipal who) {
        return jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='admin.read'", Integer.class, who.userId());
    }

    @Test void noSessionIs401AndASessionWithoutASecondFactorIs403() throws Exception {
        get(null, "").andExpect(status().isUnauthorized());
        var noSecondFactor = staffMember(false);
        get(noSecondFactor, "").andExpect(status().isForbidden());
        assertThat(readAudits(noSecondFactor)).isZero();
    }

    @Test void staffReadsSentAndReceivedMessagesNewestFirstWithMaskedNumbersTemplateIdsAndParseResultsAndNoBody() throws Exception {
        var member = staffMember(true);
        Sup s = supplier();
        String req = "req_" + UUID.randomUUID();
        String out = outbound(s, "outreach", "delivered", null, req, 3);
        String failed = outbound(s, "outreach", "failed", "30006", req, 2);
        String in = inbound(s, "offer", req, "off_" + UUID.randomUUID(), 1);
        JsonNode result = page(get(member, "?supplier_id=" + s.id()).andExpect(status().isOk()).andExpect(header().string("Cache-Control", "no-store")));

        assertThat(result.get("items")).hasSize(3);
        assertThat(result.get("items").get(0).get("message_id").asText()).isEqualTo(in);
        assertThat(result.get("items").get(1).get("message_id").asText()).isEqualTo(failed);
        assertThat(result.get("items").get(2).get("message_id").asText()).isEqualTo(out);
        JsonNode sent = byId(result, out), bad = byId(result, failed), received = byId(result, in);
        assertThat(sent.get("direction").asText()).isEqualTo("outbound");
        assertThat(sent.get("template_id").asText()).isEqualTo("outreach.v1");
        assertThat(sent.get("delivery_status").asText()).isEqualTo("delivered");
        assertThat(sent.get("phone_masked").asText()).isEqualTo(mask(s.phone()));
        assertThat(sent.get("supplier_id").asText()).isEqualTo(s.id());
        assertThat(sent.get("request_id").asText()).isEqualTo(req);
        assertThat(bad.get("delivery_status").asText()).isEqualTo("failed");
        assertThat(bad.get("error_code").asText()).isEqualTo("30006");
        assertThat(received.get("direction").asText()).isEqualTo("inbound");
        assertThat(received.get("parse_result").asText()).isEqualTo("offer");
        assertThat(received.get("offer_id").asText()).startsWith("off_");
        assertThat(received.get("phone_masked").asText()).isEqualTo(mask(s.phone()));
        assertThat(received.has("template_id")).isFalse();
        assertThat(received.has("delivery_status")).isFalse();
        String raw = result.toString();
        assertThat(raw).doesNotContain("\"body\"").doesNotContain("params").doesNotContain("Zephyrwick")
                .doesNotContain(s.phone()).doesNotContain(s.phone().substring(1)).doesNotContain(s.phone().substring(2));
        for (JsonNode item : result.get("items")) assertThat(item.has("body")).isFalse();
    }

    @Test void filtersNarrowBySupplierRequestAndDirection() throws Exception {
        var member = staffMember(true);
        Sup a = supplier(), b = supplier();
        String reqA = "req_" + UUID.randomUUID(), reqB = "req_" + UUID.randomUUID();
        String aOut = outbound(a, "outreach", "sent", null, reqA, 3);
        String aIn = inbound(a, "decline", reqA, null, 2);
        String bOut = outbound(b, "outreach", "queued", null, reqB, 1);

        JsonNode bySupplier = page(get(member, "?supplier_id=" + a.id()).andExpect(status().isOk()));
        assertThat(bySupplier.get("items")).hasSize(2);
        assertThat(byId(bySupplier, bOut)).isNull();

        JsonNode byRequest = page(get(member, "?request_id=" + reqB).andExpect(status().isOk()));
        assertThat(byRequest.get("items")).hasSize(1);
        assertThat(byRequest.get("items").get(0).get("message_id").asText()).isEqualTo(bOut);

        JsonNode inboundOnly = page(get(member, "?supplier_id=" + a.id() + "&direction=inbound").andExpect(status().isOk()));
        assertThat(inboundOnly.get("items")).hasSize(1);
        assertThat(inboundOnly.get("items").get(0).get("message_id").asText()).isEqualTo(aIn);
        JsonNode outboundOnly = page(get(member, "?supplier_id=" + a.id() + "&direction=outbound").andExpect(status().isOk()));
        assertThat(outboundOnly.get("items")).hasSize(1);
        assertThat(outboundOnly.get("items").get(0).get("message_id").asText()).isEqualTo(aOut);
    }

    @Test void cursorPagingWalksEveryMessageOnceAndEndsWithANullCursor() throws Exception {
        var member = staffMember(true);
        Sup s = supplier();
        List<String> expected = List.of(inbound(s, "unparseable", null, null, 1), outbound(s, "optin_confirm", "sent", null, null, 2),
                outbound(s, "stop_confirm", "suppressed", null, null, 3), inbound(s, "stop", null, null, 4));
        List<String> seen = new ArrayList<>();
        String cursor = null;
        int pages = 0;
        do {
            JsonNode result = page(get(member, "?limit=1&supplier_id=" + s.id() + (cursor == null ? "" : "&cursor=" + cursor)).andExpect(status().isOk()));
            assertThat(result.get("items").size()).isLessThanOrEqualTo(1);
            for (JsonNode item : result.get("items")) seen.add(item.get("message_id").asText());
            cursor = result.get("next_cursor").isNull() ? null : result.get("next_cursor").asText();
        } while (cursor != null && ++pages < 10);
        assertThat(seen).containsExactlyElementsOf(expected);
    }

    @Test void aMalformedFilterOrCursorIs400ValidationFailed() throws Exception {
        var member = staffMember(true);
        for (String bad : List.of("?supplier_id=not-a-supplier", "?request_id=nope", "?direction=sideways", "?cursor=not-a-cursor", "?limit=0")) {
            get(member, bad).andExpect(status().isBadRequest());
        }
    }

    @Test void everyReadWritesOneAdminReadAuditRow() throws Exception {
        var member = staffMember(true);
        assertThat(readAudits(member)).isZero();
        get(member, "?limit=1").andExpect(status().isOk());
        assertThat(readAudits(member)).isEqualTo(1);
        get(member, "?limit=1&direction=inbound").andExpect(status().isOk());
        assertThat(readAudits(member)).isEqualTo(2);
    }

    @Test void theThirtyFirstReadFromOneStaffMemberIs429WithRetryAfterAndAnotherMemberIsNotHeldBack() throws Exception {
        var member = staffMember(true);
        for (int n = 0; n < 30; n++) get(member, "?limit=1").andExpect(status().isOk());
        var limited = get(member, "?limit=1").andExpect(status().isTooManyRequests()).andExpect(header().exists("Retry-After"));
        JsonNode error = mapper.readTree(limited.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("Error", error);
        assertThat(error.at("/error/code").asText()).isEqualTo("rate_limited");
        get(staffMember(true), "?limit=1").andExpect(status().isOk());
    }
}
