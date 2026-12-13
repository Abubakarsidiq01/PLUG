# Local booking checks, 12 December 2026

The Spring API ran against a temporary PostGIS 16 database on loopback with requests v2 and the provider inbox enabled. SMS and supplier messaging stayed off. Each role used its own guest session. These API runs use synthetic requests and the real matching worker.

- [Booking](booking.json) records 16 requests. The customer's second read still showed a pending reservation. Confirmation appeared after the provider accepted.
- [Recovery](recovery.json) records 27 requests. The first provider released the reservation. The withdrawn offer disappeared, the customer selected the other offer, and the second provider confirmed.

The runner checks every returned request ID against the local server log before emitting the trace. It omits credentials, response bodies and resource IDs.

To repeat, use a fresh disposable database with the settings above and the API on 127.0.0.1 port 18089. Capture the API log locally, then run from the repository root.

```sh
node tools/p3-local-booking.mjs /path/to/api.log
node tools/p3-local-booking.mjs /path/to/api.log --recover
```

The G3 review still needs staging sessions, physical iPhone and VoiceOver evidence, and the owner's decision on deferred live SMS.

## iOS checks on December 13

The customer used the iPhone simulator with the SwiftUI app and a separate provider session used the local API. The server ran Spring Boot with PostGIS on loopback. The test used a simulated location, guest accounts and no external delivery.

[Offer](offer-detail.png) · [Pending](booking-pending.png) · [Confirmed](booking-confirmed.png) · [Server trace](ios-booking-trace.json) · [Accessibility checks](../a11y/README.md)

The first run exposed a missing price and start time. The API only lists open offers. The app now keeps the selected offer in memory for that reservation and drops the other options. The confirmation check asserts both fields are present. Restoring terms from scratch after the app loses that in-memory offer remains a separate concern.

With a fresh disposable API on port 18089, run the following from the repository root. The provider companion must have a clean test area with no competing requests. It waits for the first matching open request with a $35 budget. Use only an isolated database.

```sh
TEST_RUNNER_PLUG_INTEGRATION_API_URL=http://127.0.0.1:18089 \
TEST_RUNNER_PLUG_P3_LOCAL_BOOKING=YES tools/ios-test.sh unit

node tools/p3-local-booking.mjs /path/to/api.log --ios-customer &
provider=$!
TEST_RUNNER_PLUG_P3_LOCAL_BOOKING=YES tools/ios-test.sh ui \
  PlugUITests/RequestScreenshotTests/testLocalCustomerBooksWithIndependentProvider
wait "$provider"
```

The unit suite also exercises both iOS session stores with the real provider inbox model. It verifies an independent customer's pending reservation, provider confirmation and customer refresh. The customer and provider UI checks run separately. Each uses a second API account on the same isolated server.

### Provider inbox

Start a fresh disposable backend with the same settings. Run the following from the repository root. The customer process waits for the iOS provider to save a profile before creating a matching request.

```sh
node tools/p3-local-booking.mjs /path/to/api.log --ios-provider &
customer=$!
TEST_RUNNER_PLUG_P3_LOCAL_BOOKING=YES tools/ios-test.sh ui \
  PlugUITests/RequestScreenshotTests/testLocalProviderConfirmsIndependentCustomer
wait "$customer"
```

The provider enters $40 for a $35 request, corrects the price to $30 and sends the offer. The customer checks the amount, chooses the offer and verifies the reservation stays pending until the provider confirms. The final customer read must show the same reservation ID. The UI test waits for the inbox to update without pulling to refresh or leaving the app.

The December 13 run passed. The [34 server requests](ios-provider-trace.json) include a single offer submission. The first profile lookup returned 404 as expected for a new guest. Selection left the reservation pending until the provider confirmed it.

[Inbox](inbox-open.png) · [Budget error](inbox-composer-error.png) · [Offer sent](inbox-offer-sent.png) · [Chosen](inbox-chosen.png) · [Actions](inbox-chosen-actions.png) · [Confirmed](inbox-confirmed.png)
