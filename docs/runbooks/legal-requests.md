# Legal requests for a person's records

UNVERIFIED: a lawyer has not checked the legal points on this page. The database steps are tested. Send nothing before a lawyer agrees, except in the emergency below.

**Emergency:** If someone may die or be seriously hurt, call the agency back on a number you looked up. If it is real, you may send the minimum needed, then call the lawyer. You are allowed to, not required to. (UNVERIFIED)

**Private parties:** A private person, company or civil subpoena never gets message content. Freeze, then ask the lawyer. (UNVERIFIED)

A request can be a letter asking us to keep records, a subpoena, a court order or a search warrant. The owner handles every one.

1. **Log it.** Write down the date and time, how it arrived, the agency, the officer, the case number and what it names. Keep the paper in the owner's restricted folder, not in the app, Git or chat.
2. **Freeze at once.** Do this before checking who sent it. A freeze gives nothing away and can be released. Deleted accounts are erased 30 days after deletion, so waiting can lose the records.
3. **Verify the agency.** Call a number you looked up yourself. Never use the number or email address on the request.
4. **Ask a lawyer** before any disclosure, and before telling the person about the request.
5. **Match the paper to what it allows** (UNVERIFIED). A preservation letter: freeze only, send nothing. Message content: a search warrant. Anything else: the lawyer decides.
6. **Send only what the paper names,** with the audited export below.
7. **Record** what was sent, to whom, when and on whose advice.
8. **Review** by the review date, 90 days after the freeze. The server logs `account_hold_review_due` when one is late. A freeze never ends by itself.
9. **Release** only with the lawyer's written agreement. Erasing starts again seven days after release.

Use the account's `usr_` id. Put the case number in `reference`, never a name. Run these as the database owner in a `psql` session with history off (`\set HISTFILE /dev/null`).

## Freeze

It works on active and deleted accounts. For an active account, a freeze does not copy anything. Ask an engineer to save the named records the same day.

Always run all of it, including the first `SELECT ... FOR UPDATE`. That lock is what stops a deletion or an erase running at the same moment. Without it, records can be lost before the freeze counts.

A freeze keeps the person's own requests, and requests they offered on, replied to or were booked for. It does not keep another person's request they were only invited to or declined. If the paper names one, freeze that customer's account too, if the paper covers it. If the first statement returns no row, the id is wrong. `erased_at` with a date means the history is already gone.

```sql
BEGIN;
SELECT id, status, deleted_at, erased_at FROM users WHERE id = 'usr_ID' FOR UPDATE;
INSERT INTO account_holds(user_id, reference, placed_by) VALUES ('usr_ID', 'CASE NUMBER', 'YOUR NAME');
INSERT INTO audit_events(actor_id, actor_role, action, resource, resource_id, reason)
VALUES ('YOUR NAME', 'owner', 'account.hold_placed', 'user', 'usr_ID', 'CASE NUMBER');
COMMIT;
```

## Release

```sql
BEGIN;
UPDATE account_holds SET released_at = now(), released_by = 'YOUR NAME'
 WHERE user_id = 'usr_ID' AND reference = 'CASE NUMBER' AND released_at IS NULL;
INSERT INTO audit_events(actor_id, actor_role, action, resource, resource_id, reason)
VALUES ('YOUR NAME', 'owner', 'account.hold_released', 'user', 'usr_ID', 'CASE NUMBER');
COMMIT;
```

## Export

Record the export first, in the same transaction. Change the `source` list to what the paper names. `booking_messages` and `neighbor_messages` are message content.

```sql
BEGIN;
INSERT INTO audit_events(actor_id, actor_role, action, resource, resource_id, reason)
VALUES ('YOUR NAME', 'owner', 'account.history_exported', 'user', 'usr_ID', 'CASE NUMBER');
SELECT source, request_id, locked_at, payload FROM locked_history
 WHERE user_id = 'usr_ID' AND source IN ('requests') ORDER BY id;
COMMIT;
```

This table holds deleted accounts only. An active account's records are still in the ordinary tables, and there is no tested export for them: ask an engineer to write one that selects only what the paper names. Move the result straight to encrypted storage and delete the local copy after sending.
