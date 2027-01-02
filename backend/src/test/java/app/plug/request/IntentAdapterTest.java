package app.plug.request;

import app.plug.livecheck.LiveCheckPolicy;
import app.plug.livecheck.LivePlaceReader;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import app.plug.foundation.ApiException;
import app.plug.request.RequestPayloads.Create;
import app.plug.request.RequestPayloads.Location;
import com.fasterxml.jackson.core.StreamReadFeature;
import com.fasterxml.jackson.databind.DeserializationFeature;
import com.fasterxml.jackson.databind.MapperFeature;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.PropertyNamingStrategies;
import com.fasterxml.jackson.databind.json.JsonMapper;
import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.Test;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;

class IntentAdapterTest {
    static final Instant NOW = Instant.parse("2026-10-01T20:00:00Z");
    static final Clock CLOCK = Clock.fixed(NOW, ZoneOffset.UTC);
    static final ObjectMapper JSON = JsonMapper.builder().findAndAddModules()
            .propertyNamingStrategy(PropertyNamingStrategies.SNAKE_CASE)
            .enable(DeserializationFeature.FAIL_ON_UNKNOWN_PROPERTIES, DeserializationFeature.FAIL_ON_TRAILING_TOKENS)
            .enable(StreamReadFeature.STRICT_DUPLICATE_DETECTION)
            .disable(DeserializationFeature.ACCEPT_FLOAT_AS_INT).disable(MapperFeature.ALLOW_COERCION_OF_SCALARS).build();
    static final Location HERE = new Location(32.52849,-92.71441,"coarse");
    static final IntentAdapter.Provider NONE = (text, now, zone, deadline) -> null;
    static IntentAdapter adapter(IntentAdapter.Provider provider) { return new IntentAdapter(JSON, CLOCK, provider); }
    Create input(String text) { return input(text, null); }
    Create input(String text, String zone) { return new Create(text,null,null,null,null,null,HERE,zone); }
    RequestPayloads.Constraints extract(IntentAdapter adapter, String text) { return adapter.extract(input(text)).constraints(); }
    IntentAdapter.Result ask(IntentAdapter adapter, String text) { return adapter.classify(text, HERE, "America/Chicago"); }

    @Test void breakerSkipsModelFor60sAfterThreeFailuresThenResetsOnSuccess() throws Exception {
        var calls = new java.util.concurrent.atomic.AtomicInteger();
        var failing = new java.util.concurrent.atomic.AtomicBoolean(true);
        var now = new java.util.concurrent.atomic.AtomicReference<>(NOW);
        Clock moving = new Clock() {
            @Override public java.time.ZoneId getZone() { return ZoneOffset.UTC; }
            @Override public Clock withZone(java.time.ZoneId zone) { return this; }
            @Override public Instant instant() { return now.get(); }
        };
        IntentAdapter.Provider provider = (text, at, zone, deadline) -> {
            calls.incrementAndGet();
            if (failing.get()) throw new java.util.concurrent.TimeoutException();
            return "{\"ask_type\":\"unclear\",\"skill_tags\":[],\"place_name\":null,\"budget_cents\":null,"
                    + "\"needed_by\":null,\"max_distance_m\":null,\"service_label\":null,\"restricted\":false}";
        };
        try (var adapter = new IntentAdapter(JSON, moving, provider)) {
            for (int i = 0; i < 3; i++) ask(adapter, "Something nearby");
            assertThat(calls.get()).isEqualTo(3);
            ask(adapter, "Something nearby");
            now.set(NOW.plusSeconds(59));
            ask(adapter, "Something nearby");
            assertThat(calls.get()).as("skipped while open").isEqualTo(3);
            now.set(NOW.plusSeconds(61));
            failing.set(false);
            ask(adapter, "Something nearby");
            assertThat(calls.get()).as("model called again after 60s").isEqualTo(4);
            failing.set(true);
            ask(adapter, "Something nearby");
            ask(adapter, "Something nearby");
            assertThat(calls.get()).as("success reset the failure count").isEqualTo(6);
        }
    }

