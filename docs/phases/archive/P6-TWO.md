# P6 · Beta hardening and release readiness · web, admin and QA

[Person One](../../OWNERSHIP.md) owns both the [main](../P6-ONE.md) and [supporting](P6-TWO.md) checklists. Use the main checklist for state tokens. Read PROJECT_STATE.json and manual §27.7 before starting. Retain Windows CI coverage and [physical device verification](../../FINAL_DEVICE_CHECKS.md).

**Outcome this phase must reach**
Backup restore proven, rollback rehearsed, load and dependency-failure drills passed, the full security and accessibility sweep clean, and zero open critical or high findings without a dated exception.

**Why it matters**
This is the phase that decides whether the beta is a product or a demonstration. Everything here is a drill, and a drill that has not been run has not passed.

---

## 0. Before any code — the contract

Review the merged contract before any changes. Limit changes to versioned corrections found during hardening. Merge corrections through a checked pull request before implementation.

## 1. Local verification

```sh
pnpm --filter @plug/web typecheck
pnpm --filter @plug/web lint
pnpm --filter @plug/web test:e2e
```

Keep local fixtures separate from staging and release evidence.

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [x] **P6.S1** — Run the full Playwright E2E suite across every supported desktop and mobile viewport; eliminate all horizontal overflow.
- [x] **P6.S2** — Run broken-link checks, functional navigation, mobile menu, clickable logo, tel and mailto links, footer and custom 404 checks.
- [ ] **P6.S3** — Run Lighthouse and Core Web Vitals review, image compression review, alt-text audit and JavaScript bundle review for the public site.
- [x] **P6.S4** — Finish dynamic page titles, meta descriptions, the Open Graph image, `sitemap.xml`, `robots.txt` and canonical metadata.
- [ ] **P6.S5** — Ensure admin and private routes are noindex and cannot leak protected content into static or client output.
- [x] **P6.S6** — Implement cookie consent only for non-essential trackers actually in use; avoid a meaningless banner where consent is not required.
- [ ] **P6.S7** — Run OWASP ZAP and browser security checks, dependency and SCA scans, secret checks and exposed-file checks. File every finding.
- [ ] **P6.S8** — Run form spam and validation tests, success and error feedback tests, and analytics event verification without sensitive content.
- [ ] **P6.S9** — Review all public copy for fake metrics, fake reviews, placeholders, vague buzzwords and unsupported claims.

---

Local verification on December 19, 2026 covered [192 Playwright checks and a local Lighthouse comparison](../../../evidence/P6/web-readiness.md) on mobile, tablet and desktop. The metadata and link checks also passed against an isolated build with an HTTPS example origin. See [web configuration](../../../web/README.md#public-metadata). Field performance remains open. Confirm the approved origin on the public deployment before launch.

## 3. Owner review

Run each failure drill in §29. Review the results, accessibility evidence and unresolved risks before the release decision.

## 4. Tests that must pass

- [ ] Load test at expected beta traffic and at three times expected traffic.
- [ ] Webhook burst test.
- [ ] Database saturation and slow-query test.
- [ ] Queue backlog and poison-message test.
- [ ] Dependency failure and circuit-breaker test for Twilio, the model provider and Places.
- [ ] Backup restore drill with measured RPO and RTO.
- [ ] Rollback rehearsal with a real deployment.
- [ ] Full accessibility sweep on both surfaces.
- [ ] Full external security scan.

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

## 5. Gate G6 — what the reviewer checks

- [ ] Any unresolved critical or high security finding without an approved, dated mitigation blocks release.
- [ ] Any false booking, false Confirmed or false NOW truth state blocks release.
- [ ] Backup restore not proven blocks release.
- [ ] Any critical auth, IDOR or rate-limit failure blocks release.
- [ ] A production secret exposed to the frontend, the repository or a log blocks release.
- [ ] A core user journey crash or unrecoverable error blocks release.
- [ ] A broken legal or privacy path blocks release.
- [ ] Material mobile overflow or an inaccessible primary action on web blocks release.
- [ ] No rollback path for the release candidate blocks release.

---

## 6. Exit criteria — what is true when this phase is over

- [ ] Every drill in §29 has been run and recorded.
- [ ] Restore and rollback are proven, with measured numbers.
- [ ] Both surfaces pass accessibility and security sweeps.
- [ ] The TestFlight build is ready with accurate privacy disclosures.
- [ ] `PROJECT_STATE.json` carries a signed `G6` entry.

---

## 7. Evidence to commit before the gate

Store everything under `evidence/P6/`:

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
3. Use separate authorized and denied sessions for the staging checkpoint. Record the server outcomes, correlation IDs and actual tester.
4. Record G6 in `gate_log` only after the owner decision. Include evidence, limitations and any dated exceptions.
5. Update the state and next actions for the one-zone beta after G6 passes.

**Watch:** The temptation at this gate is to accept a finding “for now” without a date. An exception without an expiry is not an exception; it is a decision to ship the problem permanently.

---

## 9. Contributor handoff

Read `PROJECT_STATE.json` and confirm the current phase, step, owner and next
accepted task before making changes. Propose contract changes before adding fields, endpoints, enums or error
codes. Record verification, outstanding work and assumptions in the PR.
Follow [the contributor workflow](../../CONTRIBUTOR_WORKFLOW.md).
