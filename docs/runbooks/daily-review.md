# Daily beta review

Person One owns the decision. A successful rehearsal never signs a release gate. Keep physical device, live messaging and hosted infrastructure checks pending until they can be observed.

## Local rehearsal

Run `./tools/local-beta-check.sh` at the repository root with Node 22, pnpm, installed Playwright browsers, Java 21 and Docker. Keep ports 3100–3102 and 3187 free. The script stops on failure. It runs metric checks, a customer and provider booking against a fresh PostGIS instance, the production web build and Playwright suite, then a separate stalled-request recovery through the local console. The booking and recovery databases are intentionally separate. Test mail stays on disk only during the console run. No publishing or deployment is performed.

## Reading the report

[Daily review SQL](../../infra/scripts/daily-review.sql) produces an aggregate snapshot. The rehearsal uses a read-only transaction with a five-second statement limit. Keep data access private. Always record the time window and environment alongside the result.

- Requests include all rows created in the last 24 hours, including drafts. Newly created requests may still be in progress. Reconcile the same cohort after it has matured before making decisions.
- The first verified offer is the earliest confirmed portal or SMS offer recorded for each request. Seed estimates are excluded. The median is across requests with such an offer. Read the coverage count alongside it.
- Response rate counts invitations with replies among invitations issued in the window. Declines count as replies and are also shown separately. It measures response, not acceptance. Queue totals show the current backlog. Recovery and SMS revocation counts cover the window.
- The worker advances a confirmed booking after three hours. That status alone cannot establish attendance. The [calculator](../../tools/daily-review.mjs) accepts independently reconciled kept appointments and total SMS plus model spend in cents for the same cohort. Missing evidence remains null. Verified fulfilment divides kept appointments by all requests. Reservation completion divides them by verified offers. Cost per fulfilment uses the kept count. Zero denominators stay null.
- The random sample covers up to ten completed requests across history. It checks the selected offer, provider, confirmation window and elapsed appointment time. It does not establish what participants experienced. An empty sample is inconclusive. A mismatch requires P1 investigation. The report contains no request references, so conduct individual review only in an authorized case workflow.

## Daily decision

1. Record the revision, UTC window, operator, smoke results, observed incident counts and missing signals. Keep personal information, raw messages and secrets out of the record.
2. Review the [queue](queue-backlog.md), [database](database-saturation.md), [authentication](auth-abuse.md), [dependencies](provider-outage.md) and [retention deadlines](../legal/retention-pilot.md). Inspect actual latency, errors, capacity, rate limits, WAF, opt-outs and delivery receipts when available. Missing telemetry stays unknown.
3. Investigate differences between recorded and experienced states. Preserve sanitized evidence. Use scoped console recovery and verify both sides. Do not patch a booking directly in SQL.
4. Hold expansion for unresolved safety or state incidents, incomplete verification or unavailable required evidence. Document the decision and follow-up owner. Review consent, STOP processing and sampled outcomes weekly.

The local command is on demand. Live reporting, scheduling, user follow-up, billing reconciliation and release remain separate.

## Supply and weekly evidence

Daily provider counts deduplicate by channel and recipient across the day's non-safety-closed matches. A single reply counts the provider as responsive even if another invitation expired. A provider with no replies is silent only once the worker has checked all their invitations for silence. The remainder are waiting. Invitation counts include safety-closed matches, so their denominator differs.

Run [the consent query](../../infra/scripts/weekly-consent.sql) in a read-only transaction on an authorized database. It compares current supplier state and version with the latest event, checks revocations against suppression, counts seven days of recorded revocation transitions and flags queued outreach needing review. A queue entry is not evidence of sending. A zero-supplier result does not prove STOP handling. Reconcile actual carrier receipts, duplicate events, any subsequent re-enrollment and delivery times separately. Investigate discrepancies before outreach resumes.

For place questions, use `placeReview` with one observed API result per question at the chosen review cutoff. Map `question_id` to `id` and include only `status`. The API can derive an answer from current evidence while storage still says unknown. Count unanswered pending questions separately. Review a sample against authorized source reports for accuracy, freshness, uncertainty and tone. Retain aggregate outcomes only.

Use the [expansion plan](../roadmap/expansion.md) after the weekly review. Local tests never populate the live operating log.