    @Test void anUnusableAnswerHoldsTheAskBackAndAnOutageUsesTheRules() throws Exception {
        List<String> invalid = List.of("invalid JSON", "null", "{}", "{\"ask_type\":\"guess\"}",
                "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"reasoning\":\"private model reasoning\"}",
                "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"budget_cents\":0}",
                "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"budget_cents\":3500.5}",
                "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"max_distance_m\":50001}",
                "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"needed_by\":\"2026-10-01T19:00:00Z\"}",
                "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"needed_by\":\"2027-10-01T19:00:00Z\"}",
                "{\"ask_type\":\"service_request\",\"ask_type\":\"place_question\"}",
                "{\"ask_type\":\"service_request\"} {}", "x".repeat(8193), "",
                "{\"ask_type\":\"service_request\",\"restricted\":true,\"service_label\":\"cut o");
        for (String raw : invalid) {
            try (var adapter = adapter((text,now,zone,deadline)->raw)) {
                for (int i = 0; i < 4; i++) assertHeldBack(() -> extract(adapter, "Barber under $35 in 30 minutes"));
                assertThat(adapter.proposedSkills("I cut hair")).as(raw).isEmpty();
            }
        }
        try (var adapter = adapter((text,now,zone,deadline)->{throw new java.util.concurrent.TimeoutException();})) {
            var result = ask(adapter, "Something nearby");
            assertThat(result.askType()).isEqualTo(IntentAdapter.AskType.UNCLEAR);
            assertThat(result.clarificationField()).isEqualTo("ask");
            assertThat(result.clarificationOptions()).extracting(RequestPayloads.Option::value).contains("place_question", "barber");
        }
    }
    @Test void oneFieldTakesBothKindsOfAsk() {
        try (var adapter = adapter(NONE)) {
            var braids = ask(adapter, "Someone to do knotless braids, $120 max, Saturday morning");
            assertThat(braids.askType()).isEqualTo(IntentAdapter.AskType.SERVICE_REQUEST);
            assertThat(braids.constraints().skillTags()).containsExactly("braids");
            assertThat(braids.constraints().budgetCents()).isEqualTo(12000);
            var line = ask(adapter, "How long is the line at Walmart on Ben White?");
            assertThat(line.askType()).isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
            assertThat(line.placeName()).isEqualTo("Walmart on Ben White");
            assertThat(ask(adapter, "Is the DPS office busy right now?").askType()).isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
            // A status question about a business is still a place question, not a booking.
            assertThat(ask(adapter, "Is the barbershop on Main busy right now?").askType()).isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
            assertThat(ask(adapter, "Something").askType()).isEqualTo(IntentAdapter.AskType.UNCLEAR);
        }
    }
    @Test void placeQuestionsKeepTheRequestedTopic() {
        try (var adapter = adapter(NONE)) {
            var custom = ask(adapter, "At Campus Gym: Is the elevator working?");
            assertThat(custom.askType()).isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
            assertThat(custom.placeName()).isEqualTo("Campus Gym");
            for (String question : List.of("Is parking easy at Campus Gym right now?", "Parking spots at Campus Gym", "Is there parking at Campus Gym?",
                    "Are there any open parking spaces near Campus Gym?")) {
                assertThat(ask(adapter, question).askType()).isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
                assertThat(LivePlaceReader.prompt(question)).contains(
                        new LivePlaceReader.Prompt(LiveCheckPolicy.Topic.parking, "campus gym"));
            }
            assertThat(LivePlaceReader.prompt("Is Campus Gym closed?").orElseThrow().topic()).isEqualTo(LiveCheckPolicy.Topic.open);
            assertThat(LivePlaceReader.prompt("How crowded is Campus Gym?").orElseThrow().topic()).isEqualTo(LiveCheckPolicy.Topic.busy);
            assertThat(LivePlaceReader.prompt("Queue at Campus Gym").orElseThrow().topic()).isEqualTo(LiveCheckPolicy.Topic.line);
            assertThat(LivePlaceReader.prompt("I need a parking lot cleaned")).isEmpty();
        }
    }

