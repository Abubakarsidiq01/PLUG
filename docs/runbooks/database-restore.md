# Runbook — Data loss or corruption requiring a restore

[Person One](../OWNERSHIP.md) owns incident response and the recovery decision.

Status: the scripts were proved on a disposable local database. Nothing is deployed, no backup is
scheduled, and no step against Neon or Fly has been run.

## Signal

`/health/ready` not `UP`, or wrong or missing data reported. There is no alert yet. Weekly, run the
restore check; if the newest `.dump.age` is older than 26 hours (proposal), the backup is broken.

## Owner setup, once

1. `brew install age` (not installed on the Mac today).
2. `age-keygen -o plug-backup.key`. Put the key file in the password manager plus one offline copy,
   never beside the backups. Lose it and every backup is useless.
3. In Neon, set the history window to 7 days. The default on paid plans is 1 day
   (neon.com/docs/introduction/plans, read 2026-12-29). History is billed at $0.20 per GB-month.

## Back up

Needs Docker running. Put the values in the shell from the password manager, never in a file in the repo.

    export PGHOST=<direct host> PGDATABASE=<db> PGUSER=<migration role> PGPASSWORD=...
    export PLUG_BACKUP_DIR=<synced folder outside Neon> PLUG_BACKUP_AGE_RECIPIENT=age1...
    tools/db-backup.sh full      # daily
    tools/db-backup.sh ledger    # hourly: ids and deletion times of deleted accounts

TLS is `verify-full` against the public root certificates. Files older than 30 days are removed after
each successful run. Deleted people stay inside old backups for up to 30 days: check the privacy text
says so. Nothing is scheduled yet, so until it is, a backup exists only when you run one.

## Weekly restore check

    PLUG_BACKUP_AGE_IDENTITY=<key file> tools/db-restore-check.sh <newest .dump.age>

It restores into a throwaway container with no network and prints the schema version, counts and
overdue erasures. It fails on a restore with no users.

## Restore

1. Stop all writers: `fly scale count 0`, then confirm with `fly status`.
2. Note the last good time (UTC) from audit events and logs. Do not guess.
3. If the old database still answers, run `tools/db-backup.sh ledger` against it now.
4. Neon available: create a NEW branch at that time. Never restore over the live one.
   Neon lost: create a new Postgres 16 database with PostGIS, set `PG*` to it with the migration role,
   run `tools/db-restore-check.sh <newest .dump.age> --target` (it refuses a database with tables),
   then create the app role and run `tools/db-grants.sql` (see `fly-neon-staging.md`).
5. Before any traffic, on the new database:
   - Place legal holds again, then delete again the accounts in the newest ledger. Follow every step
     of [Delete again](#delete-again). Until it is done, do not reopen to users: people deleted after
     the backup come back as live accounts. Do not hand-write the SQL.
   - Sign everyone out, so revoked sessions do not come back:
     `UPDATE sessions SET revoked_at=now(), revoked_reason='security_change' WHERE revoked_at IS NULL;`
   - If supplier messaging was ever on, check `sms_outbox` for queued rows and keep messaging off
     until they are dealt with, or people get texts twice.
6. Point the secrets at the new database, with the same pepper and keys. Keep SMS delivery and push
   off for the first start. `fly scale count 1`.
7. Check `/health/ready`, sign in, read one known request. Do not reopen to users while
   `erasures_overdue` is above 0.
8. Turn flags back on. Record the actual data loss and recovery time.

## Delete again

A restore brings back people who deleted their account after the backup, as live accounts.

Keep `PLUG_ACCOUNT_ERASURE_ENABLED=false` on every start until step 6. Requests must be switched on, or the server refuses.

1. `tools/db-backup.sh ledger` makes the list: one id, a comma and the deletion time a line. Decrypt the newest one with `age -d -i <key> <file>` to a temporary file only you can read, and count its lines with `wc -l`. If the old database still answers, make a new ledger first.
   Get the holds from the old database: `SELECT * FROM account_holds WHERE released_at IS NULL;`.
2. Migrate only. Start the server against the restored database with `PLUG_REAPPLY_DELETIONS=<file>` and no count. It updates the tables, refuses with `PLUG_REAPPLY_DELETIONS_COUNT` in the error, and stops before any job starts or account changes. A backup older than V44 has no table for holds until this has run.
3. Place any legal hold made after the backup again, as in [legal requests](legal-requests.md#freeze). Do this before step 4, so a held account keeps all its records.
4. Start it again with `PLUG_REAPPLY_DELETIONS=<file>`, `PLUG_REAPPLY_DELETIONS_COUNT=<lines>` and `PLUG_REAPPLY_DELETIONS_HOLDS=<holds not released>`. It closes each account that is still active the same way a normal deletion does, then exits. It changes nothing if a line is bad, if either number is wrong, or if it would close more than half of the active accounts. It is safe to run twice.
5. Check that the log says `deletions_reapplied` with the number of lines you listed. Delete the file. Remove all three options, or the server exits again.
6. Compare the holds with your list and the owner's folder once more. Only then turn `PLUG_ACCOUNT_ERASURE_ENABLED` back on.

The 30 days still count from the first deletion, so an account whose 30 days are over is erased within hours of step 6. Nothing runs the ledger on a schedule yet. Until that exists, run it after every backup: if the old database cannot be read, accounts deleted after the last ledger come back.

## First release of V44

Accounts deleted before V44 are erased within the first hour after it, if their 30 days are over. Before that release: stop every old server, start the new one with `PLUG_ACCOUNT_ERASURE_ENABLED=false`, place every legal hold, then turn erasure on. V44 gives up after waiting 5 seconds for a table lock; start it again when the database is quiet.

## Keep outside the database

`PLUG_IDENTITY_PEPPER` (lose it and nobody can sign back into their account), the age private key,
`PLUG_SUPPLIER_PHONE_KEY`, `PLUG_APNS_TOKEN_KEY`, database role names and passwords,
Apple and Google client ids, and the list of Fly secret
names and flag values.

## After

- Incident note in `docs/incidents/` the same day.
- Any new risk added to `open_risks` in `PROJECT_STATE.json`.
- Reconcile anything written between the restore point and the incident, by hand, audited.

## Local rehearsal

`node tools/local-restore-drill.mjs` (Docker, Node 22, JDK 21) restores synthetic data between two
disposable databases and reads it back through the API. It does not use the two scripts above. G6 still
requires a staging restore with realistic data, access controls, traffic cutover and reconciliation.
