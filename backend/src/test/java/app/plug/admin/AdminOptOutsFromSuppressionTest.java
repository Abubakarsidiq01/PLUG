package app.plug.admin;

import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ThreadLocalRandom;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// P3.S3 GET /v1/admin/opt-outs now reads the suppression list (contract 0.7.7 listOptOuts, AdminOptOut):
/// supplier_id is optional, so a number that never was a supplier still appears, masked; an elapsed
/// pause drops off the list.
@Tag("database")
@SpringBootTest(properties = {"plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production", "plug.sms.from-number=+15005550006"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
class AdminOptOutsFromSuppressionTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired SupplierPhones phones;
    private final List<String> staff = new ArrayList<>();
    private final List<String> hashes = new ArrayList<>();

    @AfterEach void removeOnlyThisTestsRecords() {
        for (String hash : hashes) jdbc.update("DELETE FROM sms_suppressions WHERE phone_hash=?", hash);
        for (String id : staff) jdbc.update("DELETE FROM users WHERE id=?", id);
    }

    PlugPrincipal owner() {
        String id = "usr_staff-" + UUID.randomUUID();
        jdbc.update("INSERT INTO users(id,account_type) VALUES(?,'staff')", id);
        jdbc.update("INSERT INTO staff_accounts(user_id,email,password_hash,role) VALUES(?,?,'not-a-real-hash','owner')", id,
                id.substring(4, 24).toLowerCase() + "@example.com");
        staff.add(id);
        return new PlugPrincipal(id, "ses_staff", Set.of(PlugPrincipal.SCOPE_ADMIN), true);
    }
    static String phoneEndingIn(String last2) {
        var r = ThreadLocalRandom.current();
        return "+1" + (2 + r.nextInt(8)) + String.format("%02d", r.nextInt(100)) + (2 + r.nextInt(8)) + String.format("%04d", r.nextInt(10_000)) + last2;
    }
    static String mask(String phone) { return "+1 *** *** **" + phone.substring(phone.length() - 2); }
    void suppress(String phone, String state, String source, String pausedUntilSql) {
        String hash = phones.hash(phone);
        hashes.add(hash);
        jdbc.update("INSERT INTO sms_suppressions(phone_hash,supplier_id,state,source,since,paused_until,phone_last2) VALUES(?,NULL,?,?,now(),"
                + pausedUntilSql + ",?)", hash, state, source, phone.substring(phone.length() - 2));
    }
    JsonNode optOuts(PlugPrincipal who) throws Exception {
        var request = MockMvcRequestBuilders.get("/v1/admin/opt-outs?limit=100").with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .with(authentication(new UsernamePasswordAuthenticationToken(who, null, List.of())));
        var result = mvc.perform(request).andExpect(status().isOk());
        JsonNode page = mapper.readTree(result.andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("AdminOptOutPage", page);
        return page;
    }
    JsonNode find(JsonNode page, String masked) {
        for (JsonNode item : page.get("items")) if (item.path("phone_masked").asText().equals(masked)) return item;
        return null;
    }

    @Test void aNumberThatWasNeverASupplierIsListedMaskedWithNoSupplierIdAndAnElapsedPauseIsLeftOut() throws Exception {
        String stranger = phoneEndingIn("37"), paused = phoneEndingIn("58"), elapsed = phoneEndingIn("73");
        suppress(stranger, "revoked", "sms_keyword", "NULL");
        suppress(paused, "paused", "sms_keyword", "now() + interval '1 day'");
        suppress(elapsed, "paused", "sms_keyword", "now() - interval '1 hour'");
        JsonNode page = optOuts(owner());
        JsonNode s = find(page, mask(stranger)), p = find(page, mask(paused));
        assertThat(s).isNotNull();
        assertThat(s.has("supplier_id")).isFalse();
        assertThat(s.get("state").asText()).isEqualTo("revoked");
        assertThat(s.get("source").asText()).isEqualTo("sms_keyword");
        assertThat(s.has("paused_until")).isFalse();
        assertThat(p).isNotNull();
        assertThat(p.get("state").asText()).isEqualTo("paused");
        assertThat(p.get("paused_until").asText()).isNotBlank();
        assertThat(find(page, mask(elapsed))).as("an elapsed pause is not an opt-out").isNull();
        assertThat(page.toString()).doesNotContain(stranger).doesNotContain(stranger.substring(2));
    }

    @Test void aCarrierSuppressionIsListedWithSourceCarrier() throws Exception {
        String phone = phoneEndingIn("19");
        suppress(phone, "revoked", "carrier", "NULL");
        JsonNode item = find(optOuts(owner()), mask(phone));
        assertThat(item).isNotNull();
        assertThat(item.get("source").asText()).isEqualTo("carrier");
    }
}
