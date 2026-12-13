# P4 · iOS and API delivery for place questions and Live Checks

[Person One](../OWNERSHIP.md) owns the full phase. The local pilot is built. [Phase 5 contract work](P5-ONE.md) has started. The owner deferred [physical iPhone checks](../FINAL_DEVICE_CHECKS.md) until the end of development. G3 and G4 remain open. Follow [the main checklist](P4-ONE.md) for step identifiers and [the additional checklist](P4-TWO.md) for supporting work.

Manual v4 §27.5 defines G4. One iPhone asks about an approved public place. Another opted-in device answers a structured question. The requester sees the answer with sources and age. When no one replies, show Unknown before any separate, dashed, unverified web result. A valid response earns at most one reward.

---

### Local verification for P4.S11–S16

See [simulator evidence](../../evidence/P4/ios/README.md) for source initials, reply ages and counting rules (S11), Unknown and separate unverified web results (S12–S13), expiry (S14) and the SwiftUI cards (S16). Verify privacy in both directions on the final two-device run (S15). The external feed remains off by default.

## 0. Before any code — the contract

The owner approved the [P4.S1 rules](../../contracts/proposals/p4/README.md) on December 13, 2026 with four new Live Checks per requester per rolling hour. Local version 0.8.0 awaits CI and merge. Person One prepares a contract pull request with examples and regression tests covering the following items.

- Observation and evidence schema, place identifiers
- Live Check states, structured answer options, freshness windows
- Scout eligibility, notification payload, credit rules
- `GET /v1/now` and the Live Check creation and status endpoints
- Reuse existing place IDs, `PlaceQuestion`, `PlaceAnswer` and `WebAnswer`. Resolve the manual’s explicit `verified: false` requirement alongside the existing `truth_label: not_verified` in the contract PR.
- Specify contributor initials and answer ages without disclosing requester identity, exact coordinates or account identifiers.

Merge the contract through the existing review and CI process before implementing changes. Keep branch protections in place.

---

## Local pilot progress

[Simulator screenshots and local test instructions](../../evidence/P4/ios/README.md) cover the requester flow, nearby assignment, ten-minute opt-in, task answers, expiry, duplicate receipts and rolling quota. These changes are isolated behind a disabled flag. S1 still needs the integration PR and CI. Local work has reached S9. The app handles a validated task link and refreshes open questions in the foreground. APNs delivery is deferred with the Apple team setup. The public directory is a pilot allowlist. Ask now reads current evidence and offers a branch review for recognized public place questions. Only the explicit Start Live Check button sends invitations.

## 1. Environment

```bash
open ios/Plug.xcodeproj
tools/ios-test.sh unit
```

Use the Plug scheme and [local iOS configuration](../../ios/README.md). For database-backed checks use a dedicated test database.

---

## 2. Your steps

Each line is one state token. Do them in order, update `PROJECT_STATE.json` as
you go, and open one pull request per step or per small group of related steps.

- [ ] **P4.S1** — Freeze the observation and evidence schema, place IDs, Live Check states, structured answer options, freshness windows and credit rules.
- [ ] **P4.S2** — Implement the observation source hierarchy and deterministic truth labels. Expired evidence cannot remain Confirmed.
- [ ] **P4.S3** — Implement the eligible-scout query with privacy protection and notification caps.
- [ ] **P4.S4** — Implement an append-only, idempotent credit ledger with anti-reward-farming checks.
- [ ] **P4.S5** — Implement the iOS NOW Answer, Unknown fallback, Scout opt-in, task list and structured one-tap answer screens.
- [ ] **P4.S6** — Integrate APNs and deep links for eligible tasks. Never expose requester identity to a scout.
- [ ] **P4.S7** — Add rate limits and abuse controls for creating live checks and for answering tasks.
- [ ] **P4.S8** — Resolve conflicts by rule or leave the answer unconfirmed.
- [ ] **P4.S9** — Route questions to eligible responders and synthesize only supported values. Show contributor initials, ages and how each answer counted.
- [ ] **P4.S10** — Verify Unknown and the dashed web result in SwiftUI. Test expiry on read and ensure web results can never acquire a human truth label.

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

```bash
./backend/dev test contractTest
tools/ios-test.sh unit
tools/ios-test.sh ui
# Reserve physical device verification for the final pass.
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
