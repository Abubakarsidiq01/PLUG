# P4 · Verification, web and admin checklist for place questions and Live Checks

[Person One](../OWNERSHIP.md) owns the full phase. The local pilot is built. [Phase 5 contract work](P5-ONE.md) has started. The owner deferred [physical iPhone checks](../FINAL_DEVICE_CHECKS.md) until the end of development. G3 and G4 remain open. Follow [the main checklist](P4-ONE.md) for step identifiers and [the additional checklist](P4-TWO.md) for supporting work.

Manual v4 §27.5 defines G4. One iPhone asks about an approved public place. Another opted-in device answers a structured question. The requester sees the answer with sources and age. When no one replies, show Unknown before any separate, dashed, unverified web result. A valid response earns at most one reward.

---

## 0. Before any code — the contract

Person One prepares a contract pull request with examples and regression tests covering the following items.

- Observation and evidence schema, place identifiers
- Live Check states, structured answer options, freshness windows
- Scout eligibility, notification payload, credit rules
- `GET /v1/now` and the Live Check creation and status endpoints
- Reuse existing place IDs, `PlaceQuestion`, `PlaceAnswer` and `WebAnswer`. Resolve the manual’s explicit `verified: false` requirement alongside the existing `truth_label: not_verified` in the contract PR.
- Specify contributor initials and answer ages without disclosing requester identity, exact coordinates or account identifiers.

Merge the contract through the existing review and CI process before implementing changes. Keep branch protections in place.

---

## 1. Environment

```powershell
docker compose up -d postgres redis
pnpm install
pnpm --filter @plug/web dev          # http://localhost:3000
bru run tests/api --env staging
pnpm --filter @plug/web test:e2e
```

If any of those commands fails on a clean machine, that is a bug in
`docs/onboarding/windows.md`, and fixing the
documentation is part of the work.

---

## 2. Your steps

Use fixtures and privacy cases to validate the iOS contract first. Schedule admin and browser work after iOS.

- [ ] **Supporting check 1** — Build the NOW Monitor admin views: active live checks, observations, source, freshness, conflicts and expired evidence.
- [ ] **Supporting check 2** — Create fixtures for Confirmed, Recent, Estimated and Unknown for every V1 question type.
- [ ] **Supporting check 3** — Build Bruno tests for `GET /v1/now`, live-check creation and status, duplicate answers and reward idempotency.
- [ ] **Supporting check 4** — Run manual ground-truth comparison during beta rehearsals and document every mismatch.
- [ ] **Supporting check 5** — Review the Scout copy in Figma for privacy, structured answers, and the absence of any unrestricted surveillance prompt.
- [ ] **Supporting check 6** — Create the abuse test cases: private-person tracking, stalking-shaped questions, spam live checks and reward farming.

---

## 3. Owner checkpoints

1. The contract session for observation, freshness and credit rules.
2. The design checkpoint for Scout copy and the structured answer options — the privacy boundary lives in this copy.
3. The connected checkpoint, a two-phone Live Check.
4. Run the abuse suite and record the results.

Keep client and server checks aligned with the fixtures in `/fixtures`.

---

## 4. Tests that must pass

- [ ] Truth-label tests for every source and freshness combination.
- [ ] Expiry test: a Confirmed observation becomes Unknown, not Estimated, when its window closes.
- [ ] Conflict test: two contradicting answers resolve by rule or remain non-confirmed.
- [ ] Duplicate answer and retry: exactly one reward is created.
- [ ] Scout privacy test: the requester's identity is not present in any scout-facing payload.
- [ ] Notification cap test: a scout cannot be flooded.
- [ ] Abuse test: a private-person tracking question is refused and audited.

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

## 5. Gate G4 — what the reviewer checks

- [ ] Unknown never becomes Confirmed without valid evidence.
- [ ] A requester cannot identify a scout, and a scout cannot identify a requester.
- [ ] No unrestricted free-text surveillance task can be created.
- [ ] Location data is minimised and its retention is defined.
- [ ] One answer produces at most one reward.
- [ ] Conflicting evidence either resolves by rule or remains non-confirmed.

---

## 6. Exit criteria — what is true when this phase is over

- [ ] A two-phone Live Check succeeds end to end on real devices.
- [ ] Truth labels are correct across all four states, verified against ground truth.
- [ ] The NOW Monitor shows sources, freshness and conflicts accurately.
- [ ] The abuse suite passes with every prohibited question refused and audited.
- [ ] `PROJECT_STATE.json` carries a signed `G4` entry.

---

## 7. Evidence to commit before the gate

Store everything under `evidence/P4/`:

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
3. Use separate requester and responder sessions on staging. Record the two device outcomes and server request IDs.
4. Person One reviews the evidence and records the G4 decision, limitations and evidence paths in `PROJECT_STATE.json`.
5. When only hardware checks remain, carry the open gate into [final device checks](../FINAL_DEVICE_CHECKS.md), advance development and update `next_actions`. Record gate completion only after verification.
6. Book the next phase's contract session before you close the laptop.

**Watch:** A new option is a contract change, a migration and a fixture update.

---

## 9. Contributor handoff

Read `PROJECT_STATE.json` and confirm the current phase, step, owner and next
accepted task before making changes. Propose contract changes before adding fields, endpoints, enums or error
codes. Record verification, outstanding work and assumptions in the PR.
Follow [the contributor workflow](../CONTRIBUTOR_WORKFLOW.md).
