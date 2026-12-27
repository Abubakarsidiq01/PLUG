# P6 · Beta hardening and release readiness · iOS, backend and operations

[Person One](../OWNERSHIP.md) owns both the [main](P6-ONE.md) and [supporting](archive/P6-TWO.md) checklists. Use the main checklist for state tokens. Read PROJECT_STATE.json and manual §27.7 before starting. Retain Windows CI coverage and [physical device verification](../FINAL_DEVICE_CHECKS.md).

**Outcome this phase must reach**
Backup restore proven, rollback rehearsed, load and dependency-failure drills passed, the full security and accessibility sweep clean, and zero open critical or high findings without a dated exception.

**Why it matters**
This is the phase that decides whether the beta is a product or a demonstration. Everything here is a drill, and a drill that has not been run has not passed.

---

## Carried in from Phase 1

- **Load-test the session lookup.** PLUG's access tokens are opaque and resolved
  against the `sessions` table on every authenticated request — one indexed read
  plus one `last_used_at` write (ADR-006). That was a deliberate trade for
  instant revocation. Local session reads are measured in the [load drill](../../evidence/P6/local-load.md). Confirm the results on staging. If it turns out to be a
  bottleneck, the answer is a cache in front of the read, not claims the server
  cannot withdraw.
- **Confirm the opportunistic sweeps hold under load.** `phone_challenges` and
  `apple_token_uses` are pruned on write rather than by a scheduled job, and
  `sessions` is never pruned at all. Check the growth curve during the load
  drill and add a sweep if the numbers say so.

---

## 0. Before any code — the contract

Review the merged contract before any changes. Limit changes to versioned corrections found during hardening. Merge corrections through a checked pull request before implementation.

## 1. Local verification

```sh
open ios/Plug.xcodeproj
tools/ios-test.sh all
./backend/dev test contractTest
```

Keep local fixtures separate from staging and release evidence.

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [ ] **P6.S1** — Complete the idempotency review for every externally visible mutation, webhook, credit and booking.
- [ ] **P6.S2** — Run backend load, webhook burst, database saturation, queue backlog, timeout and dependency-failure tests.
- [ ] **P6.S3** — Tune the database pool, indexes, query timeouts, HTTP client timeouts, retry, backoff, jitter and circuit breakers from measured results.
- [ ] **P6.S4** — Enable and verify WAF, private data-tier networking, KMS encryption, Secrets Manager and least-privilege IAM.
- [ ] **P6.S5** — Run the backup restore drill and record the actual RPO and RTO achieved.
- [ ] **P6.S6** — Create dashboards and alerts for the four golden signals plus database pool, queue depth, Twilio failures, auth failures and rate-limit events.
- [ ] **P6.S7** — Prepare the TestFlight build, App Store privacy disclosures, iOS accessibility checks and permission-denial behaviour.
- [ ] **P6.S8** — Define the deployment and rollback strategy and rehearse the rollback in staging. Do not claim zero downtime until it is proven.

---

### Local rehearsals on December 19, 2026

- [API load and worker rotation](../../evidence/P6/local-load.md)
- [Pool saturation and recovery](../../evidence/P6/local-saturation.md)
- [Webhook replay and outbound backlog](../../evidence/P6/webhook-burst.md)
- [Backup restore](../../evidence/P6/local-restore.md)

Keep the staging checks below open. The local drills use disposable databases and simulated dependencies.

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

```bash
./gradlew :backend:test :backend:contractTest
./gradlew :backend:test --tests '*ArchitectureTest'
xcodebuild test -scheme PLUG-Staging -destination 'platform=iOS Simulator,name=iPhone 15'
# Then, on a REAL device, run this phase's primary flow before claiming it works.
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
4. Record G6 in `gate_log` only after the owner decision. Include evidence, limitations and any dated exceptions.
5. Update the state and next actions for the one-zone beta after G6 passes.

**Watch:** The temptation at this gate is to accept a finding “for now” without a date. An exception without an expiry is not an exception; it is a decision to ship the problem permanently.

---

## 9. Contributor handoff

Read `PROJECT_STATE.json` and confirm the current phase, step, owner and next
accepted task before making changes. Propose contract changes before adding fields, endpoints, enums or error
codes. Record verification, outstanding work and assumptions in the PR.
Follow [the contributor workflow](../CONTRIBUTOR_WORKFLOW.md).
