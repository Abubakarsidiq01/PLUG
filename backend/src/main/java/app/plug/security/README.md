# security

Turns a bearer token into the caller.

- `SessionAuthenticationFilter`: reads the token; invalid credentials stay anonymous so one entry point produces every 401.
- `SessionAuthenticator`: resolves the token against stored sessions.
- `PlugPrincipal`: the authenticated caller, never carries the token.
- `AdminStepUpAuthorization`: second-factor check for `/v1/admin` routes.

No imports from other `app.plug` packages. Wired into the filter chain by `foundation.SecurityConfiguration`.
