# PLUG threat model — v1

Reviewed at every phase gate. Update it when a trust boundary or a data class
changes, before the change ships.

## Trust boundaries

Treat as untrusted until validated server-side:

- The iOS app and anything it sends
- The browser (public site and admin console)
- Inbound SMS payloads and Twilio webhooks
- Model and provider output
- Admin inputs
- Every third-party response

## Data classification

| Class | Examples | Handling |
|---|---|---|
| Public | Marketing copy, supported categories | No restriction |
| Internal | Aggregate metrics, feature flags | Staff only |
| Sensitive | Phone numbers, coarse location, supplier consent records | Encrypted, masked in UI and logs, access audited |
| Restricted | Auth and session material, precise location, moderation evidence, locked history of deleted accounts | Never logged, never exported, access audited, minimal retention |

## Top risks, and the control that addresses each

| Risk | Control | Section |
|---|---|---|
| BOLA/IDOR — reading another user's request | Resource-level authorization on every read and write; 404 rather than 403 | §19.4 |
| Texting a business that never consented | Explicit recorded consent, eligibility query, suppression at send time | §27.4 |
| Duplicate offer from a retried webhook | Signature, replay claim on MessageSid, unique constraint | §19.8 |
| A fabricated price or availability | Deterministic parsing; model output validated; Confirmed only from supplier event | §19.5, §19.6 |
| NOW becoming a surveillance tool | Approved public places, structured answers only, hidden requester identity, caps | §25.6 |
| Secret leaking to the client | Environment schema validation; CI greps the built bundle | §21.5, §23.2 |
| Credential in a log | Structured logging rules plus a redaction appender plus a CI check | §19.9 |
| One account exhausting capacity | Per-route, per-user and per-IP rate limits; queue backpressure | §25.8 |
| Someone with an unlocked phone deletes the account | Sign-in from the last 10 minutes, counted from the first session of the chain | §25.2 |
| Deleting an account to destroy evidence | History locked 30 days; legal holds and reports checked after the account and its requests are locked | §25 |
| Locked history leaking through a route, staff page or log | Separate table named in one class only, checked by a source test; exports are by hand and audited | §25 |
| Deleting to escape a suspension or a block | Keyed sign-in hash kept 12 months; the person stays suspended as a provider, helper and neighbor asker, and blocks carry over | §25 |
| The eraser deleting the wrong data | Off switch, 20 accounts a run, one account per transaction, overdue warning, bystander test | §23.4 |
| A restore brings deleted accounts back to life | `PLUG_REAPPLY_DELETIONS` closes them again before the server opens; needs an exported list; refuses a wrong line count, a wrong hold count or more than half of the accounts | §19.10 |
| Unrecoverable data loss | PITR backups plus a proven restore drill | §19.10, §27.7 |
| Bad deploy with no way back | Expand-and-contract migrations, feature flags, rehearsed rollback | §23.4 |

## Sign-in paths

Reviewed 2026-12-28 with contract 0.17.0. "Left open" is what the control does not stop.

### Google and Apple

| Threat | Control | Left open |
|---|---|---|
| Forged or misdirected token | Signature against the provider's keys, RS256 only, issuer, audience and expiry. Optional check of the app's own Google client ID (`azp`) | The `azp` check is off until `PLUG_GOOGLE_IOS_CLIENT_ID` is set |
| Token copied from another device | The provider gets only the SHA-256 of the nonce. PLUG needs the raw nonce, which never appears in the token | Someone who controls the phone has both |
| Token used twice | One use per verified subject and nonce, committed before the sign-in is decided. A 409 also spends the token | None known |
| Provider keys unreachable | Google: 503, not "bad token". Rejections log a category only | Apple still answers 401 in an outage |
| Flood of sign-ins | 30 a minute for each caller network, 16 KiB body | One busy shared network can reach the limit |

### Guest and member sessions

| Threat | Control | Left open |
|---|---|---|
| Stolen refresh token | One use. A repeat revokes the whole chain | See the next row |
| Refresh reply lost on a bad connection | The previous token works again within 60 seconds, only while the session it bought is unused. That session is revoked | A thief with the previous token has the same short window. The owner's next refresh then revokes the chain |
| Refresh racing logout, session revoke, guest upgrade, deletion or staff disable | Each takes the account row lock first and ends the chain, not one row | A request already past its token check finishes |
| Flood of refreshes | 300 a minute for each caller network | Same as above |
| Forged caller address | `X-Forwarded-For` counts only from a listed proxy, and only its last entry. The one header named in `PLUG_CLIENT_ADDRESS_HEADER` counts only with exactly one valid IP address; it is off by default | Behind a host proxy one of the two must be set. That Fly replaces a `Fly-Client-IP` the caller sent is unverified |

### Staff

| Threat | Control | Left open |
|---|---|---|
| Learning which emails or passwords are right | Same 202 and same work before the answer. Storing, mailing and auditing run after it. Step two refuses every code the same way | 503 shows only that mail is off or the queue is full. Step two does one more database write for a stored challenge, a timing difference of about a millisecond |
| Guessing | 5 sign-ins per email, 20 per address, 5 codes per challenge | Email is a weaker second factor than a passkey |
| Second factor outliving its sign-in | The session ends at most 12 hours after the code. Refreshing never extends it. No lost-reply allowance | None known |
| Sign-ins using up database connections | No connection is held during BCrypt, mail or a second connection | Sending an invitation still holds one while it mails. Only an owner can do that |
| Staging started with a local label | The server refuses to start | None known |

## Review log

| Date | Phase | Changes | Reviewed by |
|---|---|---|---|
| | | Initial model written | |
| 2026-12-28 | P5.UX1 | Sign-in, guest and staff paths added (contract 0.17.0) | Not yet reviewed by the owner |
| 2026-12-28 | P5.S1 | Account deletion, locked history, holds and erasure added. Audit events and rating decisions still never expire. | Not reviewed yet |
