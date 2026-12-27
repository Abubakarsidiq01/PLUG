# health

`HealthController` serves `GET /health` and `GET /health/ready`.
The security chain rejects proxy-forwarded requests to these routes
(see `SecurityConfiguration.directProbeOnly()`).
No imports from other `app.plug` packages; keep it that way.
