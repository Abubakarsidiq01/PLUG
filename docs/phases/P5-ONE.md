# Phase 5 · iOS, trust, safety and account controls

[Person One](../OWNERSHIP.md) owns this work as a single developer. Prioritize the iOS experience and the services it requires. Use [the main checklist](P5-ONE.md) for state tokens and [the supporting checklist](archive/P5-TWO.md) for web and admin work. Run physical iPhone checks during [final verification](../FINAL_DEVICE_CHECKS.md).

Manual §27.6 requires working ratings, per-skill scores and a sustained badge. For G5, recover a deliberately broken request through the audited admin UI. Record the actor, reason, before and after states without direct database access.

## 0. Contract and existing work

Start with the [P5.S1 draft](../../contracts/proposals/p5/README.md). Verify the existing ADR-013 staff roles, MFA, revocation, consent history, audit protections and v1 score logic before extending them. Include report, block, suspension, notification, deletion, retention, flag and recovery operations. Version the score response and define ratings, per-skill thresholds, holds, disputes and badge reset rules. Keep the required pull request and CI checks in place before enabling any new operations.

The [local rating pilot](../../contracts/proposals/p5/README.md#local-rating-pilot) implements P5.S9 behind a switch. The pilot also supports owner moderation, one provider dispute per published review and the provider-only v2 score preview. Public rankings stay on v1. The [pilot history and risk signals](../../contracts/proposals/p5/README.md#review-signals-and-history) cover S10–S13 in part. Document and incident integrations, reliability evidence and broader abuse testing remain open. Keep S1 open until the remaining operations are reviewed. Use an isolated PostGIS database for the trust tests so a preview worker cannot race the test clock.

## 1. Environment

```sh
open ios/Plug.xcodeproj
tools/ios-test.sh unit
./backend/dev test contractTest
```

Use a disposable database for integration tests and the [pilot instructions](../../evidence/P4/ios/README.md) for a local service.

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [ ] **P5.S1** — Freeze the RBAC, report, block, suspension, audit, notification, deletion and feature-flag contracts.
- [ ] **P5.S2** — Implement admin authorization server-side with least privilege. No client-only admin checks anywhere.
- [ ] **P5.S3** — Implement immutable audit events for every manual mutation and every security-sensitive action, per §19.10.
- [ ] **P5.S4** — Implement report, block, supplier suspension and restricted-query controls, with safe recovery operations.
- [ ] **P5.S5** — Implement notification preferences, APNs events, account deletion and de-identification, and retention rules.
- [ ] **P5.S6** — Build the iOS Profile and Settings, privacy, notifications, report and block, support, and destructive-confirmation screens.
- [ ] **P5.S7** — Configure secure HTTP headers and CORS for web endpoints, and production WAF rules as web exposure increases.
- [ ] **P5.S8** — Implement step-up authentication for high-risk admin actions.

---
- [ ] **P5.S9** — Accept one rating per completed request from its customer. Support an optional written review.
- [ ] **P5.S10** — Compute all five server-side score components and recency weights on completion and on schedule.
- [ ] **P5.S11** — Show per-skill scores only from five completed jobs for that skill.
- [ ] **P5.S12** — Audit badge grants and removals. Test the full continuous hold and re-earn period.
- [ ] **P5.S13** — Detect trading rings and unusual velocity. Hold suspect scores for review.
- [ ] **P5.S14** — Preserve disputed ratings for human review and record decisions.
- [ ] **P5.S15** — Apply the report, block and suspension workflow to profiles and reviews.

## 3. Owner checkpoints

Review the API and audit schemas. Verify the admin and mobile designs against the shared fixtures. Use separate authorized and forbidden sessions for recovery and denial tests. Compare the displayed history to the recorded events.

---

## 4. Tests that must pass

- [ ] Admin IDOR and RBAC tests across every admin resource.
- [ ] Every admin write requires a reason and produces an audit event.
- [ ] Blocked and suspended entities behave consistently across every surface.
- [ ] Account deletion revokes sessions and de-identifies data per the retention rule.
- [ ] Restricted and illegal-intent controls are active and audited.
- [ ] Step-up authentication is required for high-risk actions.
- [ ] Security headers verified from outside, on staging.

Verify with:

```bash
./backend/dev test contractTest
tools/ios-test.sh unit
tools/ios-test.sh ui
```

---

## 5. Gate G5 — what the reviewer checks

- [ ] Admin IDOR and RBAC tests pass.
- [ ] Every admin write requires a reason and creates audit evidence.
- [ ] Blocked and suspended entities behave consistently.
- [ ] Delete-account behaviour is verified end to end.
- [ ] Restricted and illegal-intent controls are active.
- [ ] No direct database recovery procedure is used during normal operations.

---

## 6. Exit criteria — what is true when this phase is over

- [ ] A deliberately broken request is found and recovered entirely through the admin console.
- [ ] The audit trail shows actor, reason, before, after and timestamp for every action taken.
- [ ] A forbidden role is denied both in the interface and at the API.
- [ ] Account deletion is demonstrated and verified.
- [ ] `PROJECT_STATE.json` carries a signed `G5` entry.

---

## 7. Evidence to commit before the gate

Store everything under `evidence/P5/`:

- [ ] `ios/` — one screenshot per required state from the matrix in §12,
      on a real device, at default and largest Dynamic Type
- [ ] `failures/` — at least one deliberate failure, recovered, recorded
- [ ] `a11y/` — VoiceOver walkthrough of the primary flow
- [ ] `logs/` — the request ID from the connected checkpoint, in the backend log
- [ ] The correlation ID from the connected checkpoint, quoted in the tracker

---

## 8. Closing the phase

1. Run the audit prompt from §8.4 of the manual against your surface.
2. Fix or formally except every critical and high finding. An exception needs an
   owner, a mitigation and an expiry date.
3. Recover the staging request through the audited UI using separate sessions.
4. Record outstanding physical checks in the final verification checklist. Keep G5 open until all required evidence exists.
5. Record the owner's G5 decision, evidence and limitations in PROJECT_STATE.json only when verified. Update next actions as development proceeds.

## 9. Handoff

Read PROJECT_STATE.json and the current phase checklist. Record verification, limitations and outstanding work in the pull request.

## Account safety pilot

OpenAPI 0.10.0 covers reports, blocks, notification choices and visibility. For local testing migrate through V28, enable requests v2 and the provider inbox, and set `PLUG_ACCOUNT_SAFETY_ENABLED=true` on the backend and `PLUG_ACCOUNT_SAFETY_ENABLED=YES` on Debug iOS. Leave off for public use.

- From an in-app offer or provider inbox item, open Report or block. Reporting records a private case. The reporter sees a receipt. A report does not take action against the other person. Owners review unresolved cases at `/admin/reports`.
- Block a counterpart. Verify no new match in either direction, no pending reservation, no revived offer after unblocking and no change to a confirmed booking. Use Settings → Blocks on this iPhone to reopen a saved reference. Only the current account's opaque references and dates are kept in this device's Keychain. A complete cross-device block list still needs a contract.
- Settings does not offer server notification preferences while remote alerts are unavailable; the API keeps them, and new accounts start with optional categories off. No SMS, Scout enrollment, APNs authorization or remote delivery is triggered. Profile visibility is available to providers only.
- Disable the switches to stop new writes. Existing privacy and block decisions continue to filter matching. Never roll back to a matcher that ignores these decisions while accounts depend on them.

Before rollout, verify case handling on staging, review retention and deletion of reports, saved references and settings, and verify APNs and the cancellation flows on physical devices. Keep G5 open.

### Owner report review

Enable `PLUG_ACCOUNT_SAFETY_ENABLED=true` on the local web console and backend. Use a verified owner session and an isolated staff mailbox. The console lists the oldest 50 open reports without participant IDs. Treat submitted details as untrusted. Enter the outcome and a reason without contact details, request approval and confirm using the emailed token. The token is tied to the session, case, revision, reason and outcome for five minutes. Rating and report approvals share one outstanding token per owner.

Compare the receipt with the audited event. Check the actor, event ID, reason, time and state change. Refresh the queue and verify the report has left it. Confirm that a staff reader cannot see the evidence. Closing a report leaves blocks, provider standing and bookings unchanged. The G5 broken-request recovery drill remains separate.

Run `./backend/dev databaseTest --tests '*TrustScoreTest'` against a disposable PostGIS database. Run `pnpm --filter @plug/web test:e2e phase2-staff-console` for the browser scenarios. These use an in-memory mailbox and a fixture API respectively.

### Retry a stalled request

The recovery pilot uses OpenAPI 0.12.0 and migration V29. Enable `PLUG_REQUEST_RECOVERY_ENABLED=true` on the backend and console, with requests v2 enabled. The default is off. Disabling it removes the console entry and denies routing recovery. Existing audit rows and routing outcomes remain intact.

From **Recovery**, choose a submitted request that has stalled for at least 30 seconds. The queue excludes existing matches and seed work. Retry ends at the earlier of request expiry and five minutes after creation. Select the retry, explain the interruption without personal data and request a one-time approval. Confirm with the staff mailbox token. Refresh on conflict. Never retry a canceled request or extend the deadline.

An owner should see the receipt with the actor, reason, transition, time, event ID and trace. A routed request may progress immediately when workers run. Where there is no coverage, normal routing expires the request. Verify the actual recipient count and that an identical replay creates no additional work.

For a local rehearsal, install the web workspace and Playwright Chromium. Run these from the repository root with Docker and Java 21 available.

```sh
pnpm --filter @plug/web build
node tools/local-recovery-drill.mjs
```

The drill pauses the request worker only on a new local API with disposable PostGIS and development mail. It creates separate customer, provider, owner and staff accounts. The staff reader must be denied and the owner must recover the request through the console. Check the customer status and provider inbox using the API. Retain only the synthetic audit receipt. Run the staging checkpoint separately before accepting G5.

### Internal account retirement

The internal member deletion transaction revokes sessions, removes identities, preferences and request replay data, stops active Scout work and retires the provider profile. V30 permits an absent service location only on a retired, non-accepting profile. Historical score and booking references remain intact. The provider console excludes retired profiles. The session and deletion success events roll back with the transaction.

Keep public deletion unavailable pending the verified-channel challenge, handling of active bookings, historical de-identification, retention review and restore reconciliation. No cleanup deadline has been approved for production.

### Local retention review

V32 adds read-only [retention review counts and pilot targets](../legal/retention-pilot.md). Deletion rollback leaves no history review entry. A closed case without an audit timestamp needs immediate review. The view does not purge history, apply a hold, expire backups or complete a consumer request.