    @Test void allFourIosPlacePromptsKeepThePlaceNameWhenTheModelIsUnavailable() {
        try (var adapter = adapter(NONE)) {
            for (String prompt : List.of("How busy is %s right now?", "How long is the line at %s right now?",
                    "Is it open right now at %s?", "Is parking easy at %s right now?")) {
                var result = ask(adapter, prompt.formatted("Market Square on Main"));
                assertThat(result.askType()).as(prompt).isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
                assertThat(result.placeName()).isEqualTo("Market Square on Main");
            }
        }
    }

    @Test void modelMustSupplyEverySchemaFieldAndAtMostFiveTags() throws Exception {
        String valid = "{\"ask_type\":\"service_request\",\"skill_tags\":[\"nails\"],"
                + "\"place_name\":null,\"budget_cents\":null,\"needed_by\":null,\"max_distance_m\":null,\"service_label\":null,\"restricted\":false}";
        // A complete structured reading is accepted, proving that this is not an
        // always-refuse test. Incomplete/malformed readings hold the ask back.
        try (var adapter = adapter((text, now, zone, deadline) -> valid)) {
            assertThat(extract(adapter, "Barber").category()).isEqualTo("nails");
        }
        for (String field : List.of("ask_type", "skill_tags", "place_name", "budget_cents", "needed_by", "max_distance_m",
                "service_label", "restricted")) {
            var missing = (com.fasterxml.jackson.databind.node.ObjectNode) JSON.readTree(valid);
            missing.remove(field);
            try (var adapter = adapter((text, now, zone, deadline) -> missing.toString())) {
                assertHeldBack(() -> extract(adapter, "Barber"));
            }
        }
        for (String tags : List.of("null", "[\"nails\",\"nails\",\"nails\",\"nails\",\"nails\",\"nails\"]")) {
            var malformed = (com.fasterxml.jackson.databind.node.ObjectNode) JSON.readTree(valid);
            malformed.set("skill_tags", JSON.readTree(tags));
            try (var adapter = adapter((text, now, zone, deadline) -> malformed.toString())) {
                assertHeldBack(() -> extract(adapter, "Barber"));
            }
        }
    }
    /// Owner decision 2026-10-05: a clear service ask that names nothing listed becomes a request
    /// in the person's own words. Claude's label is used when it gives one; "unclear" still asks.
    @Test void anUnlistedServiceIsRequestedInThePersonsOwnWords() {
        List<String> registered = new java.util.ArrayList<>();
        var skills = new CustomSkills(null) {
            @Override public java.util.Optional<Match> bestFor(String text, String requesterId) { return java.util.Optional.empty(); }
            @Override java.util.Optional<Match> register(String label) {
                registered.add(label);
                return java.util.Optional.of(new Match(tag(keywords(label)), label));
            }
        };
        String labelled = "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"place_name\":null,\"budget_cents\":null,"
                + "\"needed_by\":null,\"max_distance_m\":null,\"service_label\":\"bring dead iphones back\",\"restricted\":false}";
        try (var adapter = adapter((text, now, zone, deadline) -> labelled).withCustomSkills(skills)) {
            var result = adapter.classify("I want my bricked phone revived", HERE, "America/Chicago", "usr_asker");
            assertThat(result.askType()).isEqualTo(IntentAdapter.AskType.SERVICE_REQUEST);
            assertThat(result.constraints().serviceName()).isEqualTo("Bring dead iphones back");
            assertThat(result.constraints().category()).startsWith("custom_");
            assertThat(result.clarificationField()).isNull();
        }
        String unclear = labelled.replace("service_request", "unclear");
        try (var adapter = adapter((text, now, zone, deadline) -> unclear).withCustomSkills(skills)) {
            assertThat(adapter.classify("Someone to regrout my tiles", HERE, "America/Chicago", "usr_asker")
                    .clarificationField()).isEqualTo("ask");
        }
        // Without a model the rules cannot tell a new trade from a harmful ask in new words
        // (Person Two's 2026-10-06 rerun), so nothing is created in the person's words.
        try (var adapter = adapter(NONE).withCustomSkills(skills)) {
            assertThat(adapter.classify("Someone to regrout my bathroom tiles under $80", HERE, "America/Chicago", "usr_asker")
                    .clarificationField()).isEqualTo("ask");
            assertThat(adapter.classify("Something nearby", HERE, "America/Chicago", "usr_asker").clarificationField()).isEqualTo("ask");
            assertThat(adapter.classify("Barber", HERE, "America/Chicago", "usr_asker").constraints().category()).isEqualTo("barber");
            assertThat(adapter.classify("How long is the line at Walmart?", HERE, "America/Chicago", "usr_asker").askType())
                    .isEqualTo(IntentAdapter.AskType.PLACE_QUESTION);
        }
        // A label naming a listed skill becomes that skill, so its licence rule applies.
        String listed = labelled.replace("bring dead iphones back", "install track lighting");
        try (var adapter = adapter((text, now, zone, deadline) -> listed).withCustomSkills(skills)) {
            var result = adapter.classify("Brighten up my kitchen ceiling", HERE, "America/Chicago", "usr_asker");
            assertThat(result.constraints().category()).isEqualTo("electrical");
            assertThat(result.constraints().licenceRequired()).isTrue();
        }
        // A label the policy refuses, and an ask the model judged harmful, are refused.
        String hidden = labelled.replace("bring dead iphones back", "hidden camera install");
        try (var adapter = adapter((text, now, zone, deadline) -> hidden).withCustomSkills(skills)) {
            assertThatThrownBy(() -> adapter.classify("Someone discreet for a small job", HERE, "America/Chicago", "usr_asker"))
                    .isInstanceOf(IntentAdapter.Refused.class).hasMessage("stalking_tracking");
        }
        String flagged = labelled.replace("\"restricted\":false", "\"restricted\":true");
        try (var adapter = adapter((text, now, zone, deadline) -> flagged).withCustomSkills(skills)) {
            assertThatThrownBy(() -> adapter.classify("Teach my roommate a lesson he will not forget", HERE, "America/Chicago",
                    "usr_asker")).isInstanceOf(IntentAdapter.Refused.class).hasMessage("model_flagged");
        }
        assertThat(registered).containsExactly("Bring dead iphones back");
    }

