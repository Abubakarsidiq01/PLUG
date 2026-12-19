# Runbook — Data loss or corruption requiring a restore

[Person One](../OWNERSHIP.md) owns incident response and the recovery decision.

## Steps

1. Pause inbound mutations and background writers through the deployment platform. Verify that writes have stopped before proceeding.
2. Identify the last known-good point in time. Do not guess — check the audit log.
3. Restore to a NEW instance. Never restore over the live one.
4. Verify the restored data: row counts, the latest audit event, a known request end to end.
5. Repoint the application, then run the smoke script before removing the maintenance flag.
6. Record the ACTUAL RPO and RTO achieved, not the target.
7. Reconcile anything written between the restore point and the incident, by hand, audited.
8. Write the incident note, including why the drill numbers differed from reality.

## After

- Incident note in `docs/incidents/` the same day
- Any new risk added to `open_risks` in `PROJECT_STATE.json`
- If the drill in Phase 6 did not cover this, add it

## Local rehearsal

Run `node tools/local-restore-drill.mjs` from the project root with Docker, Node 22 and JDK 21. The script creates two temporary PostGIS instances on loopback, starts the API with synthetic identity settings, backs up a submitted request, records a later guest signup and restores into a new instance. It checks account, session, request and audit counts, the latest audit reference, exclusion of the later signup and an authenticated read of the original request.

The snapshot age is an upper bound measured from the start of the dump to the simulated incident. Recovery time includes stopping the first API, starting the second database, restoring, restarting the API and reading the request. These are local measurements. G6 still requires a staging restore with realistic data volume, access controls, traffic cutover and reconciliation.
