# US retention plan for the local deletion pilot

December 19, 2026 · Person One owns review and follow-up. Use synthetic accounts only. This plan sets engineering targets. It does not establish which laws apply to PLUG or certify compliance. Real users stay out until the missing controls below work.

## Handling requests

Log the receipt date even while verification is pending. For access, correction and deletion, aim to acknowledge within two business days and resolve within 30 calendar days of receipt. Apply earlier applicable deadlines. Route opt-outs and withdrawals immediately through their own workflows. Do not collect identity documents by default. Never request a password or sign-in code. Use a previously verified channel and require fresh proof before an irreversible account action.

Explain any full or partial refusal, the categories retained, applicable grounds, timing and how to appeal. Track vendor instructions and confirmations. Review unresolved work daily and escalate any deadline at risk to the owner. Never start the response clock over after verification. Apply an extension only where allowed and communicate the reason and revised deadline in time.

The [California regulations, §§ 7021–7022 and 7101](https://www.cppa.ca.gov/regulations/pdf/ccpa_statute_eff_20260101.pdf) address covered requests, including acknowledgment within ten business days for specified requests, a 45-calendar-day response period, backup handling and at least 24 months of request records. The [Texas Attorney General guidance](https://www.texasattorneygeneral.gov/consumer-protection/file-consumer-complaint/consumer-privacy-rights/texas-data-privacy-and-security-act) explains applicability, exemptions, response periods and appeals. Confirm consumer location, business thresholds, sensitive location processing, other state rules and applicable sector requirements before accepting real data.

## Separate clocks

| Data | Local pilot target | Current control |
| --- | --- | --- |
| Live accounts | End sessions and move identifiers, location, session records, settings and push device records to the locked store in the deletion transaction. Stop outreach immediately. | Done at deletion, for everyone. Open requests and bookings are canceled in the same transaction. Only credentials and short-lived technical rows go at once: session and push tokens, phone codes and 24-hour retry copies. |
| Request, booking, rating and message history | Lock the words, profile and location at deletion. No route or staff page reads the locked store. The booking and match rows stay in place for 30 days, so staff match and classification pages still show account and request ids, distance and skill tags. Erase after 30 days, unless a legal hold or an undecided report keeps it. | V44 and `AccountEraser`, hourly, tested. It is on by default, a deliberate exception to "new behaviour starts off": a forgotten switch would break the 30-day promise. `PLUG_ACCOUNT_ERASURE_ENABLED=false` stops it. The server logs `account_kept_past_30_days` while any account is kept 30 days too long. Guests are treated as deleted once they can no longer sign back in. |
| Safety reports | Review open cases every 30 days. Remove evidence 30 days after the decision unless a specific duty requires preservation. | A report keeps only the records it is about. Once one of its two people has left, the report is erased 30 days after the decision or 30 days after that person's deletion, whichever is later. If both have left, it waits for the later one. A missing decision time keeps it for review. Reports between two active people are not erased yet. |
| Backups | Expire snapshots within 30 days of creation. Reapply deletions in isolation before any restored copy is served or reused. | Local restoration tested. Deletion replay is built (`PLUG_REAPPLY_DELETIONS`, [runbook](../runbooks/database-restore.md#delete-again)) but needs a list exported by hand. Expiry configuration is pending. When it works, and not before, the two notices' backup sentences become: "Encrypted database backups are kept for 30 days. A copy of your erased records can stay in a backup for up to 30 more days, so up to about 60 days after you delete your account." |
| Operational security events | Retain minimized records up to 365 days from the event for incident investigation, then expire. Shorten if unnecessary. | Audit events and rating decisions are append-only and nothing expires them. This must be built before the first record is 365 days old. |
| Privacy-request compliance records | Keep only an opaque receipt, intake date, channel, request type, response date, outcome and denial basis for 24 calendar months after final response where required. Use shorter periods where lawful and justified. | A separate restricted register and scheduled disposal are pending. Do not use the security log as the register. |
| Sign-in hash of a suspended or seriously reported account | 12 months, or until an undecided report is decided. Dropped when a report is dismissed. | V44 `retained_sign_ins`. It never refuses a sign-in. |

The 30-day and 365-day limits are business choices following the [FTC's data minimization guidance](https://www.ftc.gov/business-guidance/resources/protecting-personal-information-guide-business). A compliance record does not justify keeping a customer profile. Keep no coordinates, copies of proof, full messages or contact identifiers in that register. Restrict it to compliance, never marketing or scoring.

Legal requests follow [the runbook](../runbooks/legal-requests.md). For a legal hold, unresolved booking, dispute or required suppression record, document the actual basis, data subset, owner, access boundary, next review and release trigger. Restrict use to that purpose. A booking alone does not justify preserving an entire account. Dispose of overdue data promptly after release. Review tax, payments, safety, communications and fraud obligations separately before enabling those features.

## Local review

Run this read-only query on the isolated pilot database after migration V32.

```sql
SELECT category, total, review_due, missing_evidence, earliest_deadline
FROM retention_review_counts ORDER BY category;
```

Counts include deleted accounts not yet erased and all cases, even after a manual review. They are candidate counts, never proof of erasure. The underlying view contains internal identifiers. Keep it restricted and avoid exporting row data. A missing audit timestamp must not silently reset the clock. Before launch, verify completion receipts, alert delivery, processor propagation, restore replay and the actual public notice with qualified counsel.
