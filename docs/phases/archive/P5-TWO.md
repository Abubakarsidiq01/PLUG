# Phase 5 · Admin, web and verification

[Person One](../../OWNERSHIP.md) owns this work as a single developer. Prioritize the iOS experience and the services it requires. Use [the main checklist](../P5-ONE.md) for state tokens and [the supporting checklist](P5-TWO.md) for web and admin work. Run physical iPhone checks during [final verification](../../FINAL_DEVICE_CHECKS.md).

Manual §27.6 requires working ratings, per-skill scores and a sustained badge. For G5, recover a deliberately broken request through the audited admin UI. Record the actor, reason, before and after states without direct database access.

## 0. Contract and existing work

Start with the [P5.S1 draft](../../../contracts/proposals/p5/README.md). Verify the existing ADR-013 staff roles, MFA, revocation, consent history, audit protections and v1 score logic before extending them. Include report, block, suspension, notification, deletion, retention, flag and recovery operations. Version the score response and define ratings, per-skill thresholds, holds, disputes and badge reset rules. Keep the required pull request and CI checks in place before enabling any new operations.

## 1. Environment

```sh
npm --prefix web run dev
npm --prefix web run typecheck
npm --prefix web run lint
npm run test:contracts
```

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [ ] **P5.S1** — Own the admin web experience for the Live Request Inspector, Business Management, NOW Monitor, Messaging Monitor, Reports and Moderation, and feature flags.
- [ ] **P5.S2** — Implement web error boundaries, loading, empty and error states, responsive behaviour and accessible form controls throughout.
- [ ] **P5.S3** — Write Playwright tests for admin login, forbidden role, the report flow, suspension, the recovery-reason requirement, deep links and destructive confirmation.
- [ ] **P5.S4** — Implement the public support, privacy and terms pages, and ensure navigation and footer links are complete.
- [ ] **P5.S5** — Run broken-link, axe accessibility, responsive overflow and security-header checks against staging.
- [ ] **P5.S6** — Audit the records and confirm that every mutation shows actor, reason, before, after and timestamp.

---
- [ ] Build score history, review holds, ring detection and badge review screens.
- [ ] Cover rating submission, disputes and denial of provider review edits with Playwright.
- [ ] Include fixtures for new, scored, verified, badge removed and held states.
- [ ] Review score explanations and accessibility.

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

```powershell
pnpm --filter @plug/web typecheck
pnpm --filter @plug/web lint
pnpm --filter @plug/web test:unit
pnpm --filter @plug/web test:e2e
bru run tests/api --env staging
bru run tests/api/abuse --env staging
curl.exe -sI https://staging.plug.app | Sort-Object    # security headers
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

- [ ] `web/` — one screenshot per required state from the matrix in §12,
      Playwright-captured at 360, 768 and 1280 px
- [ ] `failures/` — at least one deliberate failure, recovered, recorded
- [ ] `a11y/` — axe report with zero serious or critical issues
- [ ] `security/` — dependency scan, header check, forbidden-role test, abuse suite output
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
