# request

Asks, requests, matching, offers, reservations, providers, suppliers, SMS, reputation and admin inspection. The largest package.

- Entry controllers: `AskController` (`/v1/asks`), `RequestV2Controller` (`/v1/requests`, `/v1/bookings`), `ReservationController`, `ProviderController`, `LiveCheckController`, `SupplierController`, `TwilioWebhookController`.
- Rules: `RequestService`, `AskService`, `MatchService`, `ReservationService`, `ProviderService`, `SupplierService`, `RequestStateMachine`.
- Model output: `IntentAdapter`, `ClaudeIntentProvider`, `RestrictedIntentPolicy`, `SkillVocabulary`.
- Background: `RequestWorker` (scheduled), `OutboundSmsWorker`, `ReputationWorker`.
- SMS: `SmsGateway` with `TwilioSmsGateway` or `SimulatorSmsGateway`.
- Staff routes: `Admin*Controller`, `*ModerationController`.

Imports `foundation`, `identity` and `security`. Nothing imports it back.
