package app.plug.foundation;

import app.plug.reputation.ReputationV2;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.dataformat.yaml.YAMLFactory;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;

// Every file under /fixtures is what the Bruno collection, Playwright and the iOS decoding
// tests build against, so each one is checked against the same schema the server answers
// with. A fixture written from memory rather than from the contract fails here instead of
// in the other lane's client.
class FixtureContractTest {
    private static final ObjectMapper JSON = new ObjectMapper();
    private static final Path FIXTURES = Path.of("../fixtures");

    // The schema of the successful body for each operation folder. Error files are
    // recognised by their envelope and always checked against Error.
    private static final Map<String, String> SUCCESS_SCHEMA = Map.ofEntries(
            Map.entry("requests.create", "RequestResource"),
            Map.entry("bookings.list", "BookingList"),
            Map.entry("requests.get", "RequestResource"),
            Map.entry("requests.clarify", "RequestResource"),
            Map.entry("requests.cancel", "RequestResource"),
            Map.entry("requests.outcome", "BookingOutcome"),
            Map.entry("requests.offers", "OfferList"),
            Map.entry("asks.create", "AskResult"),
            Map.entry("asks.get", "AskResult"),
            Map.entry("asks.list", "AskList"),
            Map.entry("asks.clarify", "AskResult"),
            Map.entry("providers.propose", "SkillProposal"),
            Map.entry("providers.skills", "ProviderProfile"),
            Map.entry("providers.me", "ProviderProfile"),
            Map.entry("admin.skills", "AdminSkillVocabulary"),
            Map.entry("admin.gaps", "AdminVocabularyGapPage"),
            Map.entry("admin.classifications", "AdminClassificationPage"),
            Map.entry("admin.refusals", "AdminRefusalPage"),
            Map.entry("admin.staff.list", "StaffList"),
            Map.entry("admin.staff.invite", "StaffInvite"),
            Map.entry("admin.staff.disable", "Error"),
            Map.entry("staff.login", "StaffLoginChallenge"),
            Map.entry("staff.verify", "Session"),
            Map.entry("staff.accept", "Error"),
            Map.entry("auth.apple", "Session"),
            Map.entry("auth.google", "Session"),
            Map.entry("auth.guest", "Session"),
            Map.entry("auth.phone.start", "PhoneChallenge"),
            Map.entry("auth.phone.verify", "Session"),
            Map.entry("auth.refresh", "Session"),
            Map.entry("account.Report", "SafetyCaseReceipt"),
            Map.entry("account.Block", "InteractionBlock"),
            Map.entry("account.Preferences", "NotificationPreferences"),
            Map.entry("account.Privacy", "ProviderPrivacy"),
            Map.entry("me.get", "Me"),
            Map.entry("me.delete", "Error"),
            Map.entry("me.consent", "Consent"),
            Map.entry("me.sessions", "SessionList"),
            // Phase 3, contract 0.7.0 (proposed).
            Map.entry("me.getReputation", "ReputationV2"),
            Map.entry("providers.getProviderReviews", "ProviderReviews"),
            Map.entry("ratings.disputeRating", "DisputeReceipt"),
            Map.entry("admin.getRecoveryQueue", "RecoveryQueue"),
            Map.entry("admin.getSafetyReportQueue", "SafetyReportQueue"),
            Map.entry("admin.getRatingQueue", "RatingQueue"),
            Map.entry("admin.challengeRequestRecovery", "RecoveryChallenge"),
            Map.entry("admin.challengeSafetyReportDecision", "SafetyReportChallenge"),
            Map.entry("admin.challengeRatingDecision", "RatingChallenge"),
            Map.entry("admin.recoverRequest", "RecoveryEvent"),
            Map.entry("admin.decideSafetyReport", "SafetyReportEvent"),
            Map.entry("admin.decideRating", "RatingEvent"),
            Map.entry("requests.rating-get", "RatingReceipt"),
            Map.entry("requests.rating-post", "RatingReceipt"),
            Map.entry("requests.select", "RequestResource"),
            Map.entry("requests.send-offer", "Offer"),
            Map.entry("providers.inbox", "ProviderInbox"),
            Map.entry("providers.decline", "InboxItem"),
            Map.entry("providers.reservation", "InboxItem"),
            Map.entry("suppliers.opt-in", "SupplierOptInReceipt"),
            Map.entry("admin.suppliers.list", "AdminSupplierPage"),
            Map.entry("admin.suppliers.create", "Supplier"),
            Map.entry("admin.suppliers.get", "Supplier"),
            Map.entry("admin.suppliers.update", "Supplier"),
            Map.entry("admin.suppliers.verification", "Supplier"),
            Map.entry("admin.messages", "AdminMessagePage"),
            Map.entry("admin.opt-outs", "AdminOptOutPage"),
            Map.entry("admin.matches", "AdminMatchHistory"),
            Map.entry("admin.providers.list", "AdminProviderPage"),
            Map.entry("admin.providers.standing", "AdminProvider"),
            Map.entry("admin.providers.licence", "AdminProvider"),
            Map.entry("requests.messages", "BookingMessageList"),
            Map.entry("neighbors.getPreference", "NeighborPreference"),
            Map.entry("neighbors.setPreference", "NeighborPreference"),
            Map.entry("neighbors.listAsks", "NeighborAskList"),
            Map.entry("neighbors.reply", "NeighborReply"),
            Map.entry("requests.neighbor-accept", "NeighborReply"),
            Map.entry("requests.neighbor-replies", "NeighborReplyList"),
            Map.entry("neighbors.messages", "NeighborMessageList"),
            Map.entry("neighbors.sendMessage", "NeighborMessage"));

