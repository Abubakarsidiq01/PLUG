# Database saturation

Person One owns the response. Investigate when pool utilization exceeds 80% or API p95 stays above its agreed latency objective for five minutes. Record the affected environment, version, start time and correlation IDs without request contents.

1. Compare busy and waiting connections, acquisition timeouts, database CPU, memory, I/O, lock waits and oldest transactions. Distinguish application pool waits from slow SQL. Check each instance separately.
2. Compare the first change in latency with deployments, traffic, retries and queue age. If errors followed a deployment, follow [rollback](bad-deploy.md). If the queue grows, use [queue recovery](queue-backlog.md).
3. Reduce nonessential work through existing controls. Preserve authentication and opt-out processing. Do not raise the pool size until the database connection budget across replicas and worker pools has been checked.
4. Review anonymized query fingerprints and execution plans on staging. Reproduce slow queries with representative data. Keep raw coordinates, request text, authentication values and personal information out of the incident record.
5. After mitigation, confirm pool headroom and accepted-request p95 for five minutes. Verify a real authorized transaction, denial of an unauthorized read and recovery of queue age. Record any remaining retries, timeouts or failed deliveries.
6. Add the incident and measured results to the incident log. Assign an owner and deadline to any follow-up.

## Local diagnostic

Run `node tools/local-load-drill.mjs` with Docker, Node 22 and Java 21 from the repository root. It builds the current API and uses new loopback PostGIS instances. It creates 30 synthetic providers and runs separate five-minute scenarios with 20 and 60 customers. Each customer attempts one creation per minute, polls an owned request and reads their session. HTTP 429 counts only with the expected response body and a positive retry interval.

All clients share a single loopback IP and therefore share rate limits. The reported p95 covers accepted operations per endpoint. Database queries check peak invitations per provider and request, and submitted work remaining five seconds after the traffic stops. This does not measure Hikari utilization or replace a staging load and saturation drill.

For a separate timeout and recovery check, run `node tools/local-saturation-drill.mjs`. The script creates its own database and holds an exclusive lock on its synthetic session table for eight seconds. It verifies ten blocked lookups, one overflow request, independent liveness and recovery with the same token. Never apply this lock to a shared database.
