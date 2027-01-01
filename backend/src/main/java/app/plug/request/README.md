# request

Asks, requests, matching, offers, reservations and providers.

Split out of this package into siblings (they call each other, so shared members are public):
- `supply.sms`: SMS fan-out, Twilio webhook, `OutboundSmsWorker`, `SmsGateway` with `TwilioSmsGateway` or `SimulatorSmsGateway`, `SupplierController`, `SupplierService`.
- `livecheck`: `LiveCheckController`, `LiveCheckPolicy`, `LivePlaceReader`, `PlaceWebFeed`.
- `reputation`: `TrustScore`, `ReputationV2`, `ReputationLedger`, `ReputationWorker`, ratings.
- `admin`: `Admin*` controllers and services, `*ModerationController`.

- Entry controllers: `AskController` (`/v1/asks`), `RequestV2Controller` (`/v1/requests`, `/v1/bookings`), `ReservationController`, `ProviderController`.
- `GET /v1/asks` leaves out exactly what `GET /v1/bookings` lists: both use `RequestService.LISTED_BOOKING`.
- Rules: `RequestService`, `AskService`, `MatchService`, `ReservationService`, `ProviderService`, `RequestStateMachine`.
- Model output: `IntentAdapter`, `ClaudeIntentProvider`, `RestrictedIntentPolicy`, `SkillVocabulary`.
- Background: `RequestWorker` (scheduled).

Imports `foundation`, `identity` and `security`, and the sibling packages above.
