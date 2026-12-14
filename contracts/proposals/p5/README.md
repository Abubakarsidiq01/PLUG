# Phase 5 proposal for the iOS pilot

[Draft operations and schemas](trust.yaml) cover the first contract review under manual §§12C and 27.6. They do not change the deployed API. Keep existing provider v1 scores and the existing staff login until a versioned rollout. The fields and routes below need integration review.

## Account and moderation

Review the [account safety rules and proposed retention schedule](account.md) with the [shared examples](account.json). Session revocation takes precedence over replay for deletion.

A customer or provider is a participant in a specific interaction. The backend resolves that relationship from the session and the requested object. Never accept a caller-supplied account, role or completed status. Return 404 for an unrelated interaction and 403 for a forbidden capability. Require an idempotency key for every mutation. Replaying the same payload returns the same receipt. A changed payload or a stale revision returns 409.

Resolve reports and blocks through opaque interaction references. A Scout task must never reveal the requester or the Scout account ID. Either direction of a block excludes future matches and pending invitations. Do not expose the block to the other participant. Notification settings do not enroll a Scout, grant iOS notification permission or turn on SMS.

Deletion requires a fresh account challenge, explicit confirmation and immediate session revocation. Stop outreach and remove device tokens, active presence and profile visibility in the same transaction. Queue de-identification of retained history. Before enabling deletion, define the retention period and purge process for each data class and test that deletion cannot be reversed by a stale client. The proposed DELETE operation remains disabled until these requirements are covered.

## Admin recovery

Reuse ADR-013 staff accounts and require completed MFA for every admin read. Proposed new staff permissions are read-only. Owner mutations require a fresh challenge bound to the operation, target and payload. Allow only reviewed flag keys. Never let a remote flag override platform entitlements, consent or the deployment-level delivery switch. Record before and after state tokens, reason, actor and correlation ID atomically with each change. Keep free text, raw questions and coordinates out of state tokens.

For G5, seed a failed route in staging. Demonstrate denial with the staff session, then retry as owner with a reason. Verify one transition and one immutable event, replay without duplicate invitations and reject the stale revision. Use only the audited API and admin UI for recovery.

## Local rating pilot

The two operations at `/v1/requests/{request_id}/rating` are now in [OpenAPI 0.9.2](../../openapi.yaml). Keep the server switch off in production. For local tests use `PLUG_RATINGS_ENABLED=true` on the server with requests-v2 and provider inbox, and `PLUG_RATINGS_ENABLED=YES` on Debug iOS. The requester can use the guest or member session that made the booking. The GET returns only the rating ID and status. On an interrupted POST, check GET before retrying with the same key. A missing receipt returns 404. The unique request constraint still prevents a second submission after the 24-hour retry window.

Submission records an audit event in the same transaction. A submitted review is visible only to the owner. The provider can read an approved review from Inbox → Ratings and reviews. The requester identity stays out of the response. Published means visible to the affected provider in this pilot. No review is public.

### Moderation and dispute verification

Set `PLUG_RATINGS_ENABLED=true` on the local staff console with its API configured. Use the existing development staff mailbox on local builds. The moderation tests use synthetic mail only.

1. As an owner with MFA, visit `/admin/ratings`. The oldest 50 submitted or held cases appear. Select a decision about the rating and enter a reason.
2. Request an approval. A challenge expires after five minutes and is bound to the staff session, case, revision, decision and reason. Only the latest token works. The issuance cooldown is one minute. A missing mail service blocks approval.
3. Uphold publishes the rating. Overturn preserves the record and excludes it. Both write an append-only decision with the reason and a separate audit event with the transition. Refresh after a conflict.
4. Only the booked provider may dispute a published rating, once. This immediately hides the review text and removes its contribution from the private score. The original review and dispute remain available to the owner. Upholding restores the rating. Overturning keeps it excluded.
5. The provider preview computes from current approved ratings at read time. A dispute does not undo a completed booking. Only unambiguous single-skill jobs count toward a skill score. Completion uses the same known outcomes as v1. Reliability stays absent until arrival and price evidence exists. Verification requires a confirmed phone identity, trusted document evidence and continuous eligibility.

## Ratings and standing

Only the requester may rate a completed job, once. The optional written review is limited to 1,000 characters in this proposal. The provider can dispute a rating but cannot change it. Hold disputed entries for human review. Keep a record of reversals. Log every score and badge transition. Freeze the previous score for review on unusual velocity or coordinated ratings.

Use the manual weights in the draft. The proposed rating weight for a job aged d days is 2 raised to the power of −d/90. Preserve null components and normalize over available weights. Show New below three completed jobs and Too new for a skill below five. No paid placement or verification. Evaluate thresholds from unrounded scores. Require all badge conditions together. Losing eligibility before the first grant resets the continuous hold. After removal the full hold starts over.

Before enabling the new routes, resolve retention durations, review moderation, the step-up challenge protocol, low-history weighting, abuse thresholds and the migration from the current staff permissions. Run `npm run test:contracts` for the local schema checks.

### Versioned provider preview

The pilot provider-only read at `GET /v1/me/reputation/v2` returns a snapshot for the authenticated provider. An example follows.

```json
{
  "version": "v2",
  "overall": {"state": "scored", "completed_jobs": 25, "value": 93},
  "skills": {
    "braids": {"state": "scored", "completed_jobs": 21, "value": 95},
    "hair_care": {"state": "too_new", "completed_jobs": 4, "value": null}
  },
  "verified": true,
  "updated_at": "2026-12-13T00:00:00Z"
}
```

Return explicit nulls for immature scores. Aggregate each skill independently. No skill can have more completions than the overall total. An empty skill map is valid. The server evaluates eligibility before rounding to the nearest integer for display. Clients may reject inconsistent badges but cannot award one.

The preview calculator uses half weight for customers without independent history, a 90-day rating half-life and a conservative reset on identity loss or a confirmed no-show. It expects distinct, adjudicated jobs and the most recent upheld dispute or confirmed no-show. Reevaluate on changes and time boundaries, storing the start of continuous eligibility. Hold a suspicious score at the last approved snapshot for review. The pilot records changes to scores, holds and badges in append-only reputation history. V1 remains in use for live ranking.

### Review signals and history

The owner sees at most one signal per new rating, in priority order. These thresholds are pilot choices. The rolling windows exclude the exact lower boundary.

| Signal | Trigger |
| --- | --- |
| reciprocal | The provider rated this customer in the previous 30 days. |
| rating_loop | The rating closes a three-account cycle in 30 days. |
| repeat_customer | The same customer rates this provider for the third time in 30 days. |
| rapid_ratings | A fifth rating arrives for the provider in an hour. |

A signal calls for human review. Pending flagged submissions freeze the existing score preview and prevent new badge grants. Disputes and suspensions still take effect. Owner decisions release the freeze when no other flags remain pending. A signal alone never overturns a rating. The system does not collect device or network identifiers for this check.

The ledger recomputes on completion, standing changes, moderation, profile reads and hourly while the request worker is enabled. It records changes in displayed scores and job counts, eligibility start, freeze status and badge state. The badge requires 25 jobs from 15 distinct customers, a score of at least 92 for 60 days, identity evidence and 90 clean days after an incident. A drop below 85 or an incident removes it on evaluation. Re-earning requires the full hold. The document and incident evidence table has no client write path. A real verification source and incident feed remain pending. The simulator badge uses a synthetic verified profile.
