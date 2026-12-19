# Expansion planning after the one-zone beta

**Decision on December 19, 2026 — hold.** No verified beta operating days have been supplied. Physical iPhone, staging and Apple team checks remain pending. Person One owns this planning cycle. The manual ends at P7 and requires a fresh decision before adding a category or zone.

## Evidence before any change

Run `node tools/expansion-review.mjs` from the root to check the prior 30 complete UTC days. The [operating log](../../evidence/P7/operating-days.json) starts empty. Keep local rehearsals separate. Add a record only after reviewing the private evidence. Use an opaque receipt that refers to a controlled evidence bundle. Do not commit customer details, conversations, contact information, device identifiers or credentials.

Each record has a UTC calendar `date` in YYYY-MM-DD format, `environment` of `beta`, `device` of `physical`, a unique `receipt`, booleans `smoke`, `securityReviewed` and `supplyReviewed`, plus integer counts `unexplainedStateErrors` and `incidentActionsOpen`. Correct incident status only after recording closure evidence. The command accepts an alternative log path. Exit 2 means hold. Zero means the records are complete enough to review. The script cannot validate the underlying evidence, sign G7 or authorize expansion.

For the weekly review, reconcile attendance separately with the customer and provider. Review the consent ledger and STOP delivery evidence, compare sampled answer summaries to the actual reports, verify security alerts and incident follow-up, and confirm required prior gates. Set the minimum useful sample, acceptable fulfilment and cost ranges and stop criteria before comparing candidates. Record the rationale. Leave the decision open if inputs are missing.

## Choose one change

| Candidate | Evidence that would favor it | Smallest trial | Reason to stop |
| --- | --- | --- | --- |
| Second zone, existing category | Requests cannot be served near the boundary and willing providers cover the new area | One adjacent area with verified provider hours and explicit opt-in | Unserved demand, longer waits or reduced supply in the original area |
| Second category, existing zone | Repeated unmet asks in the current zone and enough qualified providers | One reviewed category with clear eligibility and safe routing | Misclassification, insufficient qualification evidence or safety escalation |

Compare both candidates against the same completed cohorts for verified fulfilment, median first offer time, supplier response, silence, reservation completion, unit cost and unresolved reports. Keep separate customer and provider feedback summaries. Do not infer attendance from elapsed time or convert missing cost data to zero.

## Trial and reversal

1. Document a single candidate, the comparison cohort, budget ceiling, eligibility, review dates and stopping conditions. Record the owner's decision and the G7 evidence separately.
2. Before accepting traffic, rehearse limiting routing to eligible participants, stopping new invitations and preserving confirmed bookings. Verify support coverage, consent and opt-out handling.
3. During an authorized trial, compare both cohorts daily. Stop new trial traffic on a safety breach or loss of visibility. Use the [rollback runbook](../runbooks/bad-deploy.md) and preserve audit evidence.
4. At the review date choose continue, reverse or gather more evidence. Record observed outcomes, exceptions, owner and next review date. No zone, category or spending change has been selected.
