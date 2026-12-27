# foundation

Cross-cutting web plumbing: errors, request filters, limits, security wiring.

- `ApiException`, `ApiExceptionHandler`, `HttpErrors`: one error shape for every route.
- `CorrelationFilter`, `RequestLimitsFilter`: request id and per-address limits.
- `FixedWindowLimiter`: rate-limit counters; `SharedLimiterConfiguration` points them at the `rate_windows` table when a database exists.
- `SecurityConfiguration`: filter chain, deny by default, installs the session filter from `security`.
- `EnvironmentSafetyCheck`, `SentryScrubber`, `ExternalCall`, `JsonConfiguration`.

Imports from `security` (filter wiring) and `identity` (`CallerAddress`) only.
Nothing here should import `request`.
