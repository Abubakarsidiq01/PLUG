package app.plug.request;

import app.plug.supply.sms.SupplierPhones;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.authentication;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.security.PlugPrincipal;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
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
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/// End-to-end PostGIS tests for Phase A (security/loophole lockdown) and Phase B (completeness).
@Tag("database")
@SpringBootTest(properties = {
        "plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true", "plug.ratings.enabled=true",
        "plug.account-safety.enabled=true",
        "plug.supplier-messaging.enabled=true", "plug.supplier-messaging.delivery=simulator",
        "plug.supplier-messaging.phone-key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "plug.identity.pepper=phase2-testing-pepper-not-used-in-production",
        "plug.sms.auth-token=twilio-test-auth-token-not-real", "plug.sms.account-sid=AC11111111111111111111111111111111",
        "plug.sms.from-number=+15005550006", "plug.supplier-messaging.public-webhook-url=https://hooks.plug-test.example",
        "plug.supplier-messaging.terms-url=plug.test/sms", "plug.supplier-messaging.support-contact=help@plug.test",
        "plug.guest-mint-per-minute=100"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(AuditHardeningTest.TimeConfig.class)
class AuditHardeningTest {
    static final Instant START = Instant.parse("2026-10-12T18:00:00Z");
    static final double LAT = 43.25;
    static final double LON = -98.25;
    static final String BASE = "{\"latitude\":" + LAT + ",\"longitude\":" + LON + ",\"precision\":\"coarse\"}";
    static final ReservationTest.MutableClock CLOCK = new ReservationTest.MutableClock();

    @TestConfiguration static class TimeConfig {
        @Bean @Primary RequestClock auditTestClock() { return new RequestClock(CLOCK); }
    }

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired JdbcTemplate jdbc;
    @Autowired RequestService requests;
    @Autowired SupplierPhones phones;
    @Autowired PlatformTransactionManager transactions;

    private final List<String> users = new ArrayList<>();
    private final List<String> staff = new ArrayList<>();
    private final List<String> suppliers = new ArrayList<>();
    private final List<String> places = new ArrayList<>();

    @BeforeEach void reset() { CLOCK.now = START; }

    @AfterEach void cleanup() {
        new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
            for (String user : users) {
                jdbc.update("DELETE FROM safety_reports WHERE reporter=?", user);
                jdbc.update("DELETE FROM request_reservations WHERE provider_id=?", user);
                jdbc.update("DELETE FROM request_offers WHERE provider_id=?", user);
                jdbc.update("DELETE FROM request_matches WHERE provider_id=?", user);
                jdbc.update("DELETE FROM score_history WHERE provider_id=?", user);
                jdbc.update("DELETE FROM provider_scores WHERE user_id=?", user);
                jdbc.update("DELETE FROM request_idempotency WHERE user_id=?", user);
                jdbc.update("DELETE FROM requests WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_availability WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_skills WHERE user_id=?", user);
                jdbc.update("DELETE FROM provider_profiles WHERE user_id=?", user);
                jdbc.update("DELETE FROM sessions WHERE user_id=?", user);
                jdbc.update("DELETE FROM consents WHERE user_id=?", user);
                jdbc.update("DELETE FROM users WHERE id=?", user);
            }
            for (String admin : staff) {
                jdbc.update("UPDATE provider_profiles SET licence_verified_by=NULL WHERE licence_verified_by=?", admin);
                jdbc.update("DELETE FROM staff_accounts WHERE user_id=?", admin);
                jdbc.update("DELETE FROM users WHERE id=?", admin);
            }
            for (String sup : suppliers) {
                jdbc.update("DELETE FROM sms_outbox WHERE supplier_id=?", sup);
                jdbc.update("DELETE FROM supplier_consent_events WHERE supplier_id=?", sup);
                jdbc.update("DELETE FROM suppliers WHERE id=?", sup);
            }
            for (String plc : places) jdbc.update("DELETE FROM places WHERE id=?", plc);
        });
        users.clear();
        staff.clear();
        suppliers.clear();
        places.clear();
    }

    private JsonNode rawGuest() throws Exception {
        JsonNode session = mapper.readTree(mvc.perform(post("/v1/auth/guest")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"consent_version\":\"2026-12-29\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        users.add(session.at("/account/user_id").asText());
        return session;
    }

    private JsonNode member() throws Exception {
        JsonNode session = rawGuest();
        String uid = session.at("/account/user_id").asText();
        jdbc.update("UPDATE users SET account_type='phone' WHERE id=?", uid);
        return mapper.readTree(mvc.perform(post("/v1/auth/refresh")
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"refresh_token\":\"" + session.path("refresh_token").asText() + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
    }

    private PlugPrincipal owner() {
        String id = "usr_staff-" + UUID.randomUUID();
        jdbc.update("INSERT INTO users(id,account_type) VALUES(?,'staff')", id);
        jdbc.update("INSERT INTO staff_accounts(user_id,email,password_hash,role) VALUES(?,?,'not-a-real-hash','owner')",
                id, id.substring(4, 24).toLowerCase() + "@example.com");
        staff.add(id);
        return new PlugPrincipal(id, "ses_staff", Set.of(PlugPrincipal.SCOPE_ADMIN), true);
    }

    private String bearer(JsonNode s) { return "Bearer " + s.path("access_token").asText(); }
    private String userId(JsonNode s) { return s.at("/account/user_id").asText(); }

    private void makeProvider(JsonNode who, String skillsJson, String licence) throws Exception {
        String body = "{\"skill_tags\":" + skillsJson + ",\"travel_radius_m\":15000,\"base_location\":" + BASE
                + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"00:00\",\"to\":\"24:00\"}],"
                + "\"time_zone\":\"America/Chicago\"" + (licence == null ? "" : ",\"licence_ref\":\"" + licence + "\"") + "}";
        mvc.perform(post("/v1/providers/skills").header("Authorization", bearer(who))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content(body))
                .andExpect(status().isOk());
    }

    private record Booking(String requestId, String offerId, String matchId, String bookingRef, Instant slot) {}

    private Booking createConfirmedPortalBooking(JsonNode customer, JsonNode provider,
            String skillsJson, String askText, Integer durationMinutes) throws Exception {
        makeProvider(provider, skillsJson, null);
        JsonNode created = mapper.readTree(mvc.perform(post("/v1/requests")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "req-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"text\":\"" + askText + "\",\"location\":" + BASE + "}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        String reqId = created.path("request_id").asText();
        requests.workOnce();
        String matchId = jdbc.queryForObject("SELECT match_id FROM request_matches WHERE request_id=? AND provider_id=?",
                String.class, reqId, userId(provider));
        Instant slot = START.plus(Duration.ofHours(1));
        String offerBody = "{\"price_cents\":4000,\"currency\":\"USD\",\"available_at\":\"" + slot + "\""
                + (durationMinutes == null ? "" : ",\"estimated_duration_m\":" + durationMinutes) + "}";
        JsonNode offer = mapper.readTree(mvc.perform(post("/v1/requests/" + reqId + "/offers")
                .header("Authorization", bearer(provider))
                .header("Idempotency-Key", "off-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content(offerBody))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        String offerId = offer.path("offer_id").asText();
        requests.workOnce();
        jdbc.update("UPDATE requests SET status='ranked' WHERE id=? AND status='awaiting_responses'", reqId);
        JsonNode selected = mapper.readTree(mvc.perform(post("/v1/requests/" + reqId + "/select")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "sel-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"offer_id\":\"" + offerId + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        String ref = selected.at("/reservation/booking_ref").asText();
        mvc.perform(post("/v1/providers/me/inbox/" + matchId + "/reservation")
                .header("Authorization", bearer(provider))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"decision\":\"confirm\"}"))
                .andExpect(status().isOk());
        return new Booking(reqId, offerId, matchId, ref, slot);
    }

    @Test void guestCannotAccessMemberOnlyRoutes() throws Exception {
        JsonNode g = rawGuest();
        String auth = bearer(g);
        String reqId = "req_" + UUID.randomUUID();
        mvc.perform(post("/v1/providers/skills").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(get("/v1/providers/me").header("Authorization", auth)).andExpect(status().isForbidden());
        mvc.perform(get("/v1/providers/me/inbox").header("Authorization", auth)).andExpect(status().isForbidden());
        mvc.perform(post("/v1/requests/" + reqId + "/offers").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post("/v1/requests/" + reqId + "/select").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post("/v1/requests/" + reqId + "/rating").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post("/v1/requests/" + reqId + "/outcome").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(get("/v1/requests/" + reqId + "/messages").header("Authorization", auth))
                .andExpect(status().isForbidden());
        mvc.perform(post("/v1/requests/" + reqId + "/messages").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post("/v1/reports").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post("/v1/me/devices").header("Authorization", auth)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(delete("/v1/me").header("Authorization", auth)).andExpect(status().isForbidden());
    }

    @Test void deleteAccountRemovesMemberAndInvalidatesSession() throws Exception {
        JsonNode m = member();
        String uid = userId(m);
        mvc.perform(delete("/v1/me").header("Authorization", bearer(m))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                .andExpect(status().isNoContent());
        mvc.perform(get("/v1/me").header("Authorization", bearer(m))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                .andExpect(status().isUnauthorized());
        assertThat(jdbc.queryForObject("SELECT deleted_at IS NOT NULL FROM users WHERE id=?", Boolean.class, uid)).isTrue();
        users.remove(uid);
    }

    @Test void guestAskTriggersZeroSmsFanOut() throws Exception {
        String sup = "sup_" + UUID.randomUUID();
        suppliers.add(sup);
        String plc = "plc_" + UUID.randomUUID();
        places.add(plc);
        String phone = TwilioWebhookBase.newPhone();
        String hash = phones.hash(phone);
        jdbc.update("INSERT INTO places(id,name,address,category,location,is_seed) VALUES(?,'SMS Shop','1 Main','barber',"
                + "ST_SetSRID(ST_MakePoint(?,?),4326)::geography,FALSE)", plc, LON, LAT);
        jdbc.update("""
                INSERT INTO suppliers(id,business_name,phone_hash,phone_ciphertext,phone_last2,verification_status,
                    consent_state,consent_version,consent_changed_at,skill_tags,place_id,service_radius_m,
                    hours,time_zone,created_at,updated_at)
                VALUES(?,'SMS Shop',?,?,?,'verified','granted','sms-2026-10-09',now(),ARRAY['barber'],?,15000,
                    '[{"days":"every_day","from":"00:00","to":"24:00"}]'::jsonb,'America/Chicago',now(),now())
                """, sup, hash, phones.encrypt(phone, hash), phone.substring(phone.length() - 2), plc);

        JsonNode g = rawGuest();
        JsonNode created = mapper.readTree(mvc.perform(post("/v1/requests")
                .header("Authorization", bearer(g))
                .header("Idempotency-Key", "g-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"text\":\"Barber under $50 today\",\"location\":" + BASE + "}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        String reqId = created.path("request_id").asText();
        requests.workOnce();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE request_id=? AND channel='sms'",
                Integer.class, reqId)).isZero();
    }

    @Test void bookingMessagesEnforceOwnershipStatusAndIdempotency() throws Exception {
        JsonNode customer = member();
        JsonNode provider = member();
        JsonNode stranger = member();
        Booking b = createConfirmedPortalBooking(customer, provider, "[\"barber\"]", "Barber under $50 today", 60);

        String key = "msg-" + UUID.randomUUID();
        JsonNode sent = mapper.readTree(mvc.perform(post("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", key)
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"kind\":\"address_share\",\"body\":\"101 Main St, Apt 4\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("BookingMessage", sent);

        // Idempotent replay returns exact same message id.
        JsonNode replay = mapper.readTree(mvc.perform(post("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", key)
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"kind\":\"address_share\",\"body\":\"101 Main St, Apt 4\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        assertThat(replay.path("message_id").asText()).isEqualTo(sent.path("message_id").asText());

        // Provider replies with arrival status.
        mvc.perform(post("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(provider))
                .header("Idempotency-Key", "arr-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"kind\":\"arrival_status\",\"body\":\"on_my_way\"}"))
                .andExpect(status().isCreated());

        // Customer reads both messages.
        JsonNode list = mapper.readTree(mvc.perform(get("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(customer))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("BookingMessageList", list);
        assertThat(list.path("messages")).hasSize(2);

        // Stranger gets 404.
        mvc.perform(get("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(stranger))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                .andExpect(status().isNotFound());

        // Once completed, sending returns 409 messages_closed while reading stays allowed.
        jdbc.update("UPDATE requests SET status='completed' WHERE id=?", b.requestId());
        JsonNode closed = mapper.readTree(mvc.perform(post("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "late-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"kind\":\"text\",\"body\":\"Thanks!\"}"))
                .andExpect(status().isConflict()).andReturn().getResponse().getContentAsString());
        assertThat(closed.at("/error/details/0/code").asText()).isEqualTo("messages_closed");
        mvc.perform(get("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(customer))
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; }))
                .andExpect(status().isOk());
    }

    @Test void aLongChatReturnsTheNewestHundredOldestFirst() throws Exception {
        JsonNode customer = member();
        Booking b = createConfirmedPortalBooking(customer, member(), "[\"barber\"]", "Barber under $50 today", 60);
        // Messages 101 and 102 share a time, so only the id orders them.
        jdbc.update("INSERT INTO booking_messages(id,request_id,sender_id,sender_role,kind,body,created_at)"
                + " SELECT 'msg_'||lpad(n::text,3,'0')||'-'||?,?,?,'customer','text',n::text,?::timestamptz+least(n,101)*interval '1 second'"
                + " FROM generate_series(1,102) n", UUID.randomUUID().toString(), b.requestId(), userId(customer), Timestamp.from(START));
        JsonNode list = mapper.readTree(mvc.perform(get("/v1/requests/" + b.requestId() + "/messages")
                .header("Authorization", bearer(customer))).andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("BookingMessageList", list);
        assertThat(list.findValuesAsText("body")).isEqualTo(
                java.util.stream.IntStream.rangeClosed(3, 102).mapToObj(Integer::toString).toList());
    }

    @Test void adminLicenceVerificationSetsAndChangingLicenceClearsIt() throws Exception {
        JsonNode provider = member();
        makeProvider(provider, "[\"electrical\"]", "LA-EL-999");
        PlugPrincipal admin = owner();

        JsonNode verified = mapper.readTree(mvc.perform(post("/v1/admin/providers/" + userId(provider) + "/licence")
                .with(authentication(new UsernamePasswordAuthenticationToken(admin, null, List.of())))
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"verified\":true,\"reason\":\"Checked state registry\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString());
        ContractSchemas.validate("AdminProvider", verified);
        assertThat(verified.path("licence_verified").asBoolean()).isTrue();

        // Updating licence_ref clears verification until staff re-checks it.
        makeProvider(provider, "[\"electrical\"]", "LA-EL-1000");
        assertThat(jdbc.queryForObject("SELECT licence_verified_at FROM provider_profiles WHERE user_id=?",
                Timestamp.class, userId(provider))).isNull();
    }

    @Test void multiHourSlotOverlapRejectedOnOffer() throws Exception {
        JsonNode customer1 = member();
        JsonNode customer2 = member();
        JsonNode provider = member();
        Booking first = createConfirmedPortalBooking(customer1, provider,
                "[\"house_cleaning\"]", "House cleaning under $200 today", 180);

        // Second request overlaps at +90m inside the 180m window.
        JsonNode req2 = mapper.readTree(mvc.perform(post("/v1/requests")
                .header("Authorization", bearer(customer2))
                .header("Idempotency-Key", "req2-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"text\":\"House cleaning under $200 today\",\"location\":" + BASE + "}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        String req2Id = req2.path("request_id").asText();
        requests.workOnce();

        Instant overlapping = first.slot().plus(Duration.ofMinutes(90));
        JsonNode err = mapper.readTree(mvc.perform(post("/v1/requests/" + req2Id + "/offers")
                .header("Authorization", bearer(provider))
                .header("Idempotency-Key", "ov-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"price_cents\":4500,\"currency\":\"USD\",\"available_at\":\"" + overlapping
                        + "\",\"estimated_duration_m\":60}"))
                .andExpect(status().isConflict()).andReturn().getResponse().getContentAsString());
        assertThat(err.at("/error/details/0/code").asText()).isEqualTo("slot_conflict");
    }

    @Test void customerCompletedAutoSettlesAfter48HoursAndUnlocksRating() throws Exception {
        JsonNode customer = member();
        JsonNode provider = member();
        Booking b = createConfirmedPortalBooking(customer, provider, "[\"barber\"]", "Barber under $50 today", 60);
        jdbc.update("UPDATE request_reservations SET outcome_required=true WHERE request_id=?", b.requestId());

        CLOCK.now = b.slot().plus(Duration.ofMinutes(30));
        mvc.perform(post("/v1/requests/" + b.requestId() + "/outcome")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "out-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"response\":\"completed\"}"))
                .andExpect(status().isOk());
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, b.requestId()))
                .isEqualTo("confirmed");

        CLOCK.now = b.slot().plus(Duration.ofHours(49));
        requests.workOnce();
        assertThat(jdbc.queryForObject("SELECT status FROM requests WHERE id=?", String.class, b.requestId()))
                .isEqualTo("completed");

        mvc.perform(post("/v1/requests/" + b.requestId() + "/rating")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "rat-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"score\":100,\"review\":\"Great cut\"}"))
                .andExpect(status().isOk());
    }

    @Test void noShowCreatesSafetyReportAndLeavesTheScoreAlone() throws Exception {
        JsonNode customer = member();
        JsonNode provider = member();
        Booking b = createConfirmedPortalBooking(customer, provider, "[\"barber\"]", "Barber under $50 today", 60);
        jdbc.update("UPDATE request_reservations SET outcome_required=true WHERE request_id=?", b.requestId());

        CLOCK.now = b.slot().plus(Duration.ofMinutes(30));
        mvc.perform(post("/v1/requests/" + b.requestId() + "/outcome")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "ns-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON).content("{\"response\":\"no_show\"}"))
                .andExpect(status().isOk());

        assertThat(jdbc.queryForObject("SELECT count(*) FROM score_history WHERE provider_id=? AND cause='no_show_detected'",
                Integer.class, userId(provider))).isZero();
        assertThat(jdbc.queryForObject("SELECT no_show_penalized FROM request_reservations WHERE request_id=?",
                Boolean.class, b.requestId())).isFalse();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM safety_reports WHERE reporter=?",
                Integer.class, userId(customer))).isEqualTo(1);
    }

    @Test void threePostConfirmCancellationsThrottleFurtherSelection() throws Exception {
        JsonNode customer = member();
        for (int i = 0; i < 3; i++) {
            String reqId = "req_" + UUID.randomUUID();
            jdbc.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at)"
                    + " VALUES(?,?,'Barber','expired',?,?,?)", reqId, userId(customer),
                    Timestamp.from(START), Timestamp.from(START), Timestamp.from(START.plus(Duration.ofHours(2))));
            jdbc.update("INSERT INTO customer_cancellations(user_id,request_id,canceled_at) VALUES(?,?,?)",
                    userId(customer), reqId, Timestamp.from(START.minus(Duration.ofDays(i + 1))));
        }
        JsonNode provider = member();
        makeProvider(provider, "[\"barber\"]", null);
        JsonNode created = mapper.readTree(mvc.perform(post("/v1/requests")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "cap-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"text\":\"Barber under $50 today\",\"location\":" + BASE + "}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        String reqId = created.path("request_id").asText();
        requests.workOnce();
        Instant slot = START.plus(Duration.ofHours(1));
        JsonNode offer = mapper.readTree(mvc.perform(post("/v1/requests/" + reqId + "/offers")
                .header("Authorization", bearer(provider))
                .header("Idempotency-Key", "off-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"price_cents\":3000,\"currency\":\"USD\",\"available_at\":\"" + slot + "\"}"))
                .andExpect(status().isCreated()).andReturn().getResponse().getContentAsString());
        requests.workOnce();
        jdbc.update("UPDATE requests SET status='ranked' WHERE id=? AND status='awaiting_responses'", reqId);

        mvc.perform(post("/v1/requests/" + reqId + "/select")
                .header("Authorization", bearer(customer))
                .header("Idempotency-Key", "sel-blocked-" + UUID.randomUUID())
                .with(r -> { r.setRemoteAddr(UUID.randomUUID().toString()); return r; })
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"offer_id\":\"" + offer.path("offer_id").asText() + "\"}"))
                .andExpect(status().isTooManyRequests())
                // The oldest of the three was 3 days ago, so 27 days are left.
                .andExpect(org.springframework.test.web.servlet.result.MockMvcResultMatchers
                        .jsonPath("$.error.retry_after_seconds").value(27 * 86400 + 1));
    }

    @Test void aBlockEitherWayClosesTheChatAndHidesTheAddressButCancelStillWorks() throws Exception {
        for (boolean customerBlocks : new boolean[] {true, false}) {
            CLOCK.now = START;
            JsonNode customer = member();
            JsonNode provider = member();
            Booking b = createConfirmedPortalBooking(customer, provider, "[\"barber\"]", "Barber under $50 today", 60);
            String path = "/v1/requests/" + b.requestId() + "/messages";
            message(customer, path).andExpect(status().isCreated());
            String blocker = userId(customerBlocks ? customer : provider);
            jdbc.update("INSERT INTO live_blocks(blocker,blocked) VALUES(?,?)", blocker, userId(customerBlocks ? provider : customer));
            for (JsonNode who : new JsonNode[] {customer, provider}) {
                var refused = mapper.readTree(message(who, path).andExpect(status().isConflict()).andReturn().getResponse().getContentAsString());
                assertThat(refused.at("/error/details/0/code").asText()).isEqualTo("messages_closed");
                mvc.perform(get(path).header("Authorization", bearer(who))).andExpect(status().isNotFound());
            }
            assertThat(jdbc.queryForObject("SELECT count(*) FROM booking_messages WHERE request_id=?", Integer.class, b.requestId())).isEqualTo(1);
            // The booking can be canceled until its slot and duration are over, not after.
            CLOCK.now = b.slot().plus(Duration.ofMinutes(customerBlocks ? 59 : 60));
            var canceled = mvc.perform(post("/v1/requests/" + b.requestId() + "/cancel").header("Authorization", bearer(customer)));
            if (customerBlocks) canceled.andExpect(status().isOk());
            else canceled.andExpect(status().isConflict()).andExpect(org.springframework.test.web.servlet.result.MockMvcResultMatchers
                    .jsonPath("$.error.details[0].code").value("not_cancelable"));
            jdbc.update("DELETE FROM live_blocks WHERE blocker=?", blocker);
        }
    }

    private org.springframework.test.web.servlet.ResultActions message(JsonNode who, String path) throws Exception {
        return mvc.perform(post(path).header("Authorization", bearer(who)).header("Idempotency-Key", "blk-" + UUID.randomUUID())
                .contentType(MediaType.APPLICATION_JSON).content("{\"kind\":\"address_share\",\"body\":\"101 Main St\"}"));
    }
}
