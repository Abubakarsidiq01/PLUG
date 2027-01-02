# Observability (backend)

## Ports
- Public API: `PLUG_BIND_ADDRESS` (default 127.0.0.1), port 8080.
- Management: `PLUG_MANAGEMENT_ADDRESS` (default 127.0.0.1), `PLUG_MANAGEMENT_PORT` (default 9091).
  Serves `/actuator/health`, `/actuator/health/readiness`, `/actuator/health/liveness` and `/actuator/prometheus`.
  Never expose it to the Internet. The public port answers 401 on `/actuator/*`.
- `/health` and `/health/ready` stay on the public port.

## Env vars
- `SENTRY_DSN`: empty means Sentry is off (local and tests). Set it from the secret store only.
- Sentry environment: `plug.environment`, which the staging profile sets. Do not set `PLUG_ENVIRONMENT` there.

## Metrics
- `plug.worker.lag{worker}`: request worker timer.
- `plug.sms.dead_lettered`: sms_outbox rows with status dead_lettered. Alert above 0.
- `plug.sms.oldest_pending_seconds`: age of the oldest queued SMS, 0 if none. Only with supplier messaging on.
- `plug.intent.fallback{reason}`: the model did not answer. The rules answered instead for breaker_open and error (no connection, or a provider 5xx). For the others, asks got 429 and created nothing, and only skill proposals used the rules: timeout, rejected (a provider 4xx, which includes a bad key and the provider's own rate limit), invalid_output, daily_cap (the `PLUG_INTENT_DAILY_LIMIT` paid calls for the day are used, or a count could not be read), network_cap (one caller network used its `PLUG_INTENT_DAILY_LIMIT_PER_NETWORK`) and busy (8 model calls were already running). Alert on any daily_cap: ten networks at their full share can use up the whole day, and then every ask is refused. Alert on rejected or timeout staying above 0 for 5 minutes: asks are being refused.

## Scrape
`curl http://127.0.0.1:9091/actuator/prometheus` (Prometheus names: dots become underscores, for example `plug_sms_dead_lettered`).
Point Prometheus at the private address only.

## PII rules
- `send-default-pii` is false. `SentryScrubber` drops request body, cookies, query string, user and breadcrumbs.
- Only `User-Agent` and `X-Request-Id` headers are kept.
- Phone numbers, emails and bearer tokens are masked in messages and exception values.
- Never put a phone, email, token or request text in a log line or metric tag.
