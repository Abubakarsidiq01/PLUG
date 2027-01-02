# Staging on Fly.io and Neon (plan row B1)

Prepared, not deployed. Files: `backend/Dockerfile`, `.dockerignore` (repository root), `backend/fly.toml`. Every step below needs the owner. Prices change: recheck before paying.

## Owner steps, in order

1. Create a Neon project in a US region on the Launch plan, **Postgres 16**. In project settings turn scale-to-zero off and set the history window to 7 days (the default on paid plans is 1 day).
2. Two database roles (see "Database roles" below): the migration role is the project's owner role; the app role `plug_app` is created with SQL.
3. `fly apps create <name>`, then put that name in `fly.toml` (`app`).
4. Set the secrets listed under "Environment variables". Never write values into a file or chat: run `fly secrets import`, paste `NAME=value` lines, then Ctrl-D, so values stay out of shell history.
5. From the repository root: `fly deploy . --config backend/fly.toml` (the image needs `contracts/`; UNVERIFIED with flyctl). Flyway runs at app start with the migration role (staging profile), so the first deploy applies every migration to Neon. That is a migration on a shared database: approve it first. Then run `tools/db-grants.sql` a second time.
6. `fly status`, then check the Fly health check passes on `/health/ready` (database `UP`, migrations `UP`). `/health/ready` rejects requests that carry `X-Forwarded-*`, so a public curl is denied by design; use `fly ssh console` and curl `127.0.0.1:8080/health/ready`. `curl https://<app>.fly.dev/health` works publicly.

## Database roles

