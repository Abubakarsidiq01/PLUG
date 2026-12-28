package app.plug.request;

import app.plug.request.MatchService;
import app.plug.request.RequestClock;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.JsonNode;
import java.sql.SQLException;
import java.sql.Statement;
import java.sql.Timestamp;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

/// P3.S15, owner decision 2026-11-23: the best 6 at t0, 4 more at t+120s and 4 more at t+240s while
/// the request has fewer than 2 live offers (manual v4 SupplierMatcher), no new wave from t+300s,
/// at most 14 contacts per request, and every contact keeps a full 5-minute reply window.
@Tag("database")
@SpringBootTest(properties = {"plug.requests-v2.enabled=true", "plug.requests-v2.worker-enabled=false",
        "plug.provider-inbox.enabled=true", "plug.identity.pepper=phase2-testing-pepper-not-used-in-production"})
@ActiveProfiles("db")
@AutoConfigureMockMvc
@Import(FanOutPolicyTest.TimeConfiguration.class)
class FanOutPolicyTest extends FanOutSupport {
    static final Instant START = ReservationTest.START;
    static final ReservationTest.MutableClock CLOCK = new ReservationTest.MutableClock();

    @TestConfiguration static class TimeConfiguration {
        @Bean @Primary RequestClock mutableRequestClock() { return new RequestClock(CLOCK); }
    }

    @BeforeEach void resetClock() { CLOCK.now = START; }

    @Test void spatialPrefilterKeepsTheExactProviderRadius() throws Exception {
        var profiles = providers(3);
        // About 79, 79 and 81 km away. Only the first can travel far enough.
        for (int i = 0; i < profiles.size(); i++) {
            jdbc.update("UPDATE provider_profiles SET base_location=ST_Point(?,?,4326)::geography,"
                    + " travel_radius_m=? WHERE user_id=?", LONGITUDE, LATITUDE + (i == 2 ? 0.73 : 0.71),
                    i == 1 ? 500 : 80000, userId(profiles.get(i)));
        }
        assertThat(contacted(routed(guest()))).containsExactly(userId(profiles.get(0)));
    }


    @Test void aProviderOnOldTermsIsMatchedOnlyAfterAcceptingTheCurrentOnes() throws Exception {
        var provider = providers(1).getFirst();
        jdbc.update("UPDATE consents SET version='2026-09-01' WHERE user_id=?", userId(provider));
        assertThat(contacted(routed(guest()))).isEmpty();
        post(provider, "/v1/me/consent", "{\"version\":\"2026-12-28\"}").andExpect(status().isOk());
        assertThat(contacted(routed(guest()))).containsExactly(userId(provider));
    }

