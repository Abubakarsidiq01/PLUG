package app.plug.request;

import app.plug.security.PlugPrincipal;
import jakarta.validation.Valid;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/v1")
@ConditionalOnProperty(prefix = "plug.requests-v2", name = "enabled", havingValue = "true")
public class RequestV2Controller {
    private final RequestService service;
    public RequestV2Controller(RequestService service) { this.service = service; }
    @GetMapping("/bookings")
    ResponseEntity<RequestPayloads.BookingList> bookings(@AuthenticationPrincipal PlugPrincipal caller,
            @RequestParam(value = "scope", required = false) String scope,
            @RequestParam(value = "limit", required = false) String limit,
            @RequestParam(value = "cursor", required = false) String cursor) {
        return ResponseEntity.ok().cacheControl(org.springframework.http.CacheControl.noStore())
                .body(service.bookings(caller, scope, limit, cursor));
    }
    @PostMapping("/requests")
    ResponseEntity<RequestPayloads.Resource> create(@AuthenticationPrincipal PlugPrincipal caller,
            @RequestHeader(value = "Idempotency-Key", required = false) String key, @Valid @RequestBody RequestPayloads.Create body) {
        IdempotencyKey.require(key);
        return ResponseEntity.status(201).body(service.create(caller, key, body));
    }
    @GetMapping("/requests/{id}")
    RequestPayloads.Resource get(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id) {
        return service.get(caller, id);
    }
    @PostMapping("/requests/{id}/clarifications")
    RequestPayloads.Resource clarify(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(value = "Idempotency-Key", required = false) String key, @Valid @RequestBody RequestPayloads.Answer answer) {
        IdempotencyKey.require(key);
        return service.clarify(caller, id, key, answer);
    }
    @PostMapping("/requests/{id}/cancel")
    RequestPayloads.Resource cancel(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id,
            @RequestHeader(value = "If-Booking-State", required = false) String expectedState) {
        return service.cancel(caller, id, expectedState);
    }
    @GetMapping("/requests/{id}/offers")
    RequestPayloads.Offers offers(@AuthenticationPrincipal PlugPrincipal caller, @PathVariable String id) {
        return service.offers(caller, id);
    }
}
