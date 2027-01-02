# Owner launch checklist (private staging)

Nothing is deployed and nothing here is approved yet. Do the steps in order. "Check first" means the
price was not verified: read it on the vendor's page before paying. Never paste a secret into chat or a file
in the repository. Prices read 2026-12-29.

## 1. Before opening any account

1. Make a password manager vault for PLUG. Turn on two-factor sign-in for every account below.
2. Decide where one offline copy of the keys lives, and who opens it if you are away. Today you are the only holder.

## 2. Accounts and cost

| Account | Needed for | Cost |
| --- | --- | --- |
| Fly.io | Runs the API | about $6.70 a month (1 GB, always on) |
| Neon (Launch) | Database | usage based, about $19 a month at 0.25 CU always on, plus storage $0.35 and history $0.20 per GB |
| Apple Developer Program | Sign in with Apple, a real iPhone, TestFlight, push | yearly fee, check first |
| Google Cloud | Google and "email" sign-in | basic sign-in has no charge as far as we know, check first |
| Anthropic API | Safety check and reading of asks. The deployed server does not start without it | pay per use; set a monthly spend limit |
| Domain and web host (needed for the app's Terms and Privacy links) | Legal pages | check first |
| Resend (later) | Staff sign-in mail, needed to review reports | check first |
| Twilio (later, off) | Phone sign-in, limit $10 a month, not approved | check first |

Set a spending limit or billing alert on Neon, Anthropic and Fly where the vendor offers one.

## 3. Make and store the secrets (before the first deploy)

1. `openssl rand -base64 48` makes `PLUG_IDENTITY_PEPPER`. Store it in the vault and offline. It is permanent:
   lose or change it and no one can sign back in to their account.
2. `brew install age`, then `age-keygen -o plug-backup.key`. Store the key file in the vault and offline.
3. The two database passwords, when you make the roles (step 4).
4. Later, only if used: `ANTHROPIC_API_KEY`, `RESEND_API_KEY`, `SENTRY_DSN`, `PLUG_APNS_TOKEN_KEY`, `PLUG_SUPPLIER_PHONE_KEY`.

## 4. Database

Follow `fly-neon-staging.md`: Postgres 16, US region, history window 7 days, `plug_app` created with SQL,
`tools/db-grants.sql` run before and after the first deploy, TLS `verify-full`.

## 5. Google and Apple sign-in

Details: `auth-provider-setup.md`.

1. Google: consent screen and support contact, an iOS OAuth client for `com.abubakarsidiq01.plug.app101`, and a
   Web OAuth client. The web client id is `PLUG_GOOGLE_SERVER_CLIENT_ID` on Fly.
2. Apple: join the program, turn on Sign in with Apple for that bundle id, set `PLUG_APPLE_CLIENT_ID`
   to the bundle id, and select the team in Xcode.
3. Put the app values in the git-ignored `ios/Plug/Resources/Local.xcconfig`.

## 6. Legal, before anyone outside the team uses it

1. Have a lawyer read the Terms, Privacy and Support drafts in `docs/legal/`.
2. Privacy must say: AI reads asks (before any API key is set), Apple Maps gets the search area, deleted
   accounts stay in backups for up to 30 days, how to delete an account.
3. Publish the pages at a real address.
4. App Store privacy answers must match `ios/Plug/Resources/PrivacyInfo.xcprivacy`, including what the Google
   sign-in library declares. The app asks Apple for your full name but does not use it: drop that or use it.

## 7. Go, in this order

1. Code finished and merged: account deletion, client-address setting for rate limits, `PLUG_REAPPLY_DELETIONS`.
2. Say yes, in the session, to the deploy and to the first migration.
3. `fly-neon-staging.md`: create the app, set secrets, deploy, run the grants again, check health.
4. Take a first backup and run the restore check (`database-restore.md`). Do this before any real user.
5. Check from two networks that one person hitting a limit does not block the other.
6. Test on a real iPhone. Then invite testers.

## Still open

No automatic backup schedule, no alerts, one holder for every key, no container scan.
