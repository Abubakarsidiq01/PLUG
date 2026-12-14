# Phase 5 proposal for the iOS pilot

[Draft operations and schemas](trust.yaml) cover the first contract review under manual §§12C and 27.6. They do not change the deployed API. Keep existing provider v1 scores and the existing staff login until a versioned rollout. The fields and routes below need integration review.

## Account and moderation

A customer or provider is a participant in a specific interaction. The backend resolves that relationship from the session and the requested object. Never accept a caller-supplied account, role or completed status. Return 404 for an unrelated interaction and 403 for a forbidden capability. Require an idempotency key for every mutation. Replaying the same payload returns the same receipt. A changed payload or a stale revision returns 409.

Resolve reports and blocks through opaque interaction references. A Scout task must never reveal the requester or the Scout account ID. Either direction of a block excludes future matches and pending invitations. Do not expose the block to the other participant. Notification settings do not enroll a Scout, grant iOS notification permission or turn on SMS.

Deletion requires a fresh account challenge, explicit confirmation and immediate session revocation. Stop outreach and remove device tokens, active presence and profile visibility in the same transaction. Queue de-identification of retained history. Before enabling deletion, define the retention period and purge process for each data class and test that deletion cannot be reversed by a stale client. The proposed DELETE operation remains disabled until these requirements are covered.

## Admin recovery

Reuse ADR-013 staff accounts and require completed MFA for every admin read. Proposed new staff permissions are read-only. Owner mutations require a fresh challenge bound to the operation, target and payload. Allow only reviewed flag keys. Never let a remote flag override platform entitlements, consent or the deployment-level delivery switch. Record before and after state tokens, reason, actor and correlation ID atomically with each change. Keep free text, raw questions and coordinates out of state tokens.

For G5, seed a failed route in staging. Demonstrate denial with the staff session, then retry as owner with a reason. Verify one transition and one immutable event, replay without duplicate invitations and reject the stale revision. Use only the audited API and admin UI for recovery.

## Local rating pilot

The two operations at `/v1/requests/{request_id}/rating` are now in [OpenAPI 0.9.0](../../openapi.yaml). Keep the server switch off in production. For local tests use `PLUG_RATINGS_ENABLED=true` on the server with requests-v2 and provider inbox, and `PLUG_RATINGS_ENABLED=YES` on Debug iOS. The requester can use the guest or member session that made the booking. The GET returns only the rating ID and status. On an interrupted POST, check GET before retrying with the same key. A missing receipt returns 404. The unique request constraint still prevents a second submission after the 24-hour retry window.

The review remains private. Submission records an audit event in the same transaction. The provider cannot read or edit the review through these routes. Publishing, dispute decisions and score integration are pending.

## Ratings and standing

Only the requester may rate a completed job, once. The optional written review is limited to 1,000 characters in this proposal. The provider can dispute a rating but cannot change it. Hold disputed entries for human review. Keep a record of reversals. Log every score and badge transition. Freeze the previous score for review on unusual velocity or coordinated ratings.

Use the manual weights in the draft. The proposed rating weight for a job aged d days is 2 raised to the power of −d/90. Preserve null components and normalize over available weights. Show New below three completed jobs and Too new for a skill below five. No paid placement or verification. Evaluate thresholds from unrounded scores. Require all badge conditions together. Losing eligibility before the first grant resets the continuous hold. After removal the full hold starts over.

Before enabling the new routes, resolve retention durations, review moderation, the step-up challenge protocol, low-history weighting, abuse thresholds and the migration from the current staff permissions. Run `npm run test:contracts` for the local schema checks.

### Versioned provider preview

The proposed provider-only read at `GET /v1/me/reputation/v2` returns a snapshot for the authenticated provider. An example follows.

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

The isolated Java calculator proposes half weight for customers without independent history, a 90-day rating half-life and a conservative reset on identity loss or a confirmed no-show. It expects distinct, adjudicated jobs and the most recent upheld dispute or confirmed no-show. Reevaluate on changes and time boundaries, storing the start of continuous eligibility. Hold a suspicious score at the last approved snapshot for review. The storage, review queue, audit integration, scheduling and route are pending. V1 remains in use.
