package app.plug.request;

import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.content;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import java.util.concurrent.ThreadLocalRandom;
import java.util.stream.Collectors;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// Shared setup for the P3.S3 Twilio webhook tests (contract 0.7.7 twilioInbound, twilioStatusCallback).
/// Signs requests with Twilio's own algorithm: HMAC-SHA1 over the full URL plus every form parameter
/// (sorted by name, name then value), base64, keyed with the account auth token.
///
/// Table and column names the tests read that no contract fixes (assumed from the P3.S3 plan, see report):
///   sms_suppressions(phone_hash, supplier_id, state, source, since, paused_until, phone_last2)
///   sms_message_claims(message_sid, claimed_at)
///   sms_inbound_log(parse_result, supplier_id, created_at)
///   sms_outbox gains provider_sid, error_code, updated_at.
abstract class TwilioWebhookBase {
    static final String VERSION = "sms-2026-10-09";
    static final String MARK = "Sup-test ";
    static final String TOKEN = "twilio-test-auth-token-not-real";
    static final String ACCOUNT = "AC" + "1".repeat(32);
    static final String FROM_NUMBER = "+15005550006";
    static final String BASE = "https://hooks.plug-test.example";
    static final String INBOUND = "/v1/webhooks/twilio/inbound";
    static final String STATUS = "/v1/webhooks/twilio/status";
    static final String TWIML = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Response/>";

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    /// Absent with supplier_messaging off; the hash needs only the pepper every P3.S3 test sets.
    @Autowired ObjectProvider<SupplierPhones> phoneBean;
    private final List<String> phoneList = new ArrayList<>();
    private final List<String> sids = new ArrayList<>();
    private Timestamp started;

    record Sup(String id, String phone) {}

    SupplierPhones phones() {
        return phoneBean.getIfAvailable(() -> new SupplierPhones("phase2-testing-pepper-not-used-in-production",
                "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="));
    }

    @BeforeEach void markStart() { started = Timestamp.from(Instant.now().minusSeconds(1)); }

    @AfterEach void removeOnlyThisTestsRecords() {
        for (String phone : phoneList) jdbc.update("DELETE FROM sms_suppressions WHERE phone_hash=?", phones().hash(phone));
        jdbc.update("DELETE FROM sms_outbox WHERE supplier_id IN (SELECT id FROM suppliers WHERE business_name LIKE ?)", MARK + "%");
        jdbc.update("DELETE FROM supplier_consent_events WHERE supplier_id IN (SELECT id FROM suppliers WHERE business_name LIKE ?)", MARK + "%");
        jdbc.update("DELETE FROM suppliers WHERE business_name LIKE ?", MARK + "%");
        for (String sid : sids) jdbc.update("DELETE FROM sms_message_claims WHERE message_sid=?", sid);
        jdbc.update("DELETE FROM sms_inbound_log WHERE created_at >= ?", started);
    }

    // ---- signing and posting -------------------------------------------------------------

    static String sign(String token, String url, Map<String, String> form) {
        var data = new StringBuilder(url);
        new TreeMap<>(form).forEach((name, value) -> data.append(name).append(value));
        try {
            Mac mac = Mac.getInstance("HmacSHA1");
            mac.init(new SecretKeySpec(token.getBytes(StandardCharsets.UTF_8), "HmacSHA1"));
            return Base64.getEncoder().encodeToString(mac.doFinal(data.toString().getBytes(StandardCharsets.UTF_8)));
        } catch (Exception impossible) { throw new IllegalStateException(impossible); }
    }
    static String validSignature(String path, Map<String, String> form) { return sign(TOKEN, BASE + path, form); }

    ResultActions post(String path, Map<String, String> form, String signature, String host) throws Exception {
        String encoded = form.entrySet().stream().map(e -> enc(e.getKey()) + "=" + enc(e.getValue())).collect(Collectors.joining("&"));
        var request = MockMvcRequestBuilders.post(path).contentType(MediaType.APPLICATION_FORM_URLENCODED)
                .content(encoded.getBytes(StandardCharsets.UTF_8));
        form.forEach(request::param);
        if (signature != null) request.header("X-Twilio-Signature", signature);
        if (host != null) request.header("Host", host);
        return mvc.perform(request);
    }
    ResultActions signed(String path, Map<String, String> form) throws Exception { return post(path, form, validSignature(path, form), null); }
    static String enc(String value) { return URLEncoder.encode(value, StandardCharsets.UTF_8); }

