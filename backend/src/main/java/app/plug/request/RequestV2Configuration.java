package app.plug.request;

import app.plug.admin.AdminInspection;
import app.plug.admin.AdminMatchesService;
import app.plug.livecheck.PlaceWebFeed;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.time.Clock;
import java.time.Duration;
import java.util.Set;
import java.util.TreeSet;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.transaction.PlatformTransactionManager;

@Configuration
@EnableScheduling
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
public class RequestV2Configuration {
    /// The contract file and the database must agree, or matching silently drifts (manual v4
    /// §12B.3 rule 1). A tag added to skills.yaml without its migration stops the application.
    @Bean SkillVocabulary skillVocabulary(JdbcTemplate jdbc) {
        SkillVocabulary vocabulary = SkillVocabulary.load();
        Set<String> contract = new TreeSet<>();
        vocabulary.all().forEach(skill -> contract.add(skill.tag()));
        Set<String> database = new TreeSet<>(jdbc.queryForList(
                // Provider-described skills register under parent 'custom' (ADR-011); they are not contract tags.
                "SELECT tag FROM skill_vocabulary WHERE parent <> 'custom'", String.class));
        if (!contract.equals(database)) {
            throw new IllegalStateException("contracts/skills.yaml and skill_vocabulary disagree; add a migration");
        }
        return vocabulary;
    }
    @Bean RestrictedIntentPolicy restrictedIntentPolicy() { return new RestrictedIntentPolicy(); }
    // Claude only when a key is configured; otherwise the null provider leaves the rules in charge.
    @Bean
    @org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean(IntentAdapter.Provider.class)
    IntentAdapter.Provider intentProvider(@Value("${plug.requests-v2.anthropic-api-key:}") String apiKey,
            @Value("${plug.requests-v2.anthropic-model:claude-haiku-5-5}") String model,
            @Value("${plug.requests-v2.intent-timeout:3s}") Duration timeout, SkillVocabulary vocabulary) {
        if (apiKey.isBlank()) return IntentAdapter.DISABLED;
        return new ClaudeIntentProvider(apiKey, model, timeout, vocabulary);
    }
    @Bean RequestClock requestClock(Clock clock) { return new RequestClock(clock); }
    @Bean CustomSkills customSkills(JdbcTemplate jdbc) { return new CustomSkills(jdbc); }
    @Bean AdminInspection adminInspection(JdbcTemplate jdbc, RequestClock clock, SkillVocabulary vocabulary) {
        return new AdminInspection(jdbc, clock.clock(), vocabulary);
    }
    @Bean IntentAdapter intentAdapter(ObjectMapper mapper, RequestClock clock, IntentAdapter.Provider provider,
            @Value("${plug.requests-v2.intent-timeout:3s}") Duration timeout, SkillVocabulary vocabulary,
            CustomSkills customSkills, @Value("${plug.requests-v2.intent-daily-limit:2000}") int dailyLimit,
            @Value("${plug.requests-v2.intent-daily-limit-per-network:200}") int networkDailyLimit) {
        return new IntentAdapter(mapper, clock.clock(), provider, timeout, vocabulary).withCustomSkills(customSkills)
                .withDailyLimits(dailyLimit, networkDailyLimit);
    }
    @Bean MatchService matchService(JdbcTemplate jdbc, RequestClock clock, ObjectMapper mapper,
            @Value("${plug.provider-inbox.enabled:false}") boolean providerInbox,
            @Value("${plug.supplier-messaging.enabled:false}") boolean supplierMessaging,
            @Value("${plug.supplier-messaging.delivery:off}") String smsDelivery,
            @Value("${plug.identity.consent-version}") String consent) {
        return new MatchService(jdbc, clock.clock(), providerInbox,
                supplierMessaging && !smsDelivery.equals("off"), mapper, consent);
    }
    @Bean PlaceWebFeed placeWebFeed(ObjectMapper mapper, Clock clock,
            @Value("${plug.live-checks.enabled:false}") boolean enabled,
            @Value("${plug.live-checks.web-feed-url:}") String url) {
        return new PlaceWebFeed(mapper, clock, enabled ? url : "");
    }
    @Bean AskService askService(JdbcTemplate jdbc, PlatformTransactionManager manager, RequestClock clock,
            IntentAdapter intent, RestrictedIntentPolicy policy, RequestService requests, PlaceWebFeed webFeed,
            @Value("${plug.live-checks.enabled:false}") boolean liveChecks) {
        return new AskService(jdbc, manager, clock.clock(), intent, policy, requests, liveChecks, webFeed);
    }
    @Bean ProviderService providerService(JdbcTemplate jdbc, PlatformTransactionManager manager, RequestClock clock,
            IntentAdapter intent, RestrictedIntentPolicy policy, RequestService requests, CustomSkills customSkills) {
        return new ProviderService(jdbc, manager, clock.clock(), intent, policy, requests, customSkills);
    }
    @Bean AdminMatchesService adminMatchesService(JdbcTemplate jdbc, RequestClock clock, ProviderService providers) {
        return new AdminMatchesService(jdbc, clock.clock(), providers);
    }
}