The app role reads and writes rows. It cannot create, alter, drop or truncate, and cannot touch the migration history. Roles made in the Neon Console, API or CLI join `neon_superuser` (all data, create roles and databases), so **create the app role with SQL** ([neon.com/docs/manage/roles](https://neon.com/docs/manage/roles), read 2026-12-29).

The migration role is the owner role Neon makes with the project (it owns the database, so it can run migrations and `CREATE EXTENSION postgis`). Connect with `psql` (direct host, not pooled) as that role. Do not use the Neon SQL Editor for passwords: it keeps history.

```
CREATE ROLE plug_app LOGIN;
\password plug_app
\set app_role plug_app
\i tools/db-grants.sql
```

Or in one line: `psql "host=<direct host> dbname=<db> user=<owner role> sslmode=verify-full sslrootcert=system" -v app_role=plug_app -f tools/db-grants.sql`. Run it before the first deploy (so new tables are granted automatically) and again after it (to lock the migration history). Run it again after any restore.

Without a local `psql`, run the same commands in the `postgis/postgis:16-3.5` image.

This separation limits what a bug in a query can do. The running app still holds the migration password, because Flyway runs at start.

## Database TLS

Use `verify-full` everywhere (this settles the difference with `staging-deployment.md`):

`jdbc:postgresql://<host>/<db>?sslmode=verify-full&sslfactory=org.postgresql.ssl.DefaultJavaSSLFactory`

`sslfactory` makes the driver trust Java's public certificate list instead of looking for `~/.postgresql/root.crt`, which the image does not have. UNVERIFIED against Neon: never run.

## Launch flags

Set in `fly.toml` `[env]` (not secret). The code default for each `false` default below would hide the feature.

| Flag | Value | Why |
| --- | --- | --- |
| `PLUG_REQUESTS_V2_ENABLED` | `true` | Default `false`. Without it the asks, providers and offers routes do not exist. |
| `PLUG_PROVIDER_INBOX_ENABLED` | `true` | Default `false`. Selection, reservation and booking messages. |
| `PLUG_LIVE_CHECKS_ENABLED` | `true` | Default `false`. Place questions. |
| `PLUG_RATINGS_ENABLED` | `true` | Default `false`. Matches the demo. |
| `PLUG_ACCOUNT_SAFETY_ENABLED` | `true` | Default `false`. Block, report, privacy settings. |
| `PLUG_REQUEST_RECOVERY_ENABLED` | `false` | Admin recovery route, not needed for a private test. |
| `PLUG_NEIGHBORS_ENABLED` | `false` | Stays off until the neighbor list in PROJECT_STATE.json is closed. |
| `PLUG_SUPPLIER_MESSAGING_ENABLED` / `_DELIVERY` | `false` / `off` | Sends SMS; not approved. |
| `PLUG_IDENTITY_PHONE_DELIVERY` | `none` | Phone sign-in off; spending not approved. |
| `PLUG_APNS_ENABLED` | `false` | Needs a paid Apple account and a key. |
| `PLUG_STAFF_MAIL_DELIVERY` | `none` | No mail account yet. Staff sign-in is refused, so reports cannot be reviewed in the console until Resend is set up. |

`PLUG_VERIFIED_OUTCOMES_ENABLED` defaults to `true`; leave it.

## Environment variables

Fixed in `fly.toml`: `SPRING_PROFILES_ACTIVE=staging`, `PLUG_BIND_ADDRESS=0.0.0.0` (default 127.0.0.1 would fail the health check) and the flags above. Do not set `PLUG_ENVIRONMENT`: the staging profile already sets `plug.environment` to `staging`, and the server refuses to start with that profile and any other value, because the value also controls safety checks.

Required secrets:

- `PLUG_DATABASE_URL`, `PLUG_DATABASE_USER` (`plug_app`), `PLUG_DATABASE_PASSWORD`
- `PLUG_MIGRATION_DATABASE_URL`, `PLUG_MIGRATION_DATABASE_USER`, `PLUG_MIGRATION_DATABASE_PASSWORD`
- `PLUG_IDENTITY_PEPPER`: `openssl rand -base64 48`. Permanent. Store it in the password manager and one offline copy first.
- `PLUG_APPLE_CLIENT_ID`: the app's bundle id.
- `ANTHROPIC_API_KEY`: required while `PLUG_REQUESTS_V2_ENABLED` is `true`. Set a spending limit in the Anthropic console and update the privacy notice first.

The staging profile also refuses to start with `PLUG_REQUESTS_V2_ENABLED` off, while offers or chat are on without `PLUG_ACCOUNT_SAFETY_ENABLED=true`, or with `PLUG_DEMO_SUPPLIERS_ENABLED=true` (off by default there).

Optional: `PLUG_ANTHROPIC_MODEL`, `PLUG_INTENT_DAILY_LIMIT` (most paid model calls in a day, 2000 if not set), `PLUG_INTENT_DAILY_LIMIT_PER_NETWORK` (the same for one caller network, an IPv4 /24 or IPv6 /48, 200 if not set; over either limit new asks answer 429 and create nothing, so if the client address below is wrong, 200 calls stop asks for everyone), `PLUG_GOOGLE_SERVER_CLIENT_ID` (needed for Google and "email" sign-in), `PLUG_GOOGLE_IOS_CLIENT_ID` (also checks that a Google token came from the PLUG app), `SENTRY_DSN`. The SMS, mail, APNs and supplier variables stay unset while their flags are off.

### Client address (set, check on the deployed app)

Caller limits behind a proxy: with nothing set, everyone behind Fly's proxy shares one set of limits. `fly.toml` sets `PLUG_CLIENT_ADDRESS_HEADER=Fly-Client-IP`. The server then takes the caller's address from that header when it holds exactly one valid IP address, and otherwise from the connection. Fly's documentation (https://fly.io/docs/networking/request-headers/) says its proxy adds the header with the address it saw. It does not say that Fly replaces a `Fly-Client-IP` the caller sent, so that is unverified. Before public use, check on the deployed app:

1. Send 31 invalid sign-ins to `/v1/auth/google` within a minute from one network, each with a made-up `Fly-Client-IP` from a different network (`198.51.1.7`, `198.51.2.7` and so on, because this limit counts a whole /24). The last must be 429. If it is not, callers can forge their address: remove the line from `fly.toml` and deploy again.
2. Straight after, send one from another network. It must not be 429.

Traffic that reaches the app without Fly's proxy, such as Fly's private network, can write the header itself, so keep untrusted apps out of that Fly organization. If another proxy, such as a CDN, is put in front of Fly, the header holds that proxy's address and callers share limits again. `PLUG_TRUSTED_PROXIES` is separate: it lists exact addresses, such as the staff console's web server, whose last `X-Forwarded-For` entry is believed. While `PLUG_CLIENT_ADDRESS_HEADER` is set, never list Fly's own proxy there: a caller who makes the header unusable, for example by sending it twice, would then have their own `X-Forwarded-For` believed and could choose their address.

### Database connections

Each server opens up to 12 connections: 10 in the main pool and 2 in a separate pool that only counts rate limits (`plug-limits`). Flyway also connects as the migration role at start. Keep the database connection limit above 12 for each server, plus room for migrations, backups and `psql`. During a deploy the old and new servers can overlap, so allow for two.

Prometheus metrics are on the private management port 127.0.0.1:9091 (`/actuator/prometheus`); `fly.toml` does not publish it, so reach it with `fly ssh console`. See `observability.md`.

## Rollback

`fly releases`, then `fly deploy --image <previous image>`. Never edit or delete applied migrations. Database restore uses Neon instant restore or our encrypted dumps, only under a separately approved recovery step (see `database-restore.md`).

## Cost

About $26-29 per month (Fly shared-cpu-1x 1 GB always on, plus Neon Launch). Neon bills by usage (Launch: $0.106 per CU-hour, $0.35 per GB-month, history $0.20 per GB-month, read 2026-12-29), so it varies; 0.25 CU always on is about $19. Fly shared-cpu-1x 1 GB in `iad` is $6.70 per month (fly.io/docs/about/pricing, read 2026-12-29).

## Evidence

With a standing HTTPS URL, G1 evidence can be captured without a tunnel. Only the owner signs a gate.