    @Test
    void everyFixtureMatchesItsSchema() throws Exception {
        List<Path> files;
        try (Stream<Path> walk = Files.walk(FIXTURES)) {
            files = walk.filter(path -> path.toString().endsWith(".json")).toList();
        }
        assertFalse(files.isEmpty(), "no fixtures found");
        for (Path file : files) {
            String operation = file.getParent().getFileName().toString();
            JsonNode body = JSON.readTree(file.toFile());
            String schema = body.has("error") ? "Error" : SUCCESS_SCHEMA.get(operation);
            assertNotNull(schema, "no schema mapped for fixture folder " + operation);
            if (isPhaseZeroStubFixture(operation, body)) {
                schema = "Phase0RequestResponse";
            } else if (operation.equals("requests.messages") && body.has("message_id")) {
                schema = "BookingMessage";
            }
            ContractSchemas.validate(schema, body);
        }
    }

    @Test
    void phaseOneRequestAndResponseExamplesMatchTheirSchemas() throws Exception {
        ContractSchemas.validateExample("AppleSignIn", "auth-apple-request.json");
        ContractSchemas.validateExample("GoogleSignIn", "auth-google-request.json");
        ContractSchemas.validateExample("GuestSignIn", "auth-guest-request.json");
        ContractSchemas.validateExample("PhoneStart", "auth-phone-start-request.json");
        ContractSchemas.validateExample("PhoneVerify", "auth-phone-verify-request.json");
        ContractSchemas.validateExample("RefreshRequest", "auth-refresh-request.json");
        ContractSchemas.validateExample("ConsentAcceptance", "consent-acceptance.json");
        ContractSchemas.validateExample("Session", "session-guest.json");
        ContractSchemas.validateExample("SessionList", "session-list.json");
        ContractSchemas.validateExample("Error", "account-exists-error.json");
        ContractSchemas.validateExample("Error", "account-not-found-error.json");
        ContractSchemas.validateExample("Error", "phone-unavailable-error.json");
    }

    // The server does not replay auth responses: two guest calls with the same key create
    // two sessions. The contract must therefore not promise replay on any identity route,
    // while the Phase 0 request route keeps the guarantee it already had.
    @Test
    void identityChangesDoNotPromiseReplayButAccountSettingsRequireIt() throws Exception {
        JsonNode paths = new ObjectMapper(new YAMLFactory())
                .readTree(Path.of("../contracts/openapi.yaml").toFile()).get("paths");
        assertTrue(declaresIdempotencyKey(paths.get("/v1/requests")), "/v1/requests lost its Idempotency-Key");
        paths.fieldNames().forEachRemaining(route -> {
            if (List.of("/v1/me/notifications", "/v1/me/privacy", "/v1/me/blocks/{interaction_id}").contains(route)) {
                assertTrue(declaresIdempotencyKey(paths.get(route).get("put")), route);
                assertFalse(declaresIdempotencyKey(paths.get(route).get("get")), route);
            } else if (route.startsWith("/v1/auth") || route.startsWith("/v1/me")) {
                assertFalse(declaresIdempotencyKey(paths.get(route)), route + " promises an unimplemented replay");
            }
        });
    }

    // Contract 0.3.0 replaced the Phase 0 stub, but Person Two's requests.create fixtures
    // are rewritten in the fixture pull request (manual.docx §7.2). Until then the old success
    // body is recognised by its RECEIVED status and held to the deprecated stub schema;
    // remove this with Phase0RequestResponse.
    private static boolean isPhaseZeroStubFixture(String operation, JsonNode body) {
        return operation.equals("requests.create") && "RECEIVED".equals(body.path("status").asText());
    }

    private static boolean declaresIdempotencyKey(JsonNode pathItem) {
        return pathItem.findValues("parameters").stream()
                .flatMap(parameters -> Stream.iterate(0, i -> i < parameters.size(), i -> i + 1).map(parameters::get))
                .anyMatch(parameter -> "Idempotency-Key".equals(parameter.path("name").asText())
                        || parameter.path("$ref").asText().endsWith("/IdempotencyKeyHeader"));
    }
}
