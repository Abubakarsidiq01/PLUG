# Staging on Fly.io and Neon (plan row B1)

Prepared, not deployed. Files: `backend/Dockerfile`, `backend/.dockerignore`, `backend/fly.toml`. Every step below needs the owner. Prices change: recheck before paying.

## Owner steps, in order

1. Create a Neon project in a US region on the Launch plan. Migration V1 runs `CREATE EXTENSION postgis`, so the role that migrates must be allowed to create it. In project settings turn scale-to-zero off.
2. Create two Neon roles: an app role (`PLUG_DATABASE_*`) and a migration role (`PLUG_MIGRATION_DATABASE_*`). JDBC URLs look like `jdbc:postgresql://<host>/<db>?sslmode=require`. Use the direct (non-pooled) host for the migration URL.
3. `cd backend && fly apps create <name>`, then put that name in `fly.toml` (`app`).
4. Set secrets, one `fly secrets set NAME=value` per row below. Never write values into a file or chat.
5. `fly deploy` from `backend/`. Flyway runs at app start with the migration role (staging profile), so the first deploy applies every migration to Neon. That is a migration on a shared database: approve it first.
6. `fly status`, then check the Fly health check passes on `/health/ready` (database `UP`, migrations `UP`). `/health/ready` rejects requests that carry `X-Forwarded-*`, so a public curl is denied by design; use `fly ssh console` and curl `127.0.0.1:8080/health/ready`. `curl https://<app>.fly.dev/health` works publicly.

## Environment variables (names only)

Fixed in `fly.toml`: `SPRING_PROFILES_ACTIVE=staging`, `PLUG_BIND_ADDRESS=0.0.0.0` (default 127.0.0.1 would fail the health check).
Required secrets: `PLUG_DATABASE_URL`, `PLUG_DATABASE_USER`, `PLUG_DATABASE_PASSWORD`, `PLUG_MIGRATION_DATABASE_URL`, `PLUG_MIGRATION_DATABASE_USER`, `PLUG_MIGRATION_DATABASE_PASSWORD`, `PLUG_JWT_ISSUER`, `PLUG_JWT_AUDIENCE`, `PLUG_IDENTITY_PEPPER`, `PLUG_APPLE_CLIENT_ID`.
Optional, off or empty by default: `ANTHROPIC_API_KEY`, `PLUG_ANTHROPIC_MODEL`, `PLUG_GOOGLE_SERVER_CLIENT_ID`, `PLUG_IDENTITY_PHONE_DELIVERY`, `PLUG_PHONE_DAILY_LIMIT`, `PLUG_PHONE_MONTHLY_LIMIT`, `PLUG_SMS_ACCOUNT_SID`, `PLUG_SMS_AUTH_TOKEN`, `PLUG_SMS_MESSAGING_SERVICE_SID`, `PLUG_SMS_FROM_NUMBER`, `PLUG_SMS_TERMS_URL`, `PLUG_SMS_SUPPORT_CONTACT`, `PLUG_PUBLIC_WEBHOOK_URL`, `PLUG_SUPPLIER_MESSAGING_ENABLED`, `PLUG_SUPPLIER_MESSAGING_DELIVERY`, `PLUG_SUPPLIER_PHONE_KEY`, `PLUG_STAFF_MAIL_DELIVERY`, `RESEND_API_KEY`, `PLUG_STAFF_MAIL_FROM`, `PLUG_STAFF_CONSOLE_URL`, `PLUG_STAFF_OWNER_EMAIL`, `PLUG_APNS_ENABLED`, `PLUG_APNS_ENVIRONMENT`, `PLUG_APNS_TOKEN_KEY`, `PLUG_TRUSTED_PROXIES`, feature flags (`PLUG_REQUESTS_V2_ENABLED`, `PLUG_PROVIDER_INBOX_ENABLED`, `PLUG_RATINGS_ENABLED`, `PLUG_REQUEST_RECOVERY_ENABLED`, `PLUG_ACCOUNT_SAFETY_ENABLED`, `PLUG_LIVE_CHECKS_ENABLED`, `PLUG_PLACE_WEB_FEED_URL`).
Optional secret `SENTRY_DSN` (empty means Sentry is off) and `PLUG_ENVIRONMENT` (Sentry environment label). Prometheus metrics are on the private management port 127.0.0.1:9091 (`/actuator/prometheus`); `fly.toml` does not publish it, so reach it with `fly ssh console`. See `observability.md`.

## Rollback

`fly releases`, then `fly deploy --image <previous image>`. Never edit or delete applied migrations. Database restore uses Neon point-in-time restore (7 days on Launch), only under a separately approved recovery step (see `database-restore.md`).

## Cost

About $26-29 per month (Fly shared-cpu-1x 1 GB always on, plus Neon Launch). Neon bills by usage, so it varies. Figures came from page summaries.

## Evidence

With a standing HTTPS URL, G1 evidence can be captured without a tunnel. Only the owner signs a gate.
