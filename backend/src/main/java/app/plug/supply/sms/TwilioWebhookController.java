package app.plug.supply.sms;

import app.plug.foundation.ApiException;
import app.plug.foundation.FixedWindowLimiter;
import app.plug.identity.CallerAddress;
import io.micrometer.core.instrument.MeterRegistry;
import jakarta.servlet.http.HttpServletRequest;
import java.io.IOException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.time.Duration;
import java.util.AbstractMap.SimpleEntry;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RestController;

/// Contract 0.7.7 twilioInbound and twilioStatusCallback (P3.S3). Always mounted: the signature is the
/// only authentication and is checked first, over PLUG_PUBLIC_WEBHOOK_URL plus the route (never the
/// Host header), before any parsing, database access or logging of the body. With supplier_messaging
/// off a signed request is answered and changes nothing. A signed form that fails the contract, a
/// foreign AccountSid or a To that is not PLUG's number is ignored with the success answer, so
/// Twilio does not retry it. The body is read raw, so no form value reaches a framework log.
@RestController
public class TwilioWebhookController {
    static final String INBOUND = "/v1/webhooks/twilio/inbound";
    public static final String STATUS = "/v1/webhooks/twilio/status";
    private static final String TWIML = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Response/>";
    private static final String SID = "(SM|MM)[0-9a-f]{32}";
    private static final Set<String> STATUSES = Set.of("accepted", "scheduled", "queued", "sending", "sent", "delivered", "undelivered",
            "failed", "canceled", "read", "receiving", "received");
    private static final Logger log = LoggerFactory.getLogger(TwilioWebhookController.class);
    /// Only signature failures count: past 30 a minute from one address prefix the 403 stays, the log line goes.
    private final FixedWindowLimiter failures = new FixedWindowLimiter(4096);
    private final ObjectProvider<SmsWebhookService> service;
    private final ObjectProvider<MeterRegistry> metrics;
    private final String baseUrl;
    private final byte[] token;
    private final String account;
    private final String fromNumber;

    public TwilioWebhookController(ObjectProvider<SmsWebhookService> service, ObjectProvider<MeterRegistry> metrics,
            @Value("${plug.supplier-messaging.public-webhook-url:}") String baseUrl, @Value("${plug.sms.auth-token:}") String token,
            @Value("${plug.sms.account-sid:}") String account, @Value("${plug.sms.from-number:}") String fromNumber) {
        this.service = service;
        this.metrics = metrics;
        this.baseUrl = baseUrl.strip().replaceAll("/+$", "");
        this.token = token.getBytes(StandardCharsets.UTF_8);
        this.account = account;
        this.fromNumber = fromNumber;
    }

    @PostMapping(INBOUND)
    ResponseEntity<String> inbound(HttpServletRequest request) throws IOException {
        Map<String, String> form = signedForm(request, INBOUND);
        var handler = service.getIfAvailable();
        String sid = form.get("MessageSid"), from = form.get("From"), to = form.get("To"), body = form.get("Body");
        if (handler != null && matches(sid, SID) && ours(form.get("AccountSid")) && within(from, 20) && within(to, 20)
                && within(body, 1600) && to.equals(fromNumber)) {
            if (handler.inbound(sid, from, body).equals("duplicate")) count("webhook.duplicate");
        }
        return ResponseEntity.ok().contentType(new MediaType("text", "xml", StandardCharsets.UTF_8)).body(TWIML);
    }

    @PostMapping(STATUS)
    public ResponseEntity<Void> status(HttpServletRequest request) throws IOException {
        Map<String, String> form = signedForm(request, STATUS);
        var handler = service.getIfAvailable();
        String sid = form.get("MessageSid"), status = form.get("MessageStatus"), error = form.get("ErrorCode");
        if (handler != null && matches(sid, SID) && ours(form.get("AccountSid")) && STATUSES.contains(status)
                && (error == null || within(error, 10))) {
            handler.status(sid, status, error);
        }
        return ResponseEntity.noContent().build();
    }

    /// Twilio's algorithm: HMAC-SHA1 with the auth token over the URL, then every parameter name and
    /// value sorted by name; base64. Compared in constant time. RequestLimitsFilter has already capped
    /// the body at 16 KiB.
    private Map<String, String> signedForm(HttpServletRequest request, String path) throws IOException {
        String signature = request.getHeader("X-Twilio-Signature");
        String type = request.getContentType();
        List<Map.Entry<String, String>> pairs = new ArrayList<>();
        boolean readable = true;
        if (type != null && type.toLowerCase(java.util.Locale.ROOT).startsWith(MediaType.APPLICATION_FORM_URLENCODED_VALUE)) {
            String raw = new String(request.getInputStream().readNBytes(16_385), StandardCharsets.UTF_8);
            try {
                for (String part : raw.split("&")) {
                    if (part.isEmpty()) continue;
                    int at = part.indexOf('=');
                    pairs.add(new SimpleEntry<>(URLDecoder.decode(at < 0 ? part : part.substring(0, at), StandardCharsets.UTF_8),
                            at < 0 ? "" : URLDecoder.decode(part.substring(at + 1), StandardCharsets.UTF_8)));
                }
            } catch (IllegalArgumentException malformed) {
                readable = false;
            }
        }
        if (!readable || signature == null || token.length == 0 || baseUrl.isEmpty()
                || !MessageDigest.isEqual(sign(token, baseUrl + path, pairs), signature.getBytes(StandardCharsets.UTF_8))) {
            count("webhook.signature_invalid");
            if (failures.tryConsume(CallerAddress.prefixOf(request), 30, Duration.ofMinutes(1))) {
                log.warn("webhook_signature_invalid source=twilio");
            }
            throw ApiException.forbidden("This operation is not allowed.");
        }
        Map<String, String> form = new HashMap<>();
        for (var pair : pairs) form.putIfAbsent(pair.getKey(), pair.getValue());
        return form;
    }

    public static byte[] sign(byte[] token, String url, List<Map.Entry<String, String>> pairs) {
        var data = new StringBuilder(url);
        pairs.stream().sorted(Map.Entry.comparingByKey(Comparator.naturalOrder()))
                .forEach(pair -> data.append(pair.getKey()).append(pair.getValue()));
        try {
            Mac mac = Mac.getInstance("HmacSHA1");
            mac.init(new SecretKeySpec(token, "HmacSHA1"));
            return Base64.getEncoder().encode(mac.doFinal(data.toString().getBytes(StandardCharsets.UTF_8)));
        } catch (GeneralSecurityException impossible) {
            throw new IllegalStateException("HmacSHA1 is part of the platform.");
        }
    }

    private void count(String name) {
        var registry = metrics.getIfAvailable();
        if (registry != null) registry.counter(name).increment();
    }

    private boolean ours(String accountSid) { return matches(accountSid, "AC[0-9a-f]{32}") && accountSid.equals(account); }
    private static boolean matches(String value, String pattern) { return value != null && value.matches(pattern); }
    private static boolean within(String value, int max) { return value != null && value.codePointCount(0, value.length()) <= max; }

    @Override public String toString() { return "TwilioWebhookController[redacted]"; }
}
