# Place questions and Live Checks

Approved by the owner for P4.S1 under manual §§11.2, 12A and 27.5. The local 0.8.0 contract adds nine operations to 0.7.8. Integration checks and merge remain pending. The directory and opt-in payload are local integration additions. No new route is deployed. Run `node --test tests/contracts/p4-now.test.mjs` to validate the proposal with the current components.

## What the iPhone sends

Use the existing Ask field and Know Before topics. Resolve the place to one approved public `plc_` record. A typed question can become one of the four structured topics after the safety and ambiguity checks. Never forward raw text. Refuse and audit requests about individuals, private addresses or unsafe activity. Ask for clarification on ambiguous public places. Read current evidence with GET /v1/now. A read never contacts anyone. Creating a check requires an explicit action, consent and an idempotency key.

## Ask integration

The optional `live_context` field is enabled only for the pilot. A known prompt must match a public name exactly after case and whitespace normalization. No fuzzy matching or model-supplied place ID can trigger a lookup. One candidate can reuse recent reports. The Ask progress counters stay at zero because this read sends no invitations. Each Scout contributes only their latest eligible report per place and topic.

With two to ten distinguishable candidates, let the requester choose a public branch label before reading an answer. Zero candidates in a returned context means a curator must distinguish duplicate labels or narrow an oversized list. With no approved match, omit the context. In every case a new invitation requires an explicit tap.

## Approved limits and eligibility

Close a check after 5 minutes. Allow 4 new checks per requester per rolling hour, one active check per place and topic per requester, and at most 5 invitations per check. Count all places and topics together, including stopped and closed checks. Replay identical retries first. Reads and rejected attempts are free. On the fifth creation return 429 with Retry-After until the oldest check reaches one hour. Serialize admissions per requester. Match only opted-in members with a fresh coarse proximity signal within 500 m of the approved place. Discard the signal after 10 minutes or opt-out, whichever comes first. Do not persist coordinates in observations, task payloads, analytics or logs. Exclude the requester, blocked accounts and duplicate recipients. Limit each Scout to 2 invitations per hour and 6 per day. Count concurrent reservations against the cap before sending. Recheck opt-in and eligibility before delivery and submission.

Notifications carry the task ID only. Opening an assigned task reveals the public place and a fixed topic. Options come from the topic table. No requester, free text, addresses, photos or respondent IDs cross the boundary. Declining or skipping earns nothing. Stopping a check invalidates outstanding tasks. Read and stop operations require ownership. An unassigned task or another account's check returns 404.

GET /v1/live-checks/places returns up to 50 explicitly approved pilot places. PUT /v1/scout/preferences with enabled, initials and approximate location starts a ten-minute availability window. GET /v1/scout/preferences returns the active deadline or null. Send only enabled=false to opt out. The server matches a rounded location against the approved places and stores expiring memberships only. The API never exposes the membership list.

## Evidence and answers

Use server timestamps. The server excludes expired, revoked and ineligible observations on every read. Only structured human reports participate. Start with a 15-minute lifetime for crowd levels, queues and parking and 30 minutes for open status. At the exact deadline discard the observation. Without evidence or with unresolved conflicting reports return Unknown. Never average competing values. For line reports display the observed range, including both endpoints. A categorical conflict stays Unknown. Summaries may restate only supported values.

For consistent evidence, age of the newest eligible observation determines Confirmed through 2 minutes, Recent through 10 minutes, then Estimated until expiry. The answer deadline is the earliest contributing expiry or next label boundary. Re-read before displaying another label. Attribute contributions with initials and age only. Return the existing PlaceQuestion shape to Ask clients. Never use a human answer and web fallback together. The web fallback follows Unknown and must include source, age, `verified: false` and `truth_label: not_verified`. The 0.8.0 pilot requires explicit false on both response paths. Deploy the paired backend and iOS builds together.

## Rewards and review

A member can answer an assigned task once. In one transaction lock the task, check the deadline, store the observation, append at most one credit with a unique observation ID, then record the audit event. The cap is 5 credits per member per rolling day and one per place per hour. An identical retry replays the receipt. A different answer to a closed task returns 409. Opt-out, self-answer, refusal and expiry award nothing. All mutations emit an event with opaque IDs, outcome and request ID. Never include raw questions, coordinates or account names. Disable delivery and new writes before rollback. Preserve ledger uniqueness and historical audit events.


## Public web fallback

Set `PLUG_PLACE_WEB_FEED_URL` only for a trusted HTTPS catalog of public places approved for this use. It defaults to empty. When Live Checks are enabled the backend refreshes this fixed catalog every five minutes. No query, account, GPS fix or task ID is sent upstream. Redirects are disabled. Only an HTTP 200 JSON array of at most 256 KiB is accepted. An unavailable or malformed source clears the snapshot.

Each entry has `place_id`, `topic`, `headline`, `summary`, `source_name` and a UTC `retrieved_at`. Use the original retrieval time. Republishing old information must not renew its age. Provider-supplied verification flags or labels invalidate the feed. Only the backend can emit those fields, fixed to false and not_verified. The pilot discards future entries and hides records at 24 hours. This is a provisional freshness limit.

The regular NOW read is human-only. The specific Live Check or Ask returns the separate web result only after its own window closes with no replies and no current human evidence. A stopped check or disagreement cannot trigger a web answer. No external source is configured by default.