    String newSid() {
        String sid = "SM" + UUID.randomUUID().toString().replace("-", "");
        sids.add(sid);
        return sid;
    }
    Map<String, String> inboundForm(String sid, String from, String body) {
        var form = new LinkedHashMap<String, String>();
        form.put("MessageSid", sid);
        form.put("AccountSid", ACCOUNT);
        form.put("From", from);
        form.put("To", FROM_NUMBER);
        form.put("Body", body);
        form.put("NumMedia", "0");
        return form;
    }
    ResultActions inbound(String from, String body) throws Exception { return signed(INBOUND, inboundForm(newSid(), from, body)); }
    Map<String, String> statusForm(String sid, String messageStatus, String errorCode) {
        var form = new LinkedHashMap<String, String>();
        form.put("MessageSid", sid);
        form.put("AccountSid", ACCOUNT);
        form.put("MessageStatus", messageStatus);
        if (errorCode != null) form.put("ErrorCode", errorCode);
        return form;
    }
    ResultActions statusCallback(String sid, String messageStatus, String errorCode) throws Exception {
        return signed(STATUS, statusForm(sid, messageStatus, errorCode));
    }
    void emptyTwiml(ResultActions result) throws Exception {
        result.andExpect(status().isOk()).andExpect(content().contentTypeCompatibleWith(MediaType.TEXT_XML)).andExpect(content().string(TWIML));
    }
    JsonNode forbidden(ResultActions result) throws Exception {
        result.andExpect(status().isForbidden());
        JsonNode body = mapper.readTree(result.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("Error", body);
        assertThat(body.at("/error/code").asText()).isEqualTo("forbidden");
        return body;
    }

    // ---- suppliers and rows --------------------------------------------------------------

    static String newPhone() {
        var r = ThreadLocalRandom.current();
        return "+1" + (2 + r.nextInt(8)) + String.format("%02d", r.nextInt(100)) + (2 + r.nextInt(8)) + String.format("%06d", r.nextInt(1_000_000));
    }
    String track(String phone) { phoneList.add(phone); return phone; }

    /// A supplier created through the public opt-in route, moved to the wanted consent state, with its
    /// outbox emptied so a test sees only what the webhook queues.
    Sup seed(String state) throws Exception {
        // Preserve distinct digits as letters. Collapsing all ten to g produced duplicate supplier names.
        String name = MARK + java.util.regex.Pattern.compile("[0-9]").matcher(UUID.randomUUID().toString().substring(0, 12))
                .replaceAll(match -> Character.toString('g' + match.group().charAt(0) - '0'));
        String phone = track(newPhone());
        mvc.perform(MockMvcRequestBuilders.post("/v1/suppliers/opt-in").with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).header("Idempotency-Key", "k-" + UUID.randomUUID())
                .content("{\"business_name\":\"" + name + "\",\"phone\":\"" + phone + "\",\"consent_version\":\"" + VERSION
                        + "\",\"consent\":true}")).andExpect(status().isAccepted());
        String id = jdbc.queryForObject("SELECT id FROM suppliers WHERE business_name=?", String.class, name);
        if (!state.equals("pending_confirmation")) {
            jdbc.update("UPDATE suppliers SET consent_state=?, consent_changed_at=now(), paused_until=CASE WHEN ?='paused' THEN now()+interval '1 day' END WHERE id=?",
                    state, state, id);
        }
        jdbc.update("DELETE FROM sms_outbox WHERE supplier_id=?", id);
        return new Sup(id, phone);
    }
    String queueRow(Sup supplier, String template, String status, String providerSid) {
        String id = "msg_" + UUID.randomUUID();
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,provider_sid,created_at) VALUES(?,?,?,?,?,now())",
                id, supplier.id(), template, status, providerSid);
        return id;
    }
    String consent(Sup s) { return jdbc.queryForObject("SELECT consent_state FROM suppliers WHERE id=?", String.class, s.id()); }
    Map<String, Object> lastEvent(Sup s) {
        return jdbc.queryForMap("SELECT state, source, version FROM supplier_consent_events WHERE supplier_id=? ORDER BY id DESC LIMIT 1", s.id());
    }
    int events(Sup s) { return jdbc.queryForObject("SELECT count(*) FROM supplier_consent_events WHERE supplier_id=?", Integer.class, s.id()); }
    int outbox(Sup s, String template, String status) {
        return jdbc.queryForObject("SELECT count(*) FROM sms_outbox WHERE supplier_id=? AND template=? AND status=?", Integer.class, s.id(), template, status);
    }
    int outboxAll(Sup s) { return jdbc.queryForObject("SELECT count(*) FROM sms_outbox WHERE supplier_id=?", Integer.class, s.id()); }
    List<Map<String, Object>> suppression(String phone) {
        return jdbc.queryForList("SELECT * FROM sms_suppressions WHERE phone_hash=?", phones().hash(phone));
    }
    int logRows() { return jdbc.queryForObject("SELECT count(*) FROM sms_inbound_log", Integer.class); }
    String lastParse() {
        return jdbc.queryForObject("SELECT parse_result FROM sms_inbound_log ORDER BY created_at DESC LIMIT 1", String.class);
    }
    int claims(String sid) { return jdbc.queryForObject("SELECT count(*) FROM sms_message_claims WHERE message_sid=?", Integer.class, sid); }
}
