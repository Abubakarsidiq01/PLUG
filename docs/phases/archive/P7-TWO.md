# P7 · One-zone beta launch · web, admin and QA

[Person One](../../OWNERSHIP.md) owns both the [main](../P7-ONE.md) and [supporting](P7-TWO.md) checklists. Use the main checklist for state tokens. Read PROJECT_STATE.json and manual §27.8 before starting. Retain Windows CI coverage and [physical device verification](../../FINAL_DEVICE_CHECKS.md).

**Outcome this phase must reach**
The daily smoke transaction passes, every incident has a runbook and an owner, no silent database edits occur, and expansion happens only on evidence.

**Why it matters**
A beta is an operating discipline, not a launch event. This phase is about what happens every day, and about resisting the pull to expand before the first zone actually works.

---

## 0. Before any code — the contract

Review the merged contract before any changes. Keep the beta operational. Version any required corrections. Merge corrections through a checked pull request before implementation.

## 1. Local verification

```sh
pnpm --filter @plug/web typecheck
pnpm --filter @plug/web lint
pnpm --filter @plug/web test:e2e
```

Run the [daily local rehearsal](../../runbooks/daily-review.md) with `./tools/local-beta-check.sh`. Keep local fixtures separate from staging and release evidence.

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [ ] **P7.S1** — Own tester and supplier communication logs, qualitative feedback, bug reproduction and web and admin defects.
- [ ] **P7.S2** — Run the daily Playwright public-web smoke and the admin workflow smoke.
- [ ] **P7.S3** — Check broken links, support routes, legal pages, analytics and public status messaging after every web deployment.
- [ ] **P7.S4** — Review supplier response copy and customer confusion; create tickets with evidence rather than making silent fixes.
- [ ] **P7.S5** — Update the issue tracker with reproducible steps, severity, screenshots or log IDs, and the affected phase and contract.
- [ ] **P7.S6** — Run the daily and weekly go/no-go review. Person One remains the final technical release owner.

---

## 3. Owner review

Review incidents, smoke results and the go/no-go decision daily. Review metrics and expansion eligibility weekly.

## 4. Tests that must pass

- [ ] Daily smoke transaction, end to end, on a real device.
- [ ] Daily web and admin Playwright smoke.
- [ ] Weekly random audit of completed requests against supplier reality.
- [ ] Weekly consent and STOP audit.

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

## 5. Gate G7 — what the reviewer checks

- [ ] Consent and STOP audits pass.
- [ ] Every critical incident has a runbook and an owner.
- [ ] No silent direct database edits have occurred.
- [ ] Metrics and events are complete enough to make decisions from.
- [ ] Security alerts are reviewed rather than ignored.
- [ ] Expansion occurs only after stable evidence, not because the schedule says so.

---

## 6. Exit criteria — what is true when this phase is over

- [ ] Thirty consecutive days with the daily smoke passing and no unexplained canonical-state error.
- [ ] Verified fulfilment rate stable enough to make an expansion decision from.
- [ ] Every incident in the period has a written note and a closed action.
- [ ] `PROJECT_STATE.json` carries a signed `G7` entry and the expansion decision.

---

## 7. Evidence to commit before the gate

Store everything under `evidence/P7/`:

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
4. Record G7 in `gate_log` only after the owner decision. Include evidence, limitations and any dated exceptions.
5. Keep daily monitoring active and record the next review. Expansion requires an explicit owner decision.

**Watch:** The first quiet week will feel like permission to expand. It is not. Expansion before the verified fulfilment rate is stable turns one solvable problem into two unsolvable ones.

---

## 9. Contributor handoff

Read `PROJECT_STATE.json` and confirm the current phase, step, owner and next
accepted task before making changes. Propose contract changes before adding fields, endpoints, enums or error
codes. Record verification, outstanding work and assumptions in the PR.
Follow [the contributor workflow](../../CONTRIBUTOR_WORKFLOW.md).
