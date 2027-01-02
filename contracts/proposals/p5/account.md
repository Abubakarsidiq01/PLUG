# Account safety review

These are proposed rules for P5.S1. [Examples](account.json) use synthetic identifiers and proof. No production behavior changes. Review the retention periods and identity verification options before implementation.

## Reports and blocks

Resolve the report subject from a reference issued to the participant. For a profile use the interaction that displayed it, for a review use the provider's review receipt, and for a Scout task use the caller's task reference. Reject unrelated references with 404. Never put the other party's ID in the receipt. A report opens a private case for human review. It implies neither a block nor a suspension. Preserve access to reporting after a block.

GET on the interaction's block resource returns only the caller's decision. All interactions with the same counterpart share one directional decision and revision. A block in either direction excludes both parties from matching, withdraws pending invitations and offers, and stops queued outreach. Route confirmed bookings to support for safe resolution. Unblocking cannot restore old invitations or undo the other party's block.

## Settings and delivery

Use an authenticated GET before editing. Default block state is false and optional push categories start off. Read profile visibility from existing listing state. Each resource starts at revision 1. PUT sends the complete object and its current revision with an Idempotency-Key. Compare and update atomically. Increment on change and return the saved object. On 409 fetch again and let the user reconcile edits. Retry a lost response with the original key and body before changing either. Check authorization before replay.

Hiding a provider profile removes it from discovery and stops new invitations. Existing bookings remain accessible. Showing it again cannot override suspension or change availability. The owner-only suspension proposal adds revision and fresh approval to the existing standing workflow. Require the same checks on legacy writes before rollout. Reinstate without resuming availability or reviving offers. Record the actor, target, reason, before and after states, request ID and time in the mutation transaction.

PushEvent is the custom data alongside a generic APNs alert. Recheck current category preference, device ownership, enrollment, block, visibility and standing at send time. Drop stale deliveries. Fetch details only after authentication and object authorization. Never include contact details, locations, questions or report text in the alert.

## Deletion and recovery

Built differently in 0.18.0: a sign-in from the last 10 minutes replaces the emailed proof in step 1, and the success response is 204 with no receipt.

1. Show consequences and collect DELETE. Challenge only a previously verified account channel. Return a challenge ID and expiry. Deliver a single-use random proof of at least 256 bits through that channel. Store only a digest. Bind it to the session, account and deletion intent. Expire after five minutes, invalidate on replacement and rate-limit issuance and attempts. Never log proof or persist it in retry payloads. Guest recovery and accounts without a verified channel need a separate reviewed flow. Fail closed until then.
2. In one transaction verify and consume the proof, mark the account deleted, revoke all sessions and refresh chains, stop delivery, remove live data below, append a minimal audit event and enqueue cleanup. Roll back together on failure. Reject stale writes and queued jobs even if they began before deletion.
3. A success returns the receipt once. Revocation takes precedence over idempotent replay. After an interrupted response, clear local private state and check the session. A 401 alone cannot prove deletion. Show an unconfirmed outcome and offer support with the request ID. Never recreate the account automatically.

## Proposed retention schedule

Use the [US local pilot targets and implementation limits](../../../docs/legal/retention-pilot.md). Production applicability and enforcement remain under review.

| Data | Deadline and operation |
| --- | --- |
| Profile, login identifiers, device tokens, preferences, presence, pending notifications and active sessions | Remove or revoke at commit. Invalidate cached access immediately. |
| Requests, messages, bookings, ratings and score history | Superseded by contract 0.18.0: locked at deletion and erased after 30 days, unless a legal hold or an undecided report keeps them. The other person keeps the booking row. |
| Safety cases | Keep only the records the report is about. Purge 30 days after the decision. Review unresolved cases every 30 days. |
| Security audit | Minimize and expire within 365 days of the event, subject to documented holds. |
| Privacy-request register | Where required, retain minimal compliance receipts for 24 calendar months after final response. Keep separate from customer history. |
| Backups | Expire within 30 days of snapshot creation. Replay deletion records before restoring access. |

Track cleanup by deletion ID and data class. Retry failed jobs idempotently and alert on missed deadlines. Verify with a restore drill, interrupted cleanup, multiple sessions and pending deliveries. Reconcile immutable audit and permanent score history constraints with anonymization and expiry before enabling DELETE.
