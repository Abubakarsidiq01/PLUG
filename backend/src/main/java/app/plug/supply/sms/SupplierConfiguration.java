package app.plug.supply.sms;

import app.plug.request.SkillVocabulary;

import app.plug.foundation.RateWindow;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.time.Clock;
import java.util.List;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnExpression;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.transaction.PlatformTransactionManager;

/// P3.S2 supplier_messaging (contract 0.7.7). Off: no bean and no controller, so every supplier
/// route is 404. On: the phone key and pepper are checked at startup, and a delivery of off makes
/// the two routes that queue a text answer 503.
@Configuration
// Gated on supplier_messaging alone (lead decision 2026-11-24): it must not need requests-v2.
@ConditionalOnProperty(prefix = "plug.supplier-messaging", name = "enabled", havingValue = "true")
// P3.S9: the outbound worker's tick must not depend on requests-v2 enabling scheduling.
@EnableScheduling
public class SupplierConfiguration {
    @Bean SmsQueueGauges smsQueueGauges(io.micrometer.core.instrument.MeterRegistry meters, JdbcTemplate jdbc, Clock clock) {
        return new SmsQueueGauges(meters, jdbc, clock);
    }

    @Bean SupplierPhones supplierPhones(@Value("${plug.identity.pepper:}") String pepper,
            @Value("${plug.supplier-messaging.phone-key:}") String key) {
        return new SupplierPhones(pepper, key);
    }

    @Bean SupplierService supplierService(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock, ObjectMapper mapper,
            SupplierPhones phones, RateWindow window, @Value("${plug.supplier-messaging.delivery:off}") String delivery,
            @Value("${plug.sms.from-number:}") String fromNumber) {
        requireSender(delivery, fromNumber);
        // Its own copy of contracts/skills.yaml: this module must not depend on requests-v2 being on.
        return new SupplierService(jdbc, manager, clock, mapper, phones, SkillVocabulary.load(), window, !delivery.equals("off"));
    }

    /// P3.S3: inbound To is matched against the sender number, so a delivery without one would ignore every reply.
    static void requireSender(String delivery, String fromNumber) {
        if (!List.of("off", "simulator", "twilio").contains(delivery)) {
            throw new IllegalStateException("plug.supplier-messaging.delivery must be off, simulator or twilio.");
        }
        if (!delivery.equals("off") && (fromNumber == null || fromNumber.isBlank())) {
            throw new IllegalStateException("plug.sms.from-number is required while supplier messaging delivers texts.");
        }
    }

    /// P3.S3 + P3.S5: what a signed Twilio webhook does. The controller is always mounted; without
    /// this bean a signed request is answered and changes nothing.
    @Bean SmsWebhookService smsWebhookService(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock,
            SupplierPhones phones, ObjectMapper mapper) {
        return new SmsWebhookService(jdbc, manager, clock, phones, SmsReplyParser.load(), mapper);
    }

    @Bean
    @ConditionalOnProperty(prefix = "plug.supplier-messaging", name = "delivery", havingValue = "simulator")
    SmsGateway simulatorSmsGateway(JdbcTemplate jdbc, SupplierPhones phones, Clock clock) {
        return new SimulatorSmsGateway(jdbc, phones, clock);
    }

    /// P3.S9: only while texts are delivered (simulator or twilio); with delivery off nothing is sent.
    @Bean
    @ConditionalOnExpression("'${plug.supplier-messaging.delivery:off}' == 'simulator' or '${plug.supplier-messaging.delivery:off}' == 'twilio'")
    OutboundSmsWorker outboundSmsWorker(JdbcTemplate jdbc, PlatformTransactionManager manager, Clock clock, ObjectMapper mapper,
            SupplierPhones phones, SmsGateway gateway, @Value("${plug.supplier-messaging.delivery:off}") String delivery,
            @Value("${plug.supplier-messaging.public-webhook-url:}") String webhookUrl,
            @Value("${plug.supplier-messaging.terms-url:}") String terms, @Value("${plug.supplier-messaging.support-contact:}") String support,
            @Value("${plug.supplier-messaging.sender-enabled:true}") boolean tickEnabled) {
        // The simulator ignores the callback URL; Twilio would post status callbacks nowhere without it.
        if (delivery.equals("twilio") && webhookUrl.isBlank()) {
            throw new IllegalStateException("plug.supplier-messaging.public-webhook-url is required to send texts through Twilio.");
        }
        return new OutboundSmsWorker(jdbc, manager, clock, mapper, phones, gateway, new SmsTemplates(terms, support), webhookUrl, tickEnabled);
    }

    /// Refuses to start while any credential, the SMS terms URL or the support contact is blank.
    @Bean
    @ConditionalOnProperty(prefix = "plug.supplier-messaging", name = "delivery", havingValue = "twilio")
    SmsGateway twilioSmsGateway(@Value("${plug.sms.account-sid:}") String account, @Value("${plug.sms.auth-token:}") String token,
            @Value("${plug.sms.from-number:}") String from, @Value("${plug.sms.messaging-service-sid:}") String service,
            @Value("${plug.supplier-messaging.terms-url:}") String terms, @Value("${plug.supplier-messaging.support-contact:}") String support) {
        return new TwilioSmsGateway("https://api.twilio.com", account, token, from, service, terms, support);
    }
}
