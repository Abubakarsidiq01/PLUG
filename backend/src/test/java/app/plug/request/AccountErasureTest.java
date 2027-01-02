package app.plug.request;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import app.plug.foundation.ContractSchemas;
import app.plug.identity.AccountEraser;
import app.plug.identity.ReappliedDeletions;
import app.plug.neighbor.NeighborAskController;
import com.fasterxml.jackson.databind.JsonNode;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.transaction.support.TransactionTemplate;

/// A deleted account's history is locked at once, erased after 30 days, and kept by a hold or a report.
@ExtendWith(OutputCaptureExtension.class)
class AccountErasureTest extends AccountDeletionSupport {
    @Autowired AccountEraser eraser;
    @Autowired NeighborAskController neighborAsks;
    @Autowired ReappliedDeletions reapplied;
    @Autowired ProviderService profiles;

    /// In every piece of text the leaving person wrote, so one search finds anything left behind. Letters only:
    /// a run of digits reads as a phone number and the offer note is refused.
    private final String marker = "zq" + UUID.randomUUID().toString().replaceAll("[^a-f]", "");

    /// An account another test left due for erasure would use up this run's cap.
    @BeforeEach void nobodyElseIsWaiting() {
        jdbc.update("UPDATE users SET erased_at=now() WHERE status='deleted' AND erased_at IS NULL");
    }

    @AfterEach void removeHoldsAndPlace() {
        for (String user : users) jdbc.update("DELETE FROM account_holds WHERE user_id=?", user);
        jdbc.update("DELETE FROM scout_tasks WHERE check_id='chk_erasure'");
        jdbc.update("DELETE FROM live_checks WHERE id='chk_erasure'");
        jdbc.update("DELETE FROM live_places WHERE place_id='plc_erasure'");
        jdbc.update("DELETE FROM places WHERE id='plc_erasure'");
        for (String user : users) jdbc.update("DELETE FROM asks WHERE user_id=?", user);
        for (String user : users) jdbc.update("DELETE FROM place_questions WHERE user_id=?", user);
    }

    /// A finished visit with words from both people in every place the app stores words.
    private Booking visited(JsonNode customer, JsonNode provider, String customerWords, String providerWords) throws Exception {
        CLOCK.now = START;
        String id = waiting(customer);
        String offer = offer(provider, id, "Offer " + providerWords);
        service.workOnce();
        post(customer, "/v1/requests/" + id + "/select", "{\"offer_id\":\"" + offer + "\"}").andExpect(status().isOk());
        var booking = new Booking(customer, provider, id, matchId(id, provider), offer);
        service.decide(userId(provider), booking.matchId(), "confirm");
        for (var who : List.of(customer, provider)) {
            String words = who == customer ? customerWords : providerWords;
            post(who, "/v1/requests/" + id + "/messages", "{\"kind\":\"text\",\"body\":\"Message " + words + "\"}")
                    .andExpect(status().isCreated());
        }
        CLOCK.now = START.plus(Duration.ofMinutes(21));
        jdbc.update("UPDATE requests SET text=? WHERE id=?", "Request " + customerWords, id);
        jdbc.update("UPDATE request_constraints SET service_name=? WHERE request_id=?", "Service " + customerWords, id);
        jdbc.update("UPDATE request_offers SET service_name=? WHERE id=?", "Service " + customerWords, offer);
        jdbc.update("INSERT INTO job_ratings(id,request_id,score,review,status,submitted_at,dispute_reason,disputed_at)"
                + " VALUES(?,?,70,?,'held',now(),?,now())", "rat_" + UUID.randomUUID(), id, "Review " + customerWords, "Dispute " + providerWords);
        jdbc.update("INSERT INTO asks(id,user_id,text,ask_type,request_id,latitude,longitude,location_precision,created_at,updated_at)"
                + " VALUES(?,?,?,'service_request',?,47,-110,'coarse',now(),now())", "ask_" + UUID.randomUUID(), userId(customer),
                "Ask " + customerWords, id);
        return booking;
    }