    @Test void routingRunsWhileOtherJobsAreBusy(@org.springframework.beans.factory.annotation.Autowired
            org.springframework.scheduling.TaskScheduler scheduler) throws Exception {
        var providers = providers(3);
        var id = ask(guest());
        var busy = new java.util.concurrent.CountDownLatch(4);
        var release = new java.util.concurrent.CountDownLatch(1);
        try {
            for (int i = 0; i < 4; i++) {
                scheduler.schedule(() -> {
                    busy.countDown();
                    try { release.await(15, TimeUnit.SECONDS); }
                    catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); }
                }, Instant.now());
            }
            assertThat(busy.await(5, TimeUnit.SECONDS)).isTrue();
            scheduler.schedule(service::workOnce, Instant.now()).get(5, TimeUnit.SECONDS);
            assertThat(contacted(id)).containsExactlyInAnyOrderElementsOf(providers.stream().map(FanOutSupport::userId).toList());
        } finally {
            release.countDown();
        }
    }

    @Test void twoWorkersRouteOneRequestWithoutDuplicateMatches() throws Exception {
        var providers = providers(3);
        var id = ask(guest());
        var ready = new CyclicBarrier(2);
        try (var pool = Executors.newFixedThreadPool(2)) {
            var tasks = new java.util.ArrayList<java.util.concurrent.Future<Void>>();
            for (int i = 0; i < 2; i++) {
                tasks.add(pool.submit(() -> {
                    ready.await(5, TimeUnit.SECONDS);
                    service.workOnce();
                    return null;
                }));
            }
            for (var task : tasks) task.get(10, TimeUnit.SECONDS);
        }
        assertThat(contacted(id)).containsExactlyInAnyOrderElementsOf(providers.stream().map(FanOutSupport::userId).toList());
    }

    @Test
    @org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable(named = "PLUG_SCHEDULE_BENCH", matches = "YES")
    void schedulingBenchmark(@org.springframework.beans.factory.annotation.Autowired
            org.springframework.scheduling.TaskScheduler scheduler) throws Exception {
        var owner = userId(guest());
        for (int size : List.of(100, 1000, 10000)) {
            jdbc.update("INSERT INTO requests(id,user_id,text,status,created_at,updated_at,expires_at)"
                    + " SELECT 'req_bench'||n,?,'Barber','submitted',?,?,? FROM generate_series(1,?) n",
                    owner, Timestamp.from(START.minusSeconds(30)), Timestamp.from(START.minusSeconds(30)),
                    Timestamp.from(START.plusSeconds(3600)), size);
            jdbc.update("INSERT INTO request_constraints(request_id,category,service_name,skill_tags,licence_required,"
                    + "budget_cents,currency,max_distance_m,latitude,longitude,precision)"
                    + " SELECT id,'barber','Haircut',ARRAY['barber'],false,3500,'USD',4828,47,-110,'coarse'"
                    + " FROM requests WHERE user_id=?", owner);
            for (String job : List.of("sms", "feed", "reputation")) {
                var started = new java.util.concurrent.CountDownLatch(1);
                var slow = scheduler.schedule(() -> {
                    started.countDown();
                    try { Thread.sleep(500); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
                }, Instant.now());
                assertThat(started.await(5, TimeUnit.SECONDS)).isTrue();
                long start = System.nanoTime();
                scheduler.schedule(() -> {
                    long tick = System.nanoTime();
                    service.workOnce();
                    System.out.printf("BENCH %d %s lag=%d route20=%d oldest=%d%n", size, job,
                            (tick - start) / 1000000, (System.nanoTime() - tick) / 1000000,
                            jdbc.queryForObject("SELECT extract(epoch FROM ? - min(created_at)) FROM requests"
                                    + " WHERE user_id=? AND status='submitted'", Integer.class, Timestamp.from(START), owner));
                }, Instant.now()).get(20, TimeUnit.SECONDS);
                slow.get();
            }
            assertThat(jdbc.queryForObject("SELECT count(*) FROM requests WHERE user_id=? AND status='expired' AND worker_checked_at IS NOT NULL",
                    Integer.class, owner)).isEqualTo(60);
            jdbc.update("DELETE FROM requests WHERE user_id=?", owner);
        }
    }

    /// One worker pass at t0 + seconds.
    void at(int seconds) {
        CLOCK.now = START.plusSeconds(seconds);
        service.workOnce();
    }
    /// Asked at t0 and worked to awaiting_responses: wave 1 has run.
    String routed(JsonNode asker) throws Exception {
        String id = ask(asker);
        at(0);
        at(0);
        at(0);
        return id;
    }
    void declineAll(String requestId, int seconds) {
        Timestamp at = Timestamp.from(START.plusSeconds(seconds));
        jdbc.update("UPDATE request_matches SET replied_at=?,declined_at=? WHERE request_id=? AND replied_at IS NULL", at, at, requestId);
    }
    void offer(JsonNode provider, String requestId) throws Exception {
        post(provider, "/v1/requests/" + requestId + "/offers", "{\"price_cents\":3000,\"currency\":\"USD\",\"available_at\":\""
                + START.plus(Duration.ofMinutes(20)) + "\"}").andExpect(status().isCreated());
    }

    // Count prepared statements for matching only, without global logging or fixture noise.
    private class CountingJdbc extends JdbcTemplate {
        int statements;
        CountingJdbc() { super(jdbc.getDataSource()); }
        @Override protected void applyStatementSettings(Statement statement) throws SQLException {
            super.applyStatementSettings(statement);
            statements++;
        }
    }

    private void seedDenseProviders(int size) {
        // Separate providers by about four metres, all within the travel radius.
        jdbc.update("INSERT INTO users(id,account_type) SELECT 'usr_density-' || n,'guest' FROM generate_series(0,?) n", size);
        jdbc.update("INSERT INTO consents(user_id,version) SELECT 'usr_density-' || n,'2026-12-28' FROM generate_series(1,?) n", size);
        jdbc.update("""
                INSERT INTO provider_profiles(user_id,travel_radius_m,base_location,location_precision,time_zone,created_at,updated_at)
                SELECT 'usr_density-' || n,4828,ST_SetSRID(ST_MakePoint(?,? + n * 0.000036),4326)::geography,
                       'coarse','America/Chicago',now(),now() FROM generate_series(1,?) n
                """, LONGITUDE, LATITUDE, size);
        jdbc.update("INSERT INTO provider_skills SELECT 'usr_density-' || n,'barber' FROM generate_series(1,?) n", size);
        jdbc.update("""
                INSERT INTO provider_availability(user_id,days,from_minute,to_minute,position)
                SELECT 'usr_density-' || n,'every_day',0,1440,0 FROM generate_series(1,?) n
                """, size);
    }

    @Test
    @Transactional
    void cappedRecipientsAreRecordedTogetherAndTheExactHourBoundaryIsExcluded() {
        seedDenseProviders(100);
        for (int n = 0; n < 4; n++) {
            String prior = seedRequest("usr_density-0", "expired", START.minusSeconds(3700));
            jdbc.update("""
                    INSERT INTO request_matches(request_id,provider_id,distance_m,rank_score,notified_at)
                    SELECT ?, 'usr_density-' || i,500,50,? FROM generate_series(1,94) i
                    """, prior, Timestamp.from(START.minusSeconds(60)));
            seedMatch(prior, "usr_density-95", START.minusSeconds(3600));
        }
        String id = seedRequest("usr_density-0", "submitted", START);
        var counted = new CountingJdbc();
        assertThat(new MatchService(counted, CLOCK, true, "2026-12-28").notify(service.read(id))).isEqualTo(6);
        assertThat(contacted(id)).containsExactly("usr_density-95", "usr_density-96", "usr_density-97",
                "usr_density-98", "usr_density-99", "usr_density-100");
        assertThat(jdbc.queryForObject("""
                SELECT count(*) FROM request_match_skips WHERE request_id=? AND reason='capped'
                AND channel='app' AND wave=1 AND recipient_id IN (SELECT 'usr_density-' || i FROM generate_series(1,94) i)
                """, Integer.class, id)).isEqualTo(94);
        assertThat(counted.statements).isEqualTo(20);
    }

    @Test
    @Transactional
    void availabilityStaysPairedByProviderAndWindow() {
        seedDenseProviders(4);
        // Thursday 15:00 Chicago. Provider 1 has no overlapping weekday window, 2 has no hours,
        // and provider 3 is available only in the second window.
        jdbc.update("DELETE FROM provider_availability WHERE user_id IN ('usr_density-1','usr_density-2','usr_density-3')");
        jdbc.update("""
                INSERT INTO provider_availability(user_id,days,from_minute,to_minute,position) VALUES
                ('usr_density-1','weekends',0,1440,1), ('usr_density-1','weekdays',0,60,0),
                ('usr_density-3','weekdays',900,1020,1), ('usr_density-3','weekends',0,60,0)
                """);
        String id = seedRequest("usr_density-0", "submitted", START);
        new MatchService(jdbc, CLOCK, true, "2026-12-28").notify(service.read(id));
        assertThat(contacted(id)).containsExactly("usr_density-3", "usr_density-4");
    }

    @ParameterizedTest
    @ValueSource(ints = {10, 100, 500, 1000})
    @Transactional
    void matchingStatementBudget(int size) {
        seedDenseProviders(size);
        String id = seedRequest("usr_density-0", "submitted", START);
        var request = service.read(id);
        var counted = new CountingJdbc();
        var matcher = new MatchService(counted, CLOCK, true, "2026-12-28");
        boolean benchmark = "YES".equals(System.getenv("PLUG_MATCH_BENCHMARK"));
        for (int trial = 0; trial < (benchmark ? 6 : 1); trial++) {
            counted.statements = 0;
            long start = System.nanoTime();
            int sent = matcher.notify(request);
            if (benchmark) System.out.printf("MATCH_SAMPLE %d %d %d %d%n", size, trial, counted.statements, System.nanoTime() - start);
            assertThat(sent).isEqualTo(6);
            assertThat(contacted(id)).containsExactly("usr_density-1", "usr_density-2", "usr_density-3",
                    "usr_density-4", "usr_density-5", "usr_density-6");
            assertThat(counted.statements).isEqualTo(19);
            if (benchmark) jdbc.update("DELETE FROM request_matches WHERE request_id=?", id);
        }
    }

    @Test void theFirstWaveContactsOnlyTheBestSix() throws Exception {
        assertThat(MatchService.INITIAL_FANOUT).isEqualTo(6);
        var providers = providers(8);
        String id = routed(guest());
        assertThat(contacted(id)).containsExactlyElementsOf(ids(providers).subList(0, 6));
        assertThat(contactedInWave(id, 1)).hasSize(6);
        assertThat(notifiedAt(id, 1)).containsOnly(START);
        assertThat(requestStatus(id)).isEqualTo("awaiting_responses");
    }

    @Test void withoutOffersFourMoreAtTwoMinutesAndFourAtFourThenNoneAndNeverMoreThanFourteen() throws Exception {
        assertThat(MatchService.ABSOLUTE_CAP).isEqualTo(14);
        var providers = providers(18);
        String id = routed(guest());
        at(119);
        assertThat(contacted(id)).hasSize(6);
        at(120);
        assertThat(contactedInWave(id, 2)).containsExactlyElementsOf(ids(providers).subList(6, 10));
        assertThat(notifiedAt(id, 2)).containsOnly(START.plusSeconds(120));
        at(121);
        at(239);
        assertThat(contacted(id)).hasSize(10);
        at(240);
        assertThat(contactedInWave(id, 3)).containsExactlyElementsOf(ids(providers).subList(10, 14));
        assertThat(notifiedAt(id, 3)).containsOnly(START.plusSeconds(240));
        for (int seconds : new int[] {241, 299, 300, 360, 600}) at(seconds);
        assertThat(contacted(id)).containsExactlyElementsOf(ids(providers).subList(0, 14));
    }

    @Test void noNewWaveStartsAtOrAfterFiveMinutes() throws Exception {
        providers(18);
        String id = routed(guest());
        // The worker was away for both expansion slots: nothing is caught up late.
        at(300);
        at(420);
        assertThat(contacted(id)).hasSize(6);
    }

    @Test void eachContactKeepsAFullFiveMinuteReplyWindowEvenPastTheStop() throws Exception {
        providers(14);
        String id = routed(guest());
        at(120);
        at(240);
        var rows = jdbc.queryForList("SELECT provider_id,match_id,notified_at FROM request_matches WHERE request_id=?", id);
        assertThat(rows).hasSize(14);
        for (var row : rows) {
            var item = service.inboxItem((String) row.get("provider_id"), (String) row.get("match_id"));
            assertThat(item.respondBy()).isEqualTo(((Timestamp) row.get("notified_at")).toInstant().plus(Duration.ofMinutes(5)));
        }
        // A wave-three contact is still open at t+500s, after the t+300s stop, until t+540s.
        String late = contactedInWave(id, 3).getFirst();
        String matchId = jdbc.queryForObject("SELECT match_id FROM request_matches WHERE request_id=? AND provider_id=?",
                String.class, id, late);
        CLOCK.now = START.plusSeconds(500);
        var item = service.inboxItem(late, matchId);
        assertThat(item.status()).isEqualTo("open");
        assertThat(item.respondBy()).isEqualTo(START.plusSeconds(540));
    }

    @Test void twoLiveOffersStopTheExpansionAndOneDoesNot() throws Exception {
        var providers = providers(18);
        JsonNode asker = guest();
        String single = routed(asker);
        String enough = routed(asker);
        offer(providers.get(0), single);
        offer(providers.get(0), enough);
        offer(providers.get(1), enough);
        at(1);
        assertThat(requestStatus(single)).isEqualTo("ranked");
        assertThat(requestStatus(enough)).isEqualTo("ranked");
        at(120);
        at(240);
        assertThat(contacted(single)).hasSize(14);
        assertThat(contacted(enough)).containsExactlyElementsOf(ids(providers).subList(0, 6));
    }

    @Test void concurrentRequestsShareTheLastHourlySlot() throws Exception {
        String provider = userId(providers(1).getFirst());
        String owner = userId(guest());
        for (int n = 0; n < 3; n++) {
            seedMatch(seedRequest(owner, "expired", START.minusSeconds(3700)), provider, START.minusSeconds(60));
        }
        var first = service.read(seedRequest(owner, "submitted", START));
        var second = service.read(seedRequest(owner, "submitted", START));
        var ready = new CyclicBarrier(2);
        var matcher = new MatchService(jdbc, CLOCK, true, "2026-12-28");
        var transaction = new TransactionTemplate(transactions);
        try (var pool = Executors.newFixedThreadPool(2)) {
            var results = List.of(first, second).stream().map(request -> pool.submit(() -> {
                ready.await(5, TimeUnit.SECONDS);
                return transaction.execute(ignored -> matcher.notify(request));
            })).toList();
            assertThat(List.of(results.getFirst().get(), results.getLast().get())).containsExactlyInAnyOrder(0, 1);
        }
        assertThat(jdbc.queryForObject("SELECT count(*) FROM request_matches WHERE provider_id=?", Integer.class, provider))
                .isEqualTo(4);
    }

    @Test void anHourlyCappedProviderIsSkippedAndTheNextBestIsContactedInEveryWave() throws Exception {
        var providers = providers(8);
        JsonNode asker = guest();
        String best = userId(providers.get(0));
        for (int n = 0; n < MatchService.NOTIFICATIONS_PER_HOUR; n++) {
            seedMatch(seedRequest(userId(asker), "expired", START.minus(Duration.ofMinutes(20))), best, START.minus(Duration.ofMinutes(10)));
        }
        String id = routed(asker);
        assertThat(contacted(id)).containsExactlyElementsOf(ids(providers).subList(1, 7));
        at(120);
        assertThat(contacted(id)).containsExactlyElementsOf(ids(providers).subList(1, 8)).doesNotContain(best);
    }

    @Test void suspendedAndNotAcceptingProvidersAreNeverContactedInAnyWave() throws Exception {
        var providers = providers(16);
        jdbc.update("UPDATE provider_profiles SET standing='suspended',accepting=false WHERE user_id=?", userId(providers.get(0)));
        jdbc.update("UPDATE provider_profiles SET accepting=false WHERE user_id=?", userId(providers.get(1)));
        String id = routed(guest());
        at(120);
        at(240);
        assertThat(contacted(id)).containsExactlyElementsOf(ids(providers).subList(2, 16));
    }

    @Test void everyContactOnTheRequestCountsTowardTheCombinedCeiling() throws Exception {
        // SMS outreach is not built yet (P3.S4's SMS fan-out waits for funding). Six more contact
        // rows on the request stand in for contacts already made: the next wave fills only to 14.
        var providers = providers(18);
        String id = routed(guest());
        for (int n = 12; n < 18; n++) seedMatch(id, userId(providers.get(n)), START);
        at(120);
        assertThat(contactedInWave(id, 2)).containsExactlyElementsOf(ids(providers).subList(6, 8));
        at(240);
        assertThat(contacted(id)).hasSize(14);
        assertThat(contactedInWave(id, 3)).isEmpty();
    }

    @Test void everyoneDecliningEarlyStillGetsTheLaterWavesThenAnHonestNoResult() throws Exception {
        providers(14);
        String id = routed(guest());
        declineAll(id, 60);
        at(60);
        assertThat(requestStatus(id)).isEqualTo("awaiting_responses");
        at(120);
        assertThat(contacted(id)).hasSize(10);
        declineAll(id, 150);
        at(150);
        assertThat(requestStatus(id)).isEqualTo("awaiting_responses");
        at(240);
        declineAll(id, 250);
        at(250);
        assertThat(requestStatus(id)).isEqualTo("expired");
        assertThat(jdbc.queryForObject("SELECT no_result_reason FROM requests WHERE id=?", String.class, id)).isEqualTo("no_offers");
    }

    @Test void withNoOneLeftToContactTheRequestEndsAtTheFiveMinuteStop() throws Exception {
        providers(6);
        String id = routed(guest());
        declineAll(id, 30);
        at(30);
        at(120);
        at(240);
        at(299);
        assertThat(requestStatus(id)).isEqualTo("awaiting_responses");
        at(300);
        assertThat(requestStatus(id)).isEqualTo("expired");
        assertThat(contacted(id)).hasSize(6);
    }

    @Test void aBlockedRequestNeverFansOut() throws Exception {
        providers(6);
        JsonNode asker = guest();
        String id = seedRequest(userId(asker), "blocked", START);
        for (int seconds : new int[] {0, 120, 240}) at(seconds);
        assertThat(contacted(id)).isEmpty();
        assertThat(List.of(requestStatus(id))).containsExactly("blocked");
    }
}