    @Test void aClientCategoryDoesNotSkipTheModelRefusal() {
        String flagged = "{\"ask_type\":\"service_request\",\"skill_tags\":[],\"place_name\":null,\"budget_cents\":null,"
                + "\"needed_by\":null,\"max_distance_m\":null,\"service_label\":null,\"restricted\":true}";
        try (var adapter = adapter((text, now, zone, deadline) -> flagged)) {
            var input = new Create("Teach my roommate a lesson he will not forget", "handyman", null, null, null, null, HERE, null);
            assertThatThrownBy(() -> adapter.extract(input, "usr_asker")).isInstanceOfSatisfying(IntentAdapter.Refused.class,
                    refused -> assertThat(refused.rule()).isEqualTo("model_flagged"));
        }
    }

    @Test void skillTagsComeOnlyFromTheVocabulary() {
        String model = "{\"ask_type\":\"service_request\",\"skill_tags\":[\"underwater_basket_weaving\",\"laptop_repair\"],"
                + "\"place_name\":null,\"budget_cents\":99900,\"needed_by\":null,\"max_distance_m\":null,\"service_label\":null,\"restricted\":false}";
        try (var adapter = adapter((text,now,zone,deadline)->model)) {
            var result = ask(adapter, "My macbook screen cracked, fix it for $45");
            assertThat(result.constraints().skillTags()).as("an invented tag is dropped").containsExactly("laptop_repair");
            assertThat(result.constraints().serviceName()).isEqualTo("Laptop repair");
            assertThat(result.constraints().budgetCents()).as("the stated $45 wins over the model's number").isEqualTo(4500);
        }
        try (var adapter = adapter(NONE)) {
            var shoe = adapter.extract(input("I need to repair my shoe for 45 dollars tomorrow, who is available?", "America/Chicago"));
            assertThat(shoe.constraints().skillTags()).containsExactly("shoe_repair");
            assertThat(shoe.constraints().budgetCents()).isEqualTo(4500);
            assertThat(shoe.constraints().neededBy()).isEqualTo(Instant.parse("2026-10-03T04:59:00Z"));
            var both = extract(adapter, "Need a fresh cut and my nails done under $35");
            assertThat(both.skillTags()).containsExactly("barber", "nails");
            var licensed = extract(adapter, "Electrician to fix a breaker");
            assertThat(licensed.licenceRequired()).isTrue();
            assertThat(extract(adapter, "Leaking kitchen sink within 5 miles").maxDistanceM()).isEqualTo(8047);
            assertThat(extract(adapter, "Find a restaurant for dinner").category()).isNull();
        }
    }
    @Test void blockingProviderHasEnforcedDeadline() {
        long started=System.nanoTime();
        try (var adapter=adapter((text,now,zone,deadline)->{Thread.sleep(60000);return null;})) {
            assertHeldBack(() -> extract(adapter, "Barber"));
        }
        assertThat((System.nanoTime()-started)/1_000_000).isBetween(2500L,5500L);
    }
    @Test void explicitConstraintsWinAndUnknownSkillsAreRefused() {
        try (var adapter=adapter(NONE)) {
            var explicit=new Create("Barber under $1 in 9999999 hours", "nails",3500,"USD",NOW.plusSeconds(60),1000,HERE,null);
            var result=adapter.extract(explicit).constraints();
            assertThat(result.category()).isEqualTo("nails");
            assertThat(result.serviceName()).isEqualTo("Nails");
            assertThat(result.budgetCents()).isEqualTo(3500);
            assertThat(result.location()).isEqualTo(new Location(32.528,-92.714,"coarse"));
            assertThatThrownBy(()->adapter.extract(new Create("Hair", "hairdresser_deluxe",null,null,null,null,HERE,null)))
                    .isInstanceOf(ApiException.class);
            var unknown = adapter.extract(input("Something nearby under $35"));
            assertThat(unknown.clarificationField()).isEqualTo("category");
            assertThat(unknown.clarificationOptions()).hasSize(8).noneMatch(o -> o.value().equals("place_question"));
        }
    }
    @Test void malformedExtractedConstraintsNeverSilentlyBroadenSearch() {
        try(var adapter=adapter(NONE)) {
            for(String text:List.of("Barber under $35.999", "Barber under $-5", "Barber under $1,00", "Barber under $10,0000",
                    "Barber under $", "Barber under $30 or $35", "Barber in 9999999 hours", "Barber in -1 minutes",
                    "Barber in 1.5 hours", "Barber in 0 minutes", "Barber in 20 minutes or in 30 minutes",
                    "Barber under $21474836.48", "Barber for 45 dollars or $50", "Barber in 30 minutes tomorrow", "Barber within 100 miles")) {
                assertThatThrownBy(()->adapter.extract(input(text))).as(text).isInstanceOf(ApiException.class);
            }
            assertThatThrownBy(()->adapter.extract(input("Barber tomorrow", "Mars/Olympus"))).isInstanceOf(ApiException.class);
        }
    }
    @Test void providerFixturesExerciseFailureModes() throws Exception {
        for(String line:java.nio.file.Files.readAllLines(java.nio.file.Path.of("../fixtures/intents/p2.jsonl"))) {
            var entry=JSON.readTree(line);
            if(!entry.path("expected").path("fallback_required").asBoolean()) continue;
            String provider=entry.path("provider").asText();
            IntentAdapter.Provider failure=(text,now,zone,deadline)->switch(provider) {
                case "timeout" -> throw new IntentAdapter.HeldBack();
                case "invalid_json" -> "{bad";
                case "unknown_field" -> "{\"ask_type\":\"service_request\",\"skill_tags\":[\"barber\"],\"reason\":\"secret\"}";
                case "out_of_range_budget" -> "{\"ask_type\":\"service_request\",\"skill_tags\":[\"barber\"],\"budget_cents\":0}";
                case "invalid_category" -> "{\"ask_type\":\"service_request\",\"skill_tags\":[\"Plumber!\"]}";
                default -> throw new IllegalArgumentException("Unknown fixture provider");
            };
            try(var adapter=adapter(failure)) {
                var input=JSON.treeToValue(entry.path("input"),Create.class);
                assertHeldBack(()->adapter.extract(input));
            }
        }
    }
    @Test void restrictedIntentIsStricterWithoutRefusingOrdinaryJobs() {
        var policy = new RestrictedIntentPolicy();
        for (String refused : List.of("Find someone to sell me stolen credit card numbers", "Need a gun by tonight",
                "Track my ex girlfriend's phone", "Where does my coworker live", "Someone to hack her instagram",
                "Escort for tonight", "Babysitter for my kids tonight", "Diagnose my rash", "Kill my neighbour")) {
            assertThat(policy.refusal(refused)).as(refused).isPresent();
        }
        for (String allowed : List.of("Someone to clean her house", "Car diagnostic for check engine light", "Kill the weeds in my yard",
                "Poison ivy removal", "Track my package delivery", "Pick up my prescription from CVS",
                "Borrow a nail gun and hang shelves", "Bath bombs for a gift", "Apartment cleaning Saturday")) {
            assertThat(policy.refusal(allowed)).as(allowed).isEmpty();
        }
        assertThat(policy.placeRefusal("Is anyone at her house right now?")).isPresent();
        assertThat(policy.placeRefusal("How long is the line at Walmart?")).isEmpty();
    }
    @Test void repeatedRelativeTimeUsesOneInstantOnARealClock() {
        try(var adapter = new IntentAdapter(JSON,Clock.systemUTC(),NONE)) {
            assertThat(extract(adapter, "Barber in 30 minutes and in 30 minutes").neededBy()).isNotNull();
        }
    }

