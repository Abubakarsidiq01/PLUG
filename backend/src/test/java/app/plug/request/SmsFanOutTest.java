package app.plug.request;

import app.plug.request.MatchService;
import app.plug.request.RequestClock;
import app.plug.request.RequestService;

import app.plug.supply.sms.OutboundSmsWorker;
import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

/// P3.S4-sms: SMS supplier matching and fan-out inside the combined cap of 14 across in-app and SMS
/// (contract 0.7.4), plus outbound reservation_request / reservation_canceled / reservation_timed_out texts.
@Tag("database")
@SpringBootTest(properties = {
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false", "plug.provider-inbox.enabled=true",
        "plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real", "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006", "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example",
        "plug.supplier-messaging.terms-url=plug.test/sms", "plug.supplier-messaging.support-contact=help@plug.test"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(SmsFanOutTest.TimeConfig.class)
class SmsFanOutTest {
    /// Isolated coordinates (~44 N, -101 W) far from seed places and other tests.
    static final double LAT = 44.5;
    static final double LON = -101.5;
    static final Instant START = Instant.parse("2026-10-09T18:00:00Z"); // 1:00 PM CDT
    static final ReservationTest.MutableClock CLOCK = new ReservationTest.MutableClock();

    @TestConfiguration static class TimeConfig {
        @Bean @Primary RequestClock testRequestClock() { return new RequestClock(CLOCK); }
    }

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired RequestService requests;
    @Autowired OutboundSmsWorker outbound;
    @Autowired SupplierPhones phones;

    private final List<String> users = new ArrayList<>();
    private final List<String> suppliers = new ArrayList<>();
    private final List<String> places = new ArrayList<>();
    private final List<String> phoneList = new ArrayList<>();

    @BeforeEach void reset() {
        CLOCK.now = START;
        jdbc.update("UPDATE sms_outbox SET next_attempt_at=now() + interval '100 years' WHERE status='queued'");
    }

    @AfterEach void cleanup() {
        for (String user : users) {
            jdbc.update("DELETE FROM request_reservations WHERE request_id IN (SELECT id FROM requests WHERE user_id=?)", user);
            jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
            jdbc.update("DELETE FROM requests WHERE user_id=?", user);
            jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
            jdbc.update("DELETE FROM users WHERE id=?", user);
        }
        for (String phone : phoneList) jdbc.update("DELETE FROM sms_suppressions WHERE phone_hash=?", phones.hash(phone));
        for (String sup : suppliers) {
            jdbc.update("DELETE FROM sms_outbox WHERE supplier_id=?", sup);
            jdbc.update("DELETE FROM supplier_consent_events WHERE supplier_id=?", sup);
            jdbc.update("DELETE FROM suppliers WHERE id=?", sup);
        }
        for (String plc : places) jdbc.update("DELETE FROM places WHERE id=?", plc);
    }

    JsonNode guest() throws Exception {
        JsonNode session = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/auth/guest")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"consent_version\":\"2026-12-28\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        users.add(session.at("/account/user_id").asText());
        jdbc.update("UPDATE users SET account_type='phone' WHERE id=?", session.at("/account/user_id").asText());
        session = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/auth/refresh")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"refresh_token\":\"" + session.path("refresh_token").asText() + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        return session;
    }

    String appProvider(double latOffset) throws Exception {
        JsonNode p = guest();
        String uid = p.at("/account/user_id").asText();
        mvc.perform(MockMvcRequestBuilders.post("/v1/providers/skills")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .header("Authorization", "Bearer " + p.get("access_token").asText())
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"skill_tags\":[\"barber\"],\"travel_radius_m\":15000,"
                        + "\"base_location\":{\"latitude\":" + (LAT + latOffset) + ",\"longitude\":" + LON + ",\"precision\":\"coarse\"},"
                        + "\"availability\":[{\"days\":\"every_day\",\"from\":\"09:00\",\"to\":\"24:00\"}],"
                        + "\"time_zone\":\"America/Chicago\"}"))
                .andExpect(status().isOk());
        return uid;
    }

    String smsSupplier(double latOffset, String verification, String consent, boolean suppress) {
        String id = "sup_" + UUID.randomUUID();
        suppliers.add(id);
        String plc = "plc_" + UUID.randomUUID();
        places.add(plc);
        String phone = TwilioWebhookBase.newPhone();
        phoneList.add(phone);
        String hash = phones.hash(phone);
        jdbc.update("INSERT INTO places(id,name,address,category,location,is_seed) VALUES(?,?,?,'barber',"
                + "ST_SetSRID(ST_MakePoint(?,?),4326)::geography,FALSE)",
                plc, "Shop " + id.substring(4, 10), "100 Oak St", LON, LAT + latOffset);
        jdbc.update("""
                INSERT INTO suppliers(id,business_name,phone_hash,phone_ciphertext,phone_last2,verification_status,
                    consent_state,consent_version,consent_changed_at,paused_until,skill_tags,place_id,service_radius_m,
                    hours,time_zone,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,CASE WHEN ?='paused' THEN now()+interval '1 day' END,ARRAY['barber'],?,?,
                    '[{"days":"every_day","from":"09:00","to":"24:00"}]'::jsonb,'America/Chicago',now(),now())
                """, id, "Shop " + id.substring(4, 10), hash, phones.encrypt(phone, hash),
                phone.substring(phone.length() - 2), verification, consent, "sms-2026-10-09",
                Timestamp.from(Instant.now()), consent, plc, 15_000);
        if (suppress) {
            jdbc.update("INSERT INTO sms_suppressions(phone_hash,supplier_id,state,source,since,phone_last2)"
                    + " VALUES(?,?,'revoked','sms_keyword',now(),?)",
                    hash, id, phone.substring(phone.length() - 2));
        }
        return id;
    }

    String ask(JsonNode asker) throws Exception {
        JsonNode created = mapper.readTree(mvc.perform(MockMvcRequestBuilders.post("/v1/requests")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .header("Authorization", "Bearer " + asker.get("access_token").asText())
                .header("Idempotency-Key", "ask-" + UUID.randomUUID())
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"text\":\"Barber under $45 in 4 hours\","
                        + "\"location\":{\"latitude\":" + LAT + ",\"longitude\":" + LON + ",\"precision\":\"coarse\"}}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        return created.path("request_id").asText();
    }

    void work(int seconds) {
        CLOCK.now = START.plusSeconds(seconds);
        requests.workOnce();
    }

    @Test void combinedFanOutAcrossInAppAndSmsNeverExceedsFourteenAndExcludesIneligibleSuppliers() throws Exception {
        // 10 eligible in-app providers + 10 eligible SMS suppliers = 20 total; cap must hold at 14 (6+4+4).
        for (int n = 0; n < 10; n++) appProvider(0.001 * (n + 1));
        List<String> eligibleSms = new ArrayList<>();
        for (int n = 0; n < 10; n++) eligibleSms.add(smsSupplier(0.0015 * (n + 1), "verified", "granted", false));
        // Ineligible SMS suppliers: unverified, suspended, stopped, paused, outside radius.
        String unverified = smsSupplier(0.0001, "pending_verification", "granted", false);
        String suspended = smsSupplier(0.0001, "suspended", "granted", false);
        String stopped = smsSupplier(0.0001, "verified", "revoked", true);
        String paused = smsSupplier(0.0001, "verified", "paused", false);
        String far = smsSupplier(0.5, "verified", "granted", false);

        String reqId = ask(guest());
        work(0);
        work(0);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=?", Integer.class, reqId)).isEqualTo(6);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=? AND channel='sms'",
                Integer.class, reqId)).isGreaterThan(0);

        work(120);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=?", Integer.class, reqId)).isEqualTo(10);

        work(240);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=?", Integer.class, reqId)).isEqualTo(14);

        work(300);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=?", Integer.class, reqId)).isEqualTo(14);

        // Excluded suppliers were never contacted.
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=? AND supplier_id = ANY(?)",
                Integer.class, reqId, new String[] {unverified, suspended, stopped, paused, far})).isZero();

        // Queued outreach rows render and send cleanly via OutboundSmsWorker.
        int smsMatched = jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=? AND channel='sms'",
                Integer.class, reqId);
        int sent = 0;
        for (int batch = 0; batch < 3; batch++) sent += outbound.sendDue();
        assertThat(sent).isEqualTo(smsMatched);
    }

    @Test void supplierWithOpenContextOrAtHourlyCapIsSkipped() throws Exception {
        String busy = smsSupplier(0.001, "verified", "granted", false);
        String capped = smsSupplier(0.002, "verified", "granted", false);
        String free = smsSupplier(0.003, "verified", "granted", false);

        // Give 'capped' 4 recent matches in the last hour.
        JsonNode asker = guest();
        for (int n = 0; n < MatchService.NOTIFICATIONS_PER_HOUR; n++) {
            String priorReq = ask(asker);
            jdbc.update("UPDATE requests SET status='expired', no_result_reason='no_offers' WHERE id=?", priorReq);
            jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,supplier_id,distance_m,rank_score,notified_at,wave)"
                    + " VALUES(?,?,'sms',?,100,50.00,?,1)",
                    "mat_" + UUID.randomUUID(), priorReq, capped, Timestamp.from(START.minus(Duration.ofMinutes(10))));
        }
        // Give 'busy' an open outreach match on an active request.
        String openReq = ask(asker);
        jdbc.update("UPDATE requests SET status='awaiting_responses' WHERE id=?", openReq);
        jdbc.update("INSERT INTO request_matches(match_id,request_id,channel,supplier_id,distance_m,rank_score,notified_at,wave)"
                + " VALUES(?,?,'sms',?,100,50.00,?,1)",
                "mat_" + UUID.randomUUID(), openReq, busy, Timestamp.from(START.minus(Duration.ofMinutes(1))));

        String fresh = ask(guest());
        work(0);
        work(0);
        List<String> matched = jdbc.queryForList("SELECT supplier_id FROM request_matches WHERE request_id=?", String.class, fresh);
        assertThat(matched).containsExactly(free);
    }

    @Test void selectingSmsOfferQueuesReservationRequestAndTimeoutOrCancelQueuesNotice() throws Exception {
        String sup = smsSupplier(0.001, "verified", "granted", false);
        JsonNode asker = guest();
        String reqId = ask(asker);
        work(0);
        work(0);
        assertThat(jdbc.queryForObject("SELECT supplier_id FROM request_matches WHERE request_id=?", String.class, reqId)).isEqualTo(sup);

        // Insert a live SMS offer from that supplier and move request to ranked.
        String offerId = "off_" + UUID.randomUUID();
        String plc = jdbc.queryForObject("SELECT place_id FROM suppliers WHERE id=?", String.class, sup);
        jdbc.update("INSERT INTO request_offers(id,request_id,place_id,service_name,price_cents,currency,available_at,expires_at,"
                + "observed_at,truth_label,source,supplier_id,distance_m) VALUES(?,?,?,?,3000,'USD',?,?,?,'confirmed','sms',?,111)",
                offerId, reqId, plc, "Barber", Timestamp.from(START.plus(Duration.ofMinutes(20))),
                Timestamp.from(START.plus(Duration.ofMinutes(35))), Timestamp.from(START), sup);
        jdbc.update("UPDATE request_matches SET replied_at=? WHERE request_id=? AND supplier_id=?",
                Timestamp.from(START), reqId, sup);
        jdbc.update("UPDATE requests SET status='ranked' WHERE id=?", reqId);

        mvc.perform(MockMvcRequestBuilders.post("/v1/requests/" + reqId + "/select")
                .header("Authorization", "Bearer " + asker.get("access_token").asText())
                .header("Idempotency-Key", "sel-" + UUID.randomUUID())
                .contentType(MediaType.APPLICATION_JSON).content("{\"offer_id\":\"" + offerId + "\"}"))
                .andExpect(status().isOk());
        assertThat(jdbc.queryForObject("SELECT count(*) FROM sms_outbox WHERE supplier_id=? AND template='reservation_request'",
                Integer.class, sup)).isEqualTo(1);

        // Timeout queues reservation_timed_out and renders cleanly.
        CLOCK.now = START.plus(Duration.ofMinutes(25));
        requests.workOnce();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM sms_outbox WHERE supplier_id=? AND template='reservation_timed_out'",
                Integer.class, sup)).isEqualTo(1);
        assertThat(outbound.sendDue()).isEqualTo(3); // outreach + reservation_request + reservation_timed_out
    }
}