    /// The customer also asked a neighbor, asked about a place and answered as a Scout.
    private String everythingElse(JsonNode customer, JsonNode neighbor, String requestId) {
        String question = "plq_" + UUID.randomUUID();
        jdbc.update("INSERT INTO place_questions(id,user_id,text,place_name,status,latitude,longitude,created_at,expires_at)"
                + " VALUES(?,?,?,?,'unknown',47,-110,now(),now()+interval '1 hour')", question, userId(customer), "Question " + marker, marker);
        jdbc.update("INSERT INTO asks(id,user_id,text,ask_type,place_question_id,latitude,longitude,location_precision,created_at,updated_at)"
                + " VALUES(?,?,?,'place_question',?,47,-110,'coarse',now(),now())", "ask_" + UUID.randomUUID(), userId(customer), marker, question);
        String nbr = "nbr_" + UUID.randomUUID();
        String reply = "nrp_" + UUID.randomUUID();
        jdbc.update("INSERT INTO neighbor_asks VALUES(?,?,?,?,500,now())", nbr, requestId, userId(customer), userId(neighbor));
        jdbc.update("INSERT INTO neighbor_replies(id,ask_id,request_id,note,replied_at,accepted_at) VALUES(?,?,?,'I can help',now(),now())",
                reply, nbr, requestId);
        jdbc.update("INSERT INTO neighbor_preferences(user_id,adult_confirmed_at) VALUES(?,now())", userId(neighbor));
        jdbc.update("INSERT INTO neighbor_messages VALUES(?,?,'asker',?,now()),(?,?,'helper','See you soon',now())",
                "nmg_" + UUID.randomUUID(), reply, "Neighbor " + marker, "nmg_" + UUID.randomUUID(), reply);
        jdbc.update("INSERT INTO places(id,name,address,category,location) VALUES('plc_erasure','Erasure fixture','Test','barber',"
                + "ST_Point(-92,32,4326)::geography)");
        jdbc.update("INSERT INTO live_places(place_id,approved) VALUES('plc_erasure',true)");
        jdbc.update("INSERT INTO live_checks(id,requester,place_id,topic,started_at,expires_at)"
                + " VALUES('chk_erasure',?,'plc_erasure','line',now(),now()+interval '10 minutes')", userId(customer));
        jdbc.update("INSERT INTO scout_tasks(id,check_id,scout,invited_at) VALUES('tsk_erasure','chk_erasure',?,now())", userId(neighbor));
        return reply;
    }

    private List<String> tables() {
        return jdbc.queryForList("SELECT table_name FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE'"
                + " AND table_name NOT IN ('spatial_ref_sys','flyway_schema_history') ORDER BY 1", String.class);
    }
    private List<String> tablesWith(String words) {
        return tables().stream().filter(table -> jdbc.queryForObject("SELECT count(*) FROM " + table + " t WHERE t::text LIKE ?",
                Integer.class, "%" + words + "%") > 0).toList();
    }
    private List<String> rowsNaming(String value) {
        List<String> rows = new ArrayList<>();
        for (String table : tables())
            for (String row : jdbc.queryForList("SELECT t::text FROM " + table + " t WHERE t::text LIKE ? ORDER BY 1", String.class,
                    "%" + value + "%")) rows.add(table + row);
        return rows;
    }
    private void daysLater(JsonNode who, int days) {
        jdbc.update("UPDATE users SET deleted_at=deleted_at-make_interval(days => ?),erase_after=erase_after-make_interval(days => ?)"
                + " WHERE id=?", days, days, userId(who));
    }
    private boolean erased(JsonNode who) {
        return jdbc.queryForObject("SELECT erased_at IS NOT NULL FROM users WHERE id=?", Boolean.class, userId(who));
    }
    private int locked(JsonNode who) {
        return jdbc.queryForObject("SELECT count(*) FROM locked_history WHERE user_id=?", Integer.class, userId(who));
    }
    private void hold(JsonNode who) {
        jdbc.update("INSERT INTO account_holds(user_id,reference,placed_by) VALUES(?,'Case 1','owner')", userId(who));
    }
    private void signInHash(JsonNode who) {
        jdbc.update("INSERT INTO identities(id,user_id,provider,subject_hash) VALUES(?,?,'google',?)", "idn_" + UUID.randomUUID(),
                userId(who), "hash" + userId(who));
    }
    private int report(JsonNode who, String reference, String category) throws Exception {
        return post(who, "/v1/reports", "{\"subject\":\"interaction\",\"reference_id\":\"" + reference + "\",\"category\":\"" + category
                + "\"}").andReturn().getResponse().getStatus();
    }
    private void decide(JsonNode reporter, String outcome, String ago) {
        for (String id : jdbc.queryForList("SELECT id FROM safety_reports WHERE reporter=?", String.class, userId(reporter))) {
            jdbc.update("UPDATE safety_reports SET status=? WHERE id=?", outcome, id);
            jdbc.update("INSERT INTO audit_events(occurred_at,actor_id,actor_role,action,resource,resource_id)"
                    + " VALUES(now()-?::interval,'usr_owner','owner','report_resolved','safety_report',?)", ago, id);
        }
    }

