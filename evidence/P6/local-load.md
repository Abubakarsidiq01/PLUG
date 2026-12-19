# Local API load · December 19, 2026

The first five-minute run left **80 of 100** accepted requests in submitted state. The worker selected the oldest 20 active requests on every tick. When providers had yet to reply, those rows kept their timestamps and monopolized the batch.

Migration V31 adds an internal check time and a queue index. The worker orders eligible rows by the later of the last check and the last state update. A check rotates the row without editing the public timestamp or revision. The database regression test covers a batch of 20 previously checked records competing with a newer submission.

## Reruns after the fix

Each scenario used 30 synthetic providers, a fresh PostGIS database, a local Java API and five minutes of traffic from one loopback IP. Customers attempted a creation each minute and alternated session reads with owned-request polls. The p95 column covers accepted HTTP operations only.

| Customers | Operation | Accepted | Rate limited | Unexpected errors | p95 ms |
| ---: | --- | ---: | ---: | ---: | ---: |
| 20 | Create | 100 | 0 | 0 | 72 |
| 20 | Session | 2,176 | 0 | 0 | 30 |
| 20 | Poll | 270 | 434 | 0 | 85 |
| 60 | Create | 150 | 150 | 0 | 49 |
| 60 | Session | 7,553 | 0 | 0 | 13 |
| 60 | Poll | 270 | 786 | 0 | 23 |

Both runs had zero submitted requests five seconds after traffic ended. Peak invitations were four per provider and six per request. HTTP 429 responses carried the rate_limited code and a positive retry interval. Draining submitted work includes requests ending with no coverage and does not demonstrate successful bookings.

Repeat with `node tools/local-load-drill.mjs` from the repository root. The shared IP budget restricts throughput. Run the manual's staging workload with representative traffic, agreed latency targets and pool telemetry before signing G6.
