# Local database saturation · December 19, 2026

The first run returned HTTP 401 for eleven valid session reads while PostgreSQL was blocked. The authentication filter now stops dispatch and sends the documented generic 500 error on a failed transaction or database lookup. A completed lookup with an invalid token still returns 401.

The rerun used the API's ten-connection pool and disposable PostGIS. An exclusive lock held the session table for eight seconds. The test observed ten waiting connections before issuing one additional request.

| Check | Observed |
| --- | --- |
| Ten blocked statements | 5,013–5,584 ms including HTTP and connection setup |
| Extra request waiting for a connection | 3,012 ms |
| Error bodies | Eleven internal_error responses without an authentication challenge, token or SQL details |
| Independent liveness | HTTP 200 during contention |
| Recovery | Same bearer token worked after lock release |
| Deadlocks | No increase |

Repeat using [the runbook](../../docs/runbooks/database-saturation.md). This measured contention on one local instance. The staging drill, pool headroom under representative load and availability across instances remain open.
