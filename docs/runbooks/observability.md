# Observability (backend)

## Ports
- Public API: `PLUG_BIND_ADDRESS` (default 127.0.0.1), port 8080.
- Management: `PLUG_MANAGEMENT_ADDRESS` (default 127.0.0.1), `PLUG_MANAGEMENT_PORT` (default 9091).
  Serves `/actuator/health`, `/actuator/health/readiness`, `/actuator/health/liveness` and `/actuator/prometheus`.
  Never expose it to the Internet. The public port answers 401 on `/actuator/*`.
- `/health` and `/health/ready` stay on the public port.

## Env vars
- `SENTRY_DSN`: empty means Sentry is off (local and tests). Set it from the secret store only.
- `PLUG_ENVIRONMENT`: reported as the Sentry environment.

## Metrics
- `plug.worker.lag{worker}`: request worker timer.
- `plug.sms.dead_lettered`: sms_outbox rows with status dead_lettered. Alert above 0.
- `plug.sms.oldest_pending_seconds`: age of the oldest queued SMS, 0 if none. Only with supplier messaging on.
- `plug.intent.fallback{reason}`: rules answered instead of the model. Reasons: breaker_open, timeout, error, empty_or_oversized, invalid_output.

## Scrape
`curl http://127.0.0.1:9091/actuator/prometheus` (Prometheus names: dots become underscores, for example `plug_sms_dead_lettered`).
Point Prometheus at the private address only.

## PII rules
- `send-default-pii` is false. `SentryScrubber` drops request body, cookies, query string, user and breadcrumbs.
- Only `User-Agent` and `X-Request-Id` headers are kept.
- Phone numbers, emails and bearer tokens are masked in messages and exception values.
- Never put a phone, email, token or request text in a log line or metric tag.
