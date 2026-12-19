# Local restore rehearsal

On December 19, 2026, the development API and two disposable PostGIS 16 instances completed a logical dump and restore. The snapshot age at the simulated incident was at most 505 ms. The elapsed time from incident to authenticated retrieval of the submitted request was 7.493 seconds.

The first attempt on December 18 stopped because the destination image already contained the Tiger schema. The drill now creates a clean database from template0 on the second instance. It preserves the source while verifying row counts, the latest audit reference, exclusion of a known later signup and an authenticated read using the original customer session.

Reproduce with `node tools/local-restore-drill.mjs`. The [restore runbook](../../docs/runbooks/database-restore.md) describes the measurement boundaries. This tiny synthetic dataset does not establish staging RPO or RTO. Managed backups, representative data volume, access controls, cutover and reconciliation remain outstanding.