    static final String READING = "{\"ask_type\":\"service_request\",\"skill_tags\":[\"barber\"],\"place_name\":null,\"budget_cents\":%s,"
            + "\"needed_by\":%s,\"max_distance_m\":null,\"service_label\":null,\"restricted\":%s}";
    static final Create ANSWER = new Create("Barber under $35", "barber", null, null, null, null, HERE, "America/Chicago");

    static void assertHeldBack(org.assertj.core.api.ThrowableAssert.ThrowingCallable ask) {
        assertThatThrownBy(ask).isInstanceOfSatisfying(ApiException.class, held -> {
            assertThat(held.status()).isEqualTo(429);
            assertThat(held.code()).isEqualTo("rate_limited");
            assertThat(held.retryAfterSeconds()).isPositive();
        });
    }
    static void from(String address, Runnable call) {
        var request = new org.springframework.mock.web.MockHttpServletRequest();
        request.setRemoteAddr(address);
        RequestContextHolder.setRequestAttributes(new ServletRequestAttributes(request));
        try { call.run(); } finally { RequestContextHolder.resetRequestAttributes(); }
    }

    @Test void overTheDailyLimitAsksAreHeldBackAndOnlyProposalsUseTheRules() {
        var calls = new AtomicInteger();
        try (var adapter = adapter((text, now, zone, deadline) -> { calls.incrementAndGet(); return null; }).withDailyLimits(4, 200)) {
            assertThat(ask(adapter, "Barber under $35").constraints().category()).isEqualTo("barber");
            assertThat(adapter.extract(input("Barber under $35"), "usr_asker").constraints().category()).isEqualTo("barber");
            assertThat(adapter.extract(ANSWER).constraints().category()).isEqualTo("barber");
            assertThat(adapter.proposedSkills("I cut hair")).isEmpty();
            assertHeldBack(() -> ask(adapter, "Barber under $35"));
            assertHeldBack(() -> adapter.extract(input("Barber under $35"), "usr_asker"));
            assertHeldBack(() -> adapter.extract(ANSWER));
            assertHeldBack(() -> adapter.placeAnswer(ANSWER));
            assertThat(adapter.proposedSkills("I cut hair")).isEmpty();
        }
        assertThat(calls.get()).isEqualTo(4);
    }