    @Test void historyIsLockedAtOnceErasedOnDayThirtyAndNobodyElseIsTouched() throws Exception {
        var two = providers(2);
        var provider = two.getFirst();
        var customer = guest();
        var neighbor = guest();
        var bystander = guest();
        var untouched = visited(bystander, two.getLast(), "bystander", "other");
        var booking = visited(customer, provider, marker, "kept words");
        String reply = everythingElse(customer, neighbor, booking.requestId());
        signInHash(customer);
        var before = rowsNaming(untouched.requestId());
        assertThat(before).isNotEmpty();

        deleteAccount(customer).andExpect(status().isNoContent());

        assertThat(tablesWith(marker)).as("only the locked table holds the words").containsExactly("locked_history");
        for (String table : List.of("identities", "sessions", "account_settings", "request_idempotency"))
            assertThat(jdbc.queryForObject("SELECT count(*) FROM " + table + " WHERE user_id=?", Integer.class, userId(customer))).isZero();
        for (String path : List.of("/v1/providers/me/inbox", "/v1/requests/" + booking.requestId() + "/messages", "/v1/providers/me"))
            assertThat(read(provider, path).andReturn().getResponse().getContentAsString()).doesNotContain(marker);
        assertThat(json(read(provider, "/v1/requests/" + booking.requestId() + "/messages")).findValuesAsText("body"))
                .containsExactly("Message kept words");
        var thread = json(read(neighbor, "/v1/neighbors/replies/" + reply + "/messages").andExpect(status().isOk()));
        assertThat(thread.findValuesAsText("body")).containsExactly("See you soon");
        assertThat(thread.path("closed").asBoolean()).isTrue();

        daysLater(customer, 29);
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        assertThat(tablesWith(marker)).containsExactly("locked_history");

        daysLater(customer, 1);
        eraser.sweep();
        assertThat(erased(customer)).isTrue();
        assertThat(tablesWith(marker)).isEmpty();
        assertThat(locked(customer)).isZero();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM booking_messages WHERE request_id=?", Integer.class, booking.requestId())).isZero();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_constraints WHERE request_id=? AND latitude IS NULL AND longitude IS NULL"
                + " AND budget_cents IS NULL", Integer.class, booking.requestId())).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM live_checks WHERE id='chk_erasure' AND requester IS NULL", Integer.class)).isEqualTo(1);
        for (String table : List.of("asks", "place_questions", "consents"))
            assertThat(jdbc.queryForObject("SELECT count(*) FROM " + table + " WHERE user_id=?", Integer.class, userId(customer))).isZero();
        var inbox = json(read(provider, "/v1/providers/me/inbox").andExpect(status().isOk()));
        ContractSchemas.validate("ProviderInbox", inbox);
        assertThat(inbox.findValuesAsText("request_id")).contains(booking.requestId());
        assertThat(rowsNaming(untouched.requestId())).as("the bystander's booking").isEqualTo(before);

        var after = rowsNaming(userId(customer));
        eraser.sweep();
        assertThat(rowsNaming(userId(customer))).as("a second run changes nothing").isEqualTo(after);
    }

    @Test void aProviderWhoLeavesIsShownAsDeletedAccountAndTheirBusinessIsErased() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        jdbc.update("UPDATE provider_profiles SET business=jsonb_build_object('name',?::text),licence_ref=? WHERE user_id=?", marker, marker, userId(provider));
        var booking = visited(customer, provider, "customer words", marker);

        deleteAccount(provider).andExpect(status().isNoContent());

        assertThat(tablesWith(marker)).containsExactly("locked_history");
        var bookings = json(read(customer, "/v1/bookings?scope=all").andExpect(status().isOk()));
        ContractSchemas.validate("BookingList", bookings);
        assertThat(bookings.at("/items/0/offer/business/name").asText()).isEqualTo("Deleted account");
        assertThat(bookings.at("/items/0/request/text").asText()).isEqualTo("Request customer words");

        daysLater(provider, 30);
        eraser.sweep();
        assertThat(erased(provider)).isTrue();
        assertThat(tablesWith(marker)).isEmpty();
        assertThat(jdbc.queryForObject("SELECT text FROM requests WHERE id=?", String.class, booking.requestId())).isEqualTo("Request customer words");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM reputation_history WHERE provider_id=?", Integer.class, userId(provider))).isZero();
        ContractSchemas.validate("BookingList", json(read(customer, "/v1/bookings?scope=all").andExpect(status().isOk())));
    }

    @Test void aLegalHoldKeepsTheWholeAccountEvenWhenTheOtherPersonIsErased() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = visited(customer, provider, marker, "provider words");
        jdbc.update("UPDATE request_matches SET distance_m=111 WHERE request_id=?", booking.requestId());
        hold(customer);
        deleteAccount(customer).andExpect(status().isNoContent());
        deleteAccount(provider).andExpect(status().isNoContent());
        assertThat(jdbc.queryForObject("SELECT count(*) FROM locked_history WHERE user_id=? AND source='sessions'", Integer.class,
                userId(customer))).as("a held account also keeps what is erased at once").isPositive();
        int kept = locked(customer);

        daysLater(customer, 31);
        daysLater(provider, 31);
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        assertThat(erased(provider)).as("the shared booking is kept, so the provider is not finished").isFalse();
        assertThat(locked(customer)).isEqualTo(kept);
        assertThat(jdbc.queryForObject("SELECT count(*) FROM locked_history WHERE user_id=? AND source='booking_messages'", Integer.class,
                userId(provider))).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT distance_m FROM request_matches WHERE request_id=?", Integer.class, booking.requestId())).isEqualTo(111);

        jdbc.update("UPDATE account_holds SET released_at=now()-interval '6 days',released_by='owner' WHERE user_id=?", userId(customer));
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        jdbc.update("UPDATE account_holds SET released_at=now()-interval '8 days' WHERE user_id=?", userId(customer));
        eraser.sweep();
        assertThat(List.of(erased(customer), erased(provider))).containsOnly(true);
        assertThat(tablesWith(marker)).isEmpty();
    }

    @Test void deletionsLostInARestoreAreAppliedAgainOnceAndABadListChangesNothing(@TempDir Path folder, CapturedOutput output)
            throws Exception {
        var gone = guest();
        var stays = guest();
        String open = ask(gone);
        Path bad = Files.writeString(folder.resolve("bad"), userId(gone) + ",2026-12-01T00:00:00Z\nnot-an-id\n");
        assertThatThrownBy(() -> reapplied.apply(bad, 2, 0)).hasMessageContaining("Line 2").hasMessageNotContaining("not-an-id");
        assertThatThrownBy(() -> reapplied.apply(Files.createFile(folder.resolve("empty")), 0, 0)).hasMessageContaining("empty");

        var first = java.time.Instant.now().minus(Duration.ofDays(10)).truncatedTo(java.time.temporal.ChronoUnit.SECONDS);
        Path list = Files.writeString(folder.resolve("list"), userId(gone) + "," + first + "\r\nusr_not-in-this-backup," + first + "\n");
        hold(stays);
        assertThatThrownBy(() -> reapplied.apply(list, 1, 1)).hasMessageContaining("PLUG_REAPPLY_DELETIONS_COUNT");
        assertThatThrownBy(() -> reapplied.apply(list, 2, 0)).hasMessageContaining("PLUG_REAPPLY_DELETIONS_HOLDS");
        new TransactionTemplate(transactions).executeWithoutResult(change -> {
            jdbc.update("UPDATE users SET account_type='staff' WHERE id<>?", userId(gone));
            assertThatThrownBy(() -> reapplied.apply(list, 2, 1)).hasMessageContaining("more than half");
            change.setRollbackOnly();
        });
        assertThat(jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, userId(gone))).isEqualTo("active");

        assertThat(reapplied.apply(list, 2, 1)).isEqualTo(1);
        assertThat(jdbc.queryForObject("SELECT deleted_at=? AND erase_after=deleted_at+interval '30 days' FROM users WHERE id=?", Boolean.class,
                java.sql.Timestamp.from(first), userId(gone))).as("the 30 days count from the first deletion").isTrue();
        assertThat(jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, userId(gone))).isEqualTo("deleted");
        assertThat(requestStatus(open)).isEqualTo("canceled");
        assertThat(locked(gone)).isPositive();
        read(gone, "/v1/me").andExpect(status().isUnauthorized());
        read(stays, "/v1/me").andExpect(status().isOk());

        var after = rowsNaming(userId(gone));
        assertThat(reapplied.apply(list, 2, 1)).isZero();
        assertThat(rowsNaming(userId(gone))).isEqualTo(after);
        assertThat(output.getAll()).contains("deletions_reapplied listed=2 closed=1").doesNotContain(userId(gone));
    }

    @Test void aHoldOnAnActiveAccountStopsTheNeighborPurge() throws Exception {
        var asker = guest();
        var helper = guest();
        String request = seedRequest(userId(asker), "expired", START);
        jdbc.update("INSERT INTO neighbor_asks VALUES(?,?,?,?,500,now()-interval '31 days')", "nbr_" + UUID.randomUUID(), request,
                userId(asker), userId(helper));
        hold(helper);
        String left = "SELECT count(*) FROM neighbor_asks WHERE request_id=?";
        neighborAsks.purgeOld();
        assertThat(jdbc.queryForObject(left, Integer.class, request)).isEqualTo(1);
        jdbc.update("DELETE FROM account_holds WHERE user_id=?", userId(helper));
        deleteAccount(asker).andExpect(status().isNoContent());
        neighborAsks.purgeOld();
        assertThat(jdbc.queryForObject(left, Integer.class, request)).as("a deleted account's rows wait for its own erasure").isEqualTo(1);
        daysLater(asker, 30);
        eraser.sweep();
        assertThat(jdbc.queryForObject(left, Integer.class, request)).isZero();
    }

    @Test void theOtherPersonCanStillReportAndTheReportKeepsOnlyThatBooking() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var reported = visited(customer, provider, marker, "provider words");
        String unrelated = seedRequest(userId(customer), "expired", START);
        signInHash(customer);
        deleteAccount(customer).andExpect(status().isNoContent());

        assertThat(report(provider, reported.matchId(), "harassment")).isEqualTo(201);
        var block = json(read(provider, "/v1/me/blocks/" + reported.matchId()).andExpect(status().isOk()));
        assertThat(block.path("blocked").asBoolean()).isFalse();
        mvc.perform(org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put("/v1/me/blocks/" + reported.matchId())
                .header("Authorization", "Bearer " + provider.get("access_token").asText()).header("Idempotency-Key", UUID.randomUUID().toString())
                .contentType("application/json").content("{\"blocked\":true,\"revision\":1}")).andExpect(status().isOk());

        daysLater(customer, 31);
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        assertThat(jdbc.queryForList("SELECT DISTINCT request_id FROM locked_history WHERE user_id=? AND request_id IS NOT NULL", String.class,
                userId(customer))).containsExactly(reported.requestId());
        assertThat(jdbc.queryForObject("SELECT count(*) FROM requests WHERE id=?", Integer.class, unrelated)).isZero();
        assertThat(jdbc.queryForList("SELECT DISTINCT source FROM locked_history WHERE user_id=?", String.class, userId(customer)))
                .as("a report does not keep sign-in sessions").contains("identities", "requests").doesNotContain("sessions");
        String expiry = "SELECT expires_at IS NULL FROM retained_sign_ins WHERE user_id=?";
        assertThat(jdbc.queryForObject(expiry, Boolean.class, userId(customer))).as("kept until decided").isTrue();

        decide(provider, "substantiated", "29 days");
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        assertThat(jdbc.queryForObject("SELECT expires_at BETWEEN now()+interval '364 days' AND now()+interval '367 days'"
                + " FROM retained_sign_ins WHERE user_id=?", Boolean.class, userId(customer))).isTrue();

        decide(provider, "substantiated", "31 days");
        eraser.sweep();
        assertThat(erased(customer)).as("the latest decision counts, and it is 29 days old").isFalse();
    }

    @Test void aDismissedReportDropsTheSignInHashAndThirtyDaysLaterTheRecords() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = visited(customer, provider, marker, "provider words");
        signInHash(customer);
        assertThat(report(provider, booking.matchId(), "fraud")).isEqualTo(201);
        deleteAccount(customer).andExpect(status().isNoContent());
        String hashes = "SELECT count(*) FROM retained_sign_ins WHERE user_id=?";
        assertThat(jdbc.queryForObject(hashes, Integer.class, userId(customer))).isEqualTo(1);
        jdbc.update("INSERT INTO live_blocks VALUES(?,?)", userId(provider), userId(customer));

        daysLater(customer, 31);
        decide(provider, "dismissed", "31 days");
        eraser.sweep();
        assertThat(jdbc.queryForObject(hashes, Integer.class, userId(customer))).isZero();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM safety_reports WHERE reporter=?", Integer.class, userId(provider))).isZero();
        assertThat(erased(customer)).isTrue();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM live_blocks WHERE blocked=?", Integer.class, userId(customer))).isZero();
        assertThat(tablesWith(marker)).isEmpty();
    }

    @Test void aHoldBeingPlacedIsNeverLostToTheEraser() throws Exception {
        var customer = guest();
        seedRequest(userId(customer), "expired", START);
        deleteAccount(customer).andExpect(status().isNoContent());
        daysLater(customer, 31);
        var pool = Executors.newSingleThreadExecutor();
        try {
            new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
                hold(customer);
                try { pool.submit(eraser::sweep).get(20, TimeUnit.SECONDS); }
                catch (Exception failure) { throw new IllegalStateException(failure); }
                assertThat(locked(customer)).as("the account is locked by the hold, so the run leaves it").isPositive();
            });
        } finally { pool.shutdownNow(); }
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        assertThat(locked(customer)).isPositive();
    }

    /// Whichever comes first wins whole: the report keeps every record of its booking, or comes after a complete erase.
    @Test void aReportRacingTheEraserNeverLeavesAHalfErasedAccount() throws Exception {
        for (int round = 0; round < 5; round++) {
            var provider = providers(1).getFirst();
            var customer = guest();
            var booking = visited(customer, provider, marker, "provider words");
            deleteAccount(customer).andExpect(status().isNoContent());
            daysLater(customer, 31);
            var together = new CyclicBarrier(2);
            var pool = Executors.newFixedThreadPool(2);
            try {
                var filed = pool.submit(() -> { together.await(10, TimeUnit.SECONDS); return report(provider, booking.matchId(), "unsafe"); });
                var swept = pool.submit(() -> { together.await(10, TimeUnit.SECONDS); eraser.sweep(); return null; });
                assertThat(filed.get(20, TimeUnit.SECONDS)).isEqualTo(201);
                swept.get(20, TimeUnit.SECONDS);
            } finally { pool.shutdownNow(); }
            boolean kept = jdbc.queryForObject("SELECT count(*) FROM locked_history WHERE request_id=? AND source='requests'", Integer.class,
                    booking.requestId()) == 1;
            assertThat(erased(customer)).as("never half erased").isEqualTo(!kept);
        }
    }

    @Test void aSuspendedProviderWhoComesBackStartsSuspendedUntilTheOwnerReinstatesThem() throws Exception {
        for (int days : List.of(0, 30)) comesBackAndIsReinstated(days);
    }

    /// Day 0: the locked sign-in is still there, so the hourly run could suspend the person again. Day 30: it is erased.
    private void comesBackAndIsReinstated(int days) throws Exception {
        var provider = providers(1).getFirst();
        signInHash(provider);
        jdbc.update("UPDATE provider_profiles SET standing='suspended',accepting=false WHERE user_id=?", userId(provider));
        deleteAccount(provider).andExpect(status().isNoContent());
        daysLater(provider, days);
        eraser.sweep();
        assertThat(erased(provider)).isEqualTo(days == 30);

        var again = guest();
        jdbc.update("INSERT INTO identities(id,user_id,provider,subject_hash) VALUES(?,?,'google',?)", "idn_" + UUID.randomUUID(),
                userId(again), "hash" + userId(provider));
        String setup = "{\"skill_tags\":[\"barber\"],\"travel_radius_m\":4828,\"base_location\":" + location(LATITUDE)
                + ",\"availability\":[{\"days\":\"every_day\",\"from\":\"09:00\",\"to\":\"24:00\"}],\"time_zone\":\"America/Chicago\",\"accepting\":true}";
        var profile = json(post(again, "/v1/providers/skills", setup).andExpect(status().isOk()));
        assertThat(profile.path("standing").asText()).isEqualTo("suspended");
        assertThat(profile.path("accepting").asBoolean()).isFalse();
        assertThat(json(post(again, "/v1/providers/skills", setup).andExpect(status().isOk())).path("accepting").asBoolean()).isFalse();

        profiles.setStanding(new app.plug.security.PlugPrincipal("usr_owner", "ses_owner", java.util.Set.of(), true), userId(again), "active", "Reviewed");
        eraser.sweep();
        assertThat(json(post(again, "/v1/providers/skills", setup).andExpect(status().isOk())).path("accepting").asBoolean())
                .as("the hourly run does not undo a reinstatement").isTrue();
    }

    /// H1: what used to be destroyed at deletion is locked for the same 30 days.
    @Test void locationSessionsAndSettingsAreLockedForThirtyDaysToo() throws Exception {
        var provider = providers(1).getFirst();
        String user = userId(provider);
        jdbc.update("INSERT INTO account_settings VALUES(?,'privacy',1,'{}')", user);
        jdbc.update("INSERT INTO neighbor_preferences(user_id,adult_confirmed_at,area,area_updated_at) VALUES(?,now(),"
                + "ST_Point(-92,32,4326)::geography,now())", user);
        deleteAccount(provider).andExpect(status().isNoContent());
        assertThat(jdbc.queryForList("SELECT DISTINCT source FROM locked_history WHERE user_id=?", String.class, user))
                .contains("provider_location", "sessions", "neighbor_preferences", "account_settings");
        assertThat(jdbc.queryForObject("SELECT count(*) FROM locked_history WHERE user_id=? AND payload::text LIKE '%token_hash%'",
                Integer.class, user)).isZero();
        daysLater(provider, 30);
        eraser.sweep();
        assertThat(locked(provider)).isZero();
    }

    /// H2: a report decided long ago is still evidence for the 30 days after a deletion.
    @Test void anOldDecidedReportStaysUntilThirtyDaysAfterTheDeletion() throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = visited(customer, provider, marker, "provider words");
        assertThat(report(provider, booking.matchId(), "fraud")).isEqualTo(201);
        decide(provider, "substantiated", "31 days");
        deleteAccount(customer).andExpect(status().isNoContent());
        String reports = "SELECT count(*) FROM safety_reports WHERE reporter=?";
        eraser.sweep();
        assertThat(jdbc.queryForObject(reports, Integer.class, userId(provider))).isEqualTo(1);
        // The other person leaves later, so the report waits for the end of their 30 days too.
        deleteAccount(provider).andExpect(status().isNoContent());
        daysLater(customer, 30);
        eraser.sweep();
        assertThat(jdbc.queryForObject(reports, Integer.class, userId(provider))).isEqualTo(1);
        daysLater(provider, 30);
        eraser.sweep();
        assertThat(jdbc.queryForObject(reports, Integer.class, userId(provider))).isZero();
    }

    /// M3: a no-show files a report by itself, and nobody deciding it must not go unnoticed.
    @Test void anAccountKeptThirtyDaysTooLongIsLogged(CapturedOutput output) throws Exception {
        var provider = providers(1).getFirst();
        var customer = guest();
        var booking = visited(customer, provider, marker, "provider words");
        post(customer, "/v1/requests/" + booking.requestId() + "/outcome", "{\"response\":\"no_show\"}").andExpect(status().isOk());
        deleteAccount(customer).andExpect(status().isNoContent());
        daysLater(customer, 61);
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        eraser.sweep();
        assertThat(output.getAll()).contains("account_kept_past_30_days count=1").doesNotContain("account_erase_overdue");
    }

    /// L1: a hold being placed on the other person of a booking wins over the eraser.
    @Test void aHoldBeingPlacedOnTheOtherPersonKeepsTheBooking() throws Exception {
        var other = providers(1).getFirst();
        var customer = guest();
        String request = visited(customer, other, marker, "provider words").requestId();
        deleteAccount(customer).andExpect(status().isNoContent());
        daysLater(customer, 31);
        var pool = Executors.newSingleThreadExecutor();
        try {
            new TransactionTemplate(transactions).executeWithoutResult(ignored -> {
                jdbc.queryForList("SELECT id FROM users WHERE id=? FOR UPDATE", userId(other));
                hold(other);
                try { pool.submit(eraser::sweep).get(20, TimeUnit.SECONDS); }
                catch (Exception failure) { throw new IllegalStateException(failure); }
            });
        } finally { pool.shutdownNow(); }
        eraser.sweep();
        assertThat(erased(customer)).isFalse();
        assertThat(jdbc.queryForObject("SELECT count(*) FROM locked_history WHERE request_id=? AND source='requests'", Integer.class,
                request)).isEqualTo(1);
    }

    /// L5 and L6: twenty guests that always fail, and a step that always fails, stop nobody else.
    @Test void oneFailureNeverStopsTheRest(CapturedOutput output) throws Exception {
        var due = guest();
        var idle = guest();
        deleteAccount(due).andExpect(status().isNoContent());
        daysLater(due, 30);
        jdbc.update("UPDATE users SET account_type='guest',created_at='2000-01-01' WHERE id=?", userId(idle));
        jdbc.update("DELETE FROM sessions WHERE user_id=?", userId(idle));
        jdbc.update("INSERT INTO users(id,account_type,created_at) SELECT 'usr_stuck'||n,'guest','1999-01-01' FROM generate_series(1,20) n");
        jdbc.execute("CREATE FUNCTION test_stuck() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''stuck''; END'");
        try {
            jdbc.execute("CREATE TRIGGER test_stuck BEFORE UPDATE OF status ON users FOR EACH ROW WHEN (OLD.id LIKE 'usr_stuck%')"
                    + " EXECUTE FUNCTION test_stuck()");
            jdbc.execute("CREATE TRIGGER test_stuck BEFORE DELETE ON safety_reports FOR EACH STATEMENT EXECUTE FUNCTION test_stuck()");
            eraser.sweep();
            eraser.sweep();
        } finally {
            jdbc.execute("DROP FUNCTION test_stuck() CASCADE");
            jdbc.update("DELETE FROM users WHERE id LIKE 'usr_stuck%'");
        }
        assertThat(output.getAll()).contains("account_erase_step_failed step=reports");
        assertThat(erased(due)).isTrue();
        assertThat(jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, userId(idle))).isEqualTo("deleted");
    }

    @Test void aGuestWhoCannotReturnIsRetiredAndALiveGuestIsNot() throws Exception {
        var gone = guest();
        var live = guest();
        for (var guest : List.of(gone, live)) jdbc.update("UPDATE users SET account_type='guest' WHERE id=?", userId(guest));
        String request = seedRequest(userId(gone), "expired", START.minus(Duration.ofDays(200)));
        jdbc.update("UPDATE requests SET text=? WHERE id=?", marker, request);
        jdbc.update("UPDATE users SET created_at='2000-01-01' WHERE id=?", userId(gone));
        jdbc.update("UPDATE sessions SET access_expires_at=now()-interval '1 minute',refresh_expires_at=now()-interval '1 minute' WHERE user_id=?",
                userId(gone));
        eraser.sweep();
        assertThat(jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, userId(gone))).isEqualTo("deleted");
        assertThat(jdbc.queryForObject("SELECT status FROM users WHERE id=?", String.class, userId(live))).isEqualTo("active");
        assertThat(tablesWith(marker)).containsExactly("locked_history");
        daysLater(gone, 30);
        eraser.sweep();
        assertThat(erased(gone)).isTrue();
        assertThat(tablesWith(marker)).isEmpty();
    }
}
