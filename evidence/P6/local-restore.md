# Local restore rehearsal

On December 19, 2026, the development API and two disposable PostGIS 16 instances completed a logical dump and restore. The snapshot age at the simulated incident was at most 505 ms. The elapsed time from incident to authenticated retrieval of the submitted request was 7.493 seconds.

The first attempt on December 18 stopped because the destination image already contained the Tiger schema. The drill now creates a clean database from template0 on the second instance. It preserves the source while verifying row counts, the latest audit reference, exclusion of a known later signup and an authenticated read using the original customer session.

Reproduce with `node tools/local-restore-drill.mjs`. The [restore runbook](../../docs/runbooks/database-restore.md) describes the measurement boundaries. This tiny synthetic dataset does not establish staging RPO or RTO. Managed backups, representative data volume, access controls, cutover and reconciliation remain outstanding.

## V31 follow-up and binary rollback

The V31 restoration took 8.360 seconds with a snapshot age bound of 571 ms. A repeat after adding explicit binary selection to the harness took 8.079 seconds with a 514 ms bound. Both verified the same database and authenticated read checks above.

Run `node tools/local-rollback-drill.mjs` from a full checkout with Docker, Java 21, Node 22 and tar. The script builds the current API and the previous merged V30 revision 5d92d07. It uses only a fresh local database. The previous binary creates a session and submits a request. The current one migrates to V31 and verifies the original request before submitting another. The previous binary then reads the new request and submits a third on the migrated database. Finally the current API verifies all three requests with the original token. No migration is reversed.

The scripted run took 3.948 seconds from starting the previous binary through successful read and write after rollback. The earlier manual run took 3.568 seconds. Both had the background routing worker off to keep submitted state deterministic. Staging rollout, traffic cutover, live workers and availability during deployment still require verification.