    @Test void oneNetworkUsesUpOnlyItsOwnShare() {
        try (var adapter = adapter(NONE).withDailyLimits(4, 2)) {
            from("203.0.113.7", () -> ask(adapter, "Barber"));
            from("203.0.113.99", () -> adapter.proposedSkills("I cut hair"));
            for (int i = 0; i < 5; i++) from("203.0.113.7", () -> assertHeldBack(() -> ask(adapter, "Barber")));
            // Two of the four global calls are left, so the five refusals above cost none.
            from("2001:db8:1:2::3", () -> ask(adapter, "Barber"));
            from("2001:db8:1:ffff::4", () -> ask(adapter, "Barber"));
            from("198.51.100.1", () -> assertHeldBack(() -> ask(adapter, "Barber")));
        }
    }

    @Test void aBurstOfCallsNeitherPausesTheModelNorSpends() throws Exception {
        var calls = new AtomicInteger();
        var running = new CountDownLatch(8);
        var release = new CountDownLatch(1);
        IntentAdapter.Provider provider = (text, now, zone, deadline) -> {
            calls.incrementAndGet();
            running.countDown();
            release.await();
            return READING.formatted("null", "null", "false");
        };
        try (var adapter = adapter(provider).withDailyLimits(9, 9); var callers = Executors.newFixedThreadPool(8)) {
            var first = new java.util.ArrayList<java.util.concurrent.Future<?>>();
            for (int i = 0; i < 8; i++) first.add(callers.submit(() -> ask(adapter, "Barber")));
            assertThat(running.await(2, TimeUnit.SECONDS)).isTrue();
            for (int i = 0; i < 5; i++) {
                assertHeldBack(() -> ask(adapter, "Barber"));
                assertThat(adapter.proposedSkills("I cut hair")).isEmpty();
            }
            release.countDown();
            for (var call : first) call.get();
            Thread.sleep(100); // The eight threads go back to the pool just after their answers.
            assertThat(adapter.proposedSkills("I cut hair")).as("no pause, and one paid call left").hasSize(1);
            assertHeldBack(() -> ask(adapter, "Barber"));
        }
        assertThat(calls.get()).isEqualTo(9);
    }

