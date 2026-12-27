# P7 · One-zone beta launch · iOS, backend and operations

[Person One](../OWNERSHIP.md) owns both the [main](P7-ONE.md) and [supporting](archive/P7-TWO.md) checklists. Use the main checklist for state tokens. Read PROJECT_STATE.json and manual §27.8 before starting. Retain Windows CI coverage and [physical device verification](../FINAL_DEVICE_CHECKS.md).

**Outcome this phase must reach**
The daily smoke transaction passes, every incident has a runbook and an owner, no silent database edits occur, and expansion happens only on evidence.

**Why it matters**
A beta is an operating discipline, not a launch event. This phase is about what happens every day, and about resisting the pull to expand before the first zone actually works.

---

## 0. Before any code — the contract

Review the merged contract before any changes. Keep the beta operational. Version any required corrections. Merge corrections through a checked pull request before implementation.

## 1. Local verification

```sh
open ios/Plug.xcodeproj
tools/ios-test.sh all
./backend/dev test contractTest
```

Run the [daily local rehearsal](../runbooks/daily-review.md) with `./tools/local-beta-check.sh`. Keep local fixtures separate from staging and release evidence.

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [ ] **P7.S1** — Own production and staging backend, iOS TestFlight, messaging incidents, database, queue and integration failures, and security events.
- [ ] **P7.S2** — Monitor SLOs, rate limits, WAF and security events, database pool, queue depth, Twilio delivery and canonical state errors daily.
- [ ] **P7.S3** — Run the daily smoke transaction and a random completed-request audit.
- [ ] **P7.S4** — Perform manual recovery only through authorised, audited admin APIs or the console.
- [ ] **P7.S5** — Publish daily: verified fulfilment rate, supplier response rate, time to first verified offer, reservation completion and cost per fulfilment.
- [ ] **P7.S6** — Apply emergency feature flags or roll back when a safety or reliability threshold is breached, and document every incident.

---

## 3. Owner review

Review incidents, smoke results and the go/no-go decision daily. Review metrics and expansion eligibility weekly.

## 4. Tests that must pass

- [ ] Daily smoke transaction, end to end, on a real device.
- [ ] Daily web and admin Playwright smoke.
- [ ] Weekly random audit of completed requests against supplier reality.
- [ ] Weekly consent and STOP audit.

Verify with:

```bash
./gradlew :backend:test :backend:contractTest
./gradlew :backend:test --tests '*ArchitectureTest'
xcodebuild test -scheme PLUG-Staging -destination 'platform=iOS Simulator,name=iPhone 15'
# Then, on a REAL device, run this phase's primary flow before claiming it works.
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
3. Use separate authorized and denied sessions for the staging checkpoint. Record the server outcomes, correlation IDs and actual tester.
4. Record G7 in `gate_log` only after the owner decision. Include evidence, limitations and any dated exceptions.
5. Keep daily monitoring active and record the next review. Expansion requires an explicit owner decision.

**Watch:** The first quiet week will feel like permission to expand. It is not. Expansion before the verified fulfilment rate is stable turns one solvable problem into two unsolvable ones.

---

## 9. Contributor handoff

Read `PROJECT_STATE.json` and confirm the current phase, step, owner and next
accepted task before making changes. Propose contract changes before adding fields, endpoints, enums or error
codes. Record verification, outstanding work and assumptions in the PR.
Follow [the contributor workflow](../CONTRIBUTOR_WORKFLOW.md).
