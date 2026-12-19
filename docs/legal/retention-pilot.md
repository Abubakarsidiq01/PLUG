# US retention plan for the local deletion pilot

December 19, 2026 · Person One owns review and follow-up. Use synthetic accounts only. This plan sets engineering targets. It does not establish which laws apply to PLUG or certify compliance. Public deletion stays off until the missing controls below work.

## Handling requests

Log the receipt date even while verification is pending. For access, correction and deletion, aim to acknowledge within two business days and resolve within 30 calendar days of receipt. Apply earlier applicable deadlines. Route opt-outs and withdrawals immediately through their own workflows. Do not collect identity documents by default. Never request a password or sign-in code. Use a previously verified channel and require fresh proof before an irreversible account action.

Explain any full or partial refusal, the categories retained, applicable grounds, timing and how to appeal. Track vendor instructions and confirmations. Review unresolved work daily and escalate any deadline at risk to the owner. Never start the response clock over after verification. Apply an extension only where allowed and communicate the reason and revised deadline in time.

The [California regulations, §§ 7021–7022 and 7101](https://www.cppa.ca.gov/regulations/pdf/ccpa_statute_eff_20260101.pdf) address covered requests, including acknowledgment within ten business days for specified requests, a 45-calendar-day response period, backup handling and at least 24 months of request records. The [Texas Attorney General guidance](https://www.texasattorneygeneral.gov/consumer-protection/file-consumer-complaint/consumer-privacy-rights/texas-data-privacy-and-security-act) explains applicability, exemptions, response periods and appeals. Confirm consumer location, business thresholds, sensitive location processing, other state rules and applicable sector requirements before accepting real data.

## Separate clocks

| Data | Local pilot target | Current control |
| --- | --- | --- |
| Live accounts | Revoke sessions and remove live identifiers, location and settings in the deletion transaction. Stop outreach immediately. | Internal retirement covers sessions, identities and selected profile data. Cross-service delivery cancellation still needs proof. |
| Request, booking, rating and message history | Remove free text, contact details and location and break identity links within 24 hours after deletion, subject to narrowly documented exceptions. | V32 derives a review deadline. Historical cleanup and re-identification tests are pending. |
| Safety reports | Review open cases every 30 days. Remove evidence within 30 days after closure unless a specific duty requires preservation. | V32 tracks first review and closure deadlines. Missing resolution timestamps require immediate review. Repeated reviews and erasure are pending. |
| Backups | Expire snapshots within 30 days of creation. Reapply deletions in isolation before any restored copy is served or reused. | Local restoration tested. Expiry configuration and deletion replay are pending. |
| Operational security events | Retain minimized records up to 365 days from the event for incident investigation, then expire. Shorten if unnecessary. | Existing append-only records have no proven expiry process. Preserve their integrity during rotation. |
| Privacy-request compliance records | Keep only an opaque receipt, intake date, channel, request type, response date, outcome and denial basis for 24 calendar months after final response where required. Use shorter periods where lawful and justified. | A separate restricted register and scheduled disposal are pending. Do not use the security log as the register. |

The 24-hour, 30-day and 365-day limits are business choices following the [FTC's data minimization guidance](https://www.ftc.gov/business-guidance/resources/protecting-personal-information-guide-business). A compliance record does not justify keeping a customer profile. Keep no coordinates, copies of proof, full messages or contact identifiers in that register. Restrict it to compliance, never marketing or scoring.

For a legal hold, unresolved booking, dispute or required suppression record, document the actual basis, data subset, owner, access boundary, next review and release trigger. Restrict use to that purpose. A booking alone does not justify preserving an entire account. Dispose of overdue data promptly after release. Review tax, payments, safety, communications and fraud obligations separately before enabling those features.

## Local review

Run this read-only query on the isolated pilot database after migration V32.

```sql
SELECT category, total, review_due, missing_evidence, earliest_deadline
FROM retention_review_counts ORDER BY category;
```

Counts include all recorded deletions and cases, even after a manual review. They are candidate counts, never proof of erasure. The underlying view contains internal identifiers. Keep it restricted and avoid exporting row data. A missing audit timestamp must not silently reset the clock. Before launch, verify hold controls, completion receipts, overdue alerts, interrupted cleanup, processor propagation, restore replay and the actual public notice with qualified counsel.