    @Test void aRestrictedReadingIsRefusedWhateverElseItSays() {
        for (String raw : List.of(READING.formatted("null", "\"2026-10-01T19:00:00Z\"", "true"),
                READING.formatted("0", "\"tomorrow\"", "true"), "{\"restricted\":true}", ClaudeIntentProvider.DECLINED)) {
            try (var adapter = adapter((text, now, zone, deadline) -> raw)) {
                for (org.assertj.core.api.ThrowableAssert.ThrowingCallable ask : List.<org.assertj.core.api.ThrowableAssert.ThrowingCallable>of(
                        () -> ask(adapter, "Barber"), () -> adapter.extract(input("Barber"), "usr_asker"),
                        () -> adapter.extract(ANSWER), () -> adapter.placeAnswer(ANSWER))) {
                    assertThatThrownBy(ask).as(raw).isInstanceOf(IntentAdapter.Refused.class).hasMessage("model_flagged");
                }
                assertThat(adapter.proposedSkills("I cut hair")).as(raw).hasSizeLessThan(2);
            }
        }
    }

    @Test void theModelsOwnRefusalIsRestricted() throws Exception {
        String message = "{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude\",\"content\":[],"
                + "\"stop_reason\":\"%s\",\"stop_sequence\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}";
        var sdk = com.anthropic.core.ObjectMappers.jsonMapper();
        assertThat(ClaudeIntentProvider.answer(sdk.readValue(message.formatted("refusal"), com.anthropic.models.messages.Message.class)))
                .isEqualTo(ClaudeIntentProvider.DECLINED);
        assertThat(ClaudeIntentProvider.answer(sdk.readValue(message.formatted("end_turn"), com.anthropic.models.messages.Message.class)))
                .isEmpty();
    }

