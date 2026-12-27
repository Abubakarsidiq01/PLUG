package app.plug.admin;

import app.plug.admin.AdminMatchesService;
import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.logging.LogLevel;
import org.springframework.boot.logging.LoggingSystem;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// P3-admin-matches: GET /v1/admin/requests/{request_id}/matches (contract listRequestMatches).
/// Owner-only, per-staff 429 limit runs before owner check and id lookup, responses hold no PII or
/// coordinates, reads are uncacheable and audited as admin.read.
@Tag("database")
@SpringBootTest(properties = {
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true", "plug.supplier-messaging.enabled=true",
        "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real",
        "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006",
        "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@ExtendWith(OutputCaptureExtension.class)
class AdminMatchesTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired SupplierPhones phones;

    private final List<String> users = new ArrayList<>();
    private final List<String> suppliers = new ArrayList<>();
    private final List<String> places = new ArrayList<>();

    @AfterEach void cleanup() {
        for (String user : users) {
            jdbc.update("DELETE FROM request_reservations WHERE request_id IN (SELECT id FROM requests WHERE user_id=?)", user);
            jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
            jdbc.update("DELETE FROM requests WHERE user_id=?", user);
            jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
            jdbc.update("DELETE FROM audit_events WHERE actor_id=?", user);
            jdbc.update("DELETE FROM users WHERE id=?", user);
        }
        for (String sup : suppliers) {
            jdbc.update("DELETE FROM sms_outbox WHERE supplier_id=?", sup);
            jdbc.update("DELETE FROM suppliers WHERE id=?", sup);
        }
        for (String plc : places) jdbc.update("DELETE FROM places WHERE id=?", plc);
    }

    PlugPrincipal staffPrincipal(String role, boolean secondFactor) {
        String id = "usr_staff-" + UUID.randomUUID();
        jdbc.update("INSERT INTO users(id,account_type) VALUES(?,'staff')", id);
        jdbc.update("INSERT INTO staff_accounts(user_id,email,password_hash,role,status) VALUES(?,?,'not-a-real-hash',?,'active')",
                id, id.substring(4, 24).toLowerCase() + "@example.com", role);
        users.add(id);
        return new PlugPrincipal(id, "ses_" + UUID.randomUUID(), Set.of(PlugPrincipal.SCOPE_ADMIN), secondFactor);
    }

    String createUser(String type) {
        String id = "usr_" + UUID.randomUUID();
        jdbc.update("INSERT INTO users(id,account_type) VALUES(?,?)", id, type);
        users.add(id);
        return id;
    }

    String createProvider() {
        String id = createUser("guest");
        jdbc.update("INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,"
                + "accepting,standing,created_at,updated_at) VALUES(?,15000,"
                + "ST_SetSRID(ST_MakePoint(-97.7,30.2),4326)::geography,'coarse','America/Chicago',TRUE,'active',now(),now())",
                id);
        return id;
    }

    String createSupplier(String phone) {
        String sup = "sup_" + UUID.randomUUID();
        String plc = "plc_" + UUID.randomUUID();
        suppliers.add(sup);
        places.add(plc);
        jdbc.update("INSERT INTO places(id,name,address,category,location,is_seed) VALUES(?,?,?,'barber',"
                + "ST_SetSRID(ST_MakePoint(-97.7,30.2),4326)::geography,FALSE)", plc, "Shop " + sup.substring(4, 10), "10 Oak");
        String hash = phones.hash(phone);
        jdbc.update("INSERT INTO suppliers(id,business_name,phone_hash,phone_ciphertext,phone_last2,verification_status,"
                + "consent_state,consent_version,consent_changed_at,place_id,created_at,updated_at)"
                + " VALUES(?,?,?,?,?,'verified','granted','sms-2026-10-09',now(),?,now(),now())",
                sup, "Shop " + sup.substring(4, 10), hash, phones.encrypt(phone, hash),
                phone.substring(phone.length() - 2), plc);
        return sup;
    }

    ResultActions get(PlugPrincipal who, String requestId) throws Exception {
        var req = MockMvcRequestBuilders.get("/v1/admin/requests/" + requestId + "/matches")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; });
        if (who != null) req.with(authentication(new UsernamePasswordAuthenticationToken(who, null, List.of())));
        return mvc.perform(req);
    }

    @Test void authRoleLimitAndNotFound() throws Exception {
        get(null, "req_missing").andExpect(status().isUnauthorized());

        PlugPrincipal customer = new PlugPrincipal(createUser("guest"), "ses_c", Set.of(PlugPrincipal.SCOPE_GUEST), false);
        get(customer, "req_missing").andExpect(status().isForbidden());

        PlugPrincipal noSecondFactor = staffPrincipal("owner", false);
        get(noSecondFactor, "req_missing").andExpect(status().isForbidden());

        PlugPrincipal nonOwner = staffPrincipal("staff", true);
        for (int n = 0; n < AdminMatchesService.READS_PER_MINUTE; n++) {
            get(nonOwner, "req_missing").andExpect(status().isForbidden());
        }
        // Per-staff limit fires before owner check and before 404 lookup.
        get(nonOwner, "req_missing").andExpect(status().isTooManyRequests());

        PlugPrincipal owner = staffPrincipal("owner", true);
        get(owner, "req_" + UUID.randomUUID()).andExpect(status().isNotFound());
        get(owner, "not_a_req").andExpect(status().isNotFound());
    }

    @Test void returnsOrderedFanOutHistoryAcrossAllOutcomesWithoutLeakingPii(CapturedOutput output) throws Exception {
        String askMarker = "Barber under $35 in 30 minutes amethystfalcon";
        String secretPhone = "+15550199988";
        JsonNode session = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/auth/guest")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"consent_version\":\"2026-09-01\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        String asker = session.at("/account/user_id").asText();
        users.add(asker);

        String reqId = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/requests")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .header("Authorization", "Bearer " + session.get("access_token").asText())
                .header("Idempotency-Key", "ask-" + UUID.randomUUID())
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"text\":\"" + askMarker + "\",\"location\":{\"latitude\":30.2672,\"longitude\":-97.7431,\"precision\":\"fine\"}}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString())
                .path("request_id").asText();
        jdbc.update("UPDATE requests SET status='confirmed' WHERE id=?", reqId);

        String pReleased = createProvider();
        String pConfirmed = createProvider();
        String pOffered = createProvider();
        String pDeclined = createProvider();
        String pSilent = createProvider();
        String sSuppressed = createSupplier("+15550199911");
        String sUnparseable = createSupplier("+15550199922");
        String sContacted = createSupplier(secretPhone);
        String sCapped = createSupplier("+15550199944");

        Instant t0 = Instant.now().minus(Duration.ofMinutes(4));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'app',?,100,90.00,?,1)", "mat_" + UUID.randomUUID(), reqId, pReleased, Timestamp.from(t0));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'app',?,200,85.00,?,1)", "mat_" + UUID.randomUUID(), reqId, pConfirmed, Timestamp.from(t0));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'app',?,300,80.00,?,1)", "mat_" + UUID.randomUUID(), reqId, pOffered, Timestamp.from(t0));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,"
                + "notified_at,replied_at,declined_at,wave) VALUES(?,?,'app',?,400,75.00,?,?,?,1)",
                "mat_" + UUID.randomUUID(), reqId, pDeclined, Timestamp.from(t0), Timestamp.from(t0.plusSeconds(15)),
                Timestamp.from(t0.plusSeconds(15)));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,provider_id,distance_m,rank_score,"
                + "notified_at,silence_checked_at,wave) VALUES(?,?,'app',?,500,70.00,?,?,1)",
                "mat_" + UUID.randomUUID(), reqId, pSilent, Timestamp.from(t0), Timestamp.from(t0.plusSeconds(300)));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,supplier_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'sms',?,600,65.00,?,2)",
                "mat_" + UUID.randomUUID(), reqId, sSuppressed, Timestamp.from(t0.plusSeconds(120)));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,supplier_id,distance_m,rank_score,"
                + "notified_at,hint_count,wave) VALUES(?,?,'sms',?,700,60.00,?,1,2)",
                "mat_" + UUID.randomUUID(), reqId, sUnparseable, Timestamp.from(t0.plusSeconds(120)));
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,supplier_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'sms',?,800,55.00,?,2)",
                "mat_" + UUID.randomUUID(), reqId, sContacted, Timestamp.from(t0.plusSeconds(120)));
        jdbc.update("INSERT INTO request_match_skips(request_id,channel,recipient_id,wave,distance_m,rank_score,reason,skipped_at)"
                + " VALUES(?,'sms',?,1,250,82.00,'capped',?)", reqId, sCapped, Timestamp.from(t0));

        String offRel = "off_" + UUID.randomUUID();
        String offConf = "off_" + UUID.randomUUID();
        String offOpen = "off_" + UUID.randomUUID();
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,distance_m) VALUES(?,?,'Barber',2500,'USD',?,?,?,'confirmed','portal',?,100)",
                offRel, reqId, Timestamp.from(t0.plusSeconds(30)), Timestamp.from(t0.plusSeconds(900)), Timestamp.from(t0.plusSeconds(20)), pReleased);
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,distance_m) VALUES(?,?,'Barber',2800,'USD',?,?,?,'confirmed','portal',?,200)",
                offConf, reqId, Timestamp.from(t0.plusSeconds(35)), Timestamp.from(t0.plusSeconds(900)), Timestamp.from(t0.plusSeconds(25)), pConfirmed);
        jdbc.update("INSERT INTO request_offers(id,request_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,provider_id,distance_m) VALUES(?,?,'Barber',3000,'USD',?,?,?,'confirmed','portal',?,300)",
                offOpen, reqId, Timestamp.from(t0.plusSeconds(40)), Timestamp.from(t0.plusSeconds(900)), Timestamp.from(t0.plusSeconds(30)), pOffered);

        jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at,ended_at)"
                + " VALUES(?,?,?,?,?,'ABCD',?,?,?)",
                "rsv_" + UUID.randomUUID(), reqId, offRel, pReleased, "released",
                Timestamp.from(t0.plusSeconds(600)), Timestamp.from(t0.plusSeconds(40)), Timestamp.from(t0.plusSeconds(50)));
        jdbc.update("INSERT INTO request_reservations(id,request_id,offer_id,provider_id,status,booking_ref,confirm_by,created_at,confirmed_at)"
                + " VALUES(?,?,?,?,?,'EFGH',?,?,?)",
                "rsv_" + UUID.randomUUID(), reqId, offConf, pConfirmed, "confirmed",
                Timestamp.from(t0.plusSeconds(600)), Timestamp.from(t0.plusSeconds(55)), Timestamp.from(t0.plusSeconds(65)));
        jdbc.update("INSERT INTO sms_outbox(id,supplier_id,template,status,request_id,params,created_at,updated_at)"
                + " VALUES(?,?,'outreach','suppressed',?,'{}'::jsonb,?,?)",
                "msg_" + UUID.randomUUID(), sSuppressed, reqId, Timestamp.from(t0.plusSeconds(120)), Timestamp.from(t0.plusSeconds(121)));

        PlugPrincipal owner = staffPrincipal("owner", true);
        LoggingSystem logging = LoggingSystem.get(AdminMatchesTest.class.getClassLoader());
        logging.setLogLevel("org.springframework.web", LogLevel.DEBUG);
        String bodyText;
        try {
            bodyText = get(owner, reqId)
                    .andExpect(status().isOk())
                    .andExpect(header().string("Cache-Control", org.hamcrest.Matchers.containsString("no-store")))
                    .andReturn().getResponse().getContentAsString();
        } finally {
            logging.setLogLevel("org.springframework.web", LogLevel.INFO);
        }

        JsonNode history = mapper.readTree(bodyText);
        ContractSchemas.validate("AdminMatchHistory", history);
        assertThat(history.get("request_id").asText()).isEqualTo(reqId);
        assertThat(history.get("status").asText()).isEqualTo("confirmed");
        assertThat(history.get("contacted").asInt()).isEqualTo(8);
        assertThat(history.get("cap").asInt()).isEqualTo(14);

        Map<String, String> outcomes = new LinkedHashMap<>();
        for (JsonNode m : history.get("matches")) {
            outcomes.put(m.get("recipient_id").asText(), m.get("outcome").asText());
        }
        assertThat(outcomes).containsEntry(pReleased, "released")
                .containsEntry(pConfirmed, "confirmed")
                .containsEntry(pOffered, "offered")
                .containsEntry(pDeclined, "declined")
                .containsEntry(pSilent, "silent")
                .containsEntry(sCapped, "capped")
                .containsEntry(sSuppressed, "suppressed")
                .containsEntry(sUnparseable, "unparseable")
                .containsEntry(sContacted, "contacted");

        assertThat(jdbc.queryForObject("SELECT count(*) FROM audit_events WHERE actor_id=? AND action='admin.read' AND resource_id=?",
                Integer.class, owner.userId(), reqId)).isEqualTo(1);
        assertThat(output.getAll()).contains("/v1/admin/requests/{request_id}/matches")
                .doesNotContain("amethystfalcon", secretPhone, "30.2672", "-97.7431", reqId);
    }
}
