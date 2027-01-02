# Security findings log

Every finding from any source — CI scan, ZAP, manual review, the audit prompt —
gets a row. A finding is closed by a fix or by a dated exception, never by
silence.

| ID | Date | Severity | Source | Finding | Owner | Status | Fix / exception | Expires |
|---|---|---|---|---|---|---|---|---|
| P0-H01 | 2026-09-20 | high | HTTP regression | Encoded API paths bypassed request-size and rate limits | person_one | fixed locally | Decode application paths before matching; real HTTP regression passes | — |
| P0-H02 | 2026-09-20 | medium | Browser regression | A forged cookie unlocked the admin placeholder; login-prefix paths bypassed the redirect | person_two | fixed locally | Fail closed until real sessions exist; exact login exemption; 15 browser cases pass | — |
| P0-H03 | 2026-09-20 | medium | Log capture regression | Raw unknown paths entered MDC; framework debug output exposed query text and precise coordinates | person_one | fixed locally | Redact MDC paths and request DTO diagnostic strings; captured-log tests pass | — |
| P0-H04 | 2026-09-20 | medium | Signed JWT regression | Missing audience caused a null-pointer error instead of token rejection | person_one | fixed locally | Validate absent audiences; signed-token regression passes | — |
| P0-H05 | 2026-09-20 | medium | Scanner configuration review | API collections and all JSON fixtures were excluded from secret scanning | person_one | fixed locally | Remove blanket allowlist; source snapshot including fixtures scans clean | — |
| P0-H06 | 2026-09-20 | medium | iOS source review and tests | Health-response size was checked only after the entire download was buffered | person_one | fixed locally | Stream with a 16 KiB cap and cancel task; iOS response tests pass | — |
| P0-H07 | 2026-09-20 | medium | Tunnel boundary review | Forwarded public requests could read operational health details | person_one | fixed locally | Deny forwarding headers on private probes; direct local checks preserved; live tunnel recheck pending | — |
| P5-S01 | 2026-12-28 | high | Owner-requested sign-in review | Staff sign-in and session refresh held one database connection while asking for a second, so about ten parallel calls could stall the whole server | person_one | fixed locally | Limits run before any transaction; none is open during BCrypt or mail; the audit row uses the same transaction; test with a pool of 2 | — |
| P5-S02 | 2026-12-28 | medium | Owner-requested sign-in review | A Google or Apple token could be used again by respelling its signature, or after a sign-in that ended in 409 | person_one | fixed locally | Single use is keyed by verified subject and nonce and commits before the decision | — |
| P5-S03 | 2026-12-28 | medium | Owner-requested sign-in review | The raw nonce was readable in the Google token | person_one | fixed locally | Google gets the SHA-256; the raw value is refused. The app must change in the same release | — |
| P5-S04 | 2026-12-28 | medium | Owner-requested sign-in review | No caller limit on Google, Apple, refresh and staff invitation routes; no body cap on auth and staff routes | person_one | fixed locally | 30 sign-ins and 300 refreshes a minute for each network; 16 KiB cap | — |
| P5-S05 | 2026-12-28 | medium | Owner-requested sign-in review | A refresh in flight could survive logout, session revoke, guest upgrade or staff disable | person_one | fixed locally | Account row lock first; revoke by chain; race tests in both orders | — |
| P5-S06 | 2026-12-28 | medium | Owner-requested sign-in review | A staff session slid past 12 hours and kept its second factor | person_one | fixed locally | Refresh keeps the original end | — |
| P5-S07 | 2026-12-28 | medium | Owner-requested sign-in review | Request limits counted a proxy as one caller; the web console passed on an address the caller could write | person_one | fixed locally | Trusted-proxy address, last entry of all header lines, in both places | — |
| P5-S08 | 2026-12-28 | medium | Owner-requested sign-in review | `PLUG_ENVIRONMENT=local` could switch off the staging safety checks | person_one | fixed locally | The server refuses to start; runbook corrected | — |
| P5-S09 | 2026-12-28 | medium | Owner-requested sign-in review | Staff sign-in timing and a mail 503 showed that a password was right | person_one | fixed locally | The answer goes out before the outcome is known, and step two gives every refused code the same answer | — |
| P5-S10 | 2026-12-28 | low | Owner-requested sign-in review | A Google key outage looked like a bad token | person_one | fixed locally | 503 for the outage; RS256 pinned; a reason category is logged | — |
| P5-S11 | 2026-12-28 | low | Owner-requested sign-in review | A lost refresh reply ended a guest account for good | person_one | fixed locally | Previous token accepted for 60 seconds while its replacement is unused | — |
| P5-S12 | 2026-12-28 | low | Owner-requested sign-in review | A token issued to another client of the same Google project was accepted | person_one | fixed locally | Optional `azp` check; off until configured | — |
| P5-S13 | 2026-12-28 | low | Owner-requested sign-in review | An Apple key outage still answers 401, and an account-link conflict still writes its audit row on a second connection | person_one | open | Apple needs a 503 in the contract; the conflict needs a real second account and is limited to 30 sign-ins a minute | — |

Local fixes and test scope are recorded in
[the verification report](../testing/phase-0-hardening-2026-09-20.md).
GitHub CI, independent review and the live two-person gate are still pending.

## Exception rules

An accepted critical or high finding needs all four of:

1. A named owner
2. A written mitigation that reduces the risk now
3. An expiry date, no more than one phase away
4. Both people's agreement, recorded in the pull request

An exception without an expiry date is not an exception. It is a decision to
ship the problem permanently.