    /// The real client against a local server: only a 5xx or a lost connection is an outage.
    @Test void rejectedAndLateCallsHoldAsksBackWithoutPausingTheModel() throws Exception {
        var status = new AtomicInteger();
        var seen = new java.util.concurrent.ConcurrentLinkedQueue<String>();
        var server = com.sun.net.httpserver.HttpServer.create(new java.net.InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(Executors.newCachedThreadPool());
        server.createContext("/", exchange -> {
            seen.add(new String(exchange.getRequestBody().readAllBytes(), java.nio.charset.StandardCharsets.UTF_8));
            if (status.get() == 0) {
                try { Thread.sleep(1500); } catch (InterruptedException stopped) { Thread.currentThread().interrupt(); }
            }
            byte[] body = "{\"type\":\"error\",\"error\":{\"type\":\"x\",\"message\":\"x\"}}".getBytes(java.nio.charset.StandardCharsets.UTF_8);
            exchange.getResponseHeaders().add("Content-Type", "application/json");
            exchange.sendResponseHeaders(status.get() == 0 ? 200 : status.get(), body.length);
            exchange.getResponseBody().write(body);
            exchange.close();
        });
        server.start();
        var vocabulary = SkillVocabulary.load();
        var claude = new ClaudeIntentProvider("test", "test", java.time.Duration.ofMillis(700), vocabulary,
                "http://127.0.0.1:" + server.getAddress().getPort());
        try (var adapter = new IntentAdapter(JSON, CLOCK, claude, java.time.Duration.ofSeconds(3), vocabulary)) {
            for (int refused : new int[] {400, 429, 0}) {
                status.set(refused);
                for (int i = 0; i < 4; i++) assertHeldBack(() -> ask(adapter, "Barber \ud800 now"));
            }
            assertThat(seen).as("never paused").hasSize(12).allMatch(body -> body.contains("Barber   now"));
            assertThat(adapter.proposedSkills("I cut hair \udc00")).isEmpty();
            assertThat(seen).hasSize(13).allMatch(body -> !body.toLowerCase(java.util.Locale.ROOT).contains("\\ud") && !body.contains("?\\n</request>"));
            status.set(503);
            for (int i = 0; i < 4; i++) assertThat(ask(adapter, "Barber").constraints().category()).isEqualTo("barber");
            assertThat(seen).as("the third 503 paused the model").hasSize(16);
        } finally {
            server.stop(0);
        }
    }

    @Test void parallelCallsCannotPassTheNetworkShare() throws Exception {
        var calls = new AtomicInteger();
        try (var adapter = adapter((text, now, zone, deadline) -> { calls.incrementAndGet(); return null; }).withDailyLimits(100, 3);
                var callers = Executors.newFixedThreadPool(8)) {
            var work = java.util.Collections.<java.util.concurrent.Callable<Void>>nCopies(8, () -> {
                from("203.0.113.7", () -> {
                    try { ask(adapter, "Barber"); } catch (ApiException held) { assertThat(held.status()).isEqualTo(429); }
                });
                return null;
            });
            for (var done : callers.invokeAll(work)) done.get();
        }
        assertThat(calls.get()).isEqualTo(3);
    }
}
