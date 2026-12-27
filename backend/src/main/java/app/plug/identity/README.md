# identity

Accounts, sign-in, sessions and staff accounts.

- `AuthController` (`/v1/auth`): Apple, Google, phone code, guest, refresh, logout.
- `MeController` (`/v1/me`): account, consent, sessions. `StaffController`: staff invites, login, `/v1/admin/staff`.
- `AccountService`, `SessionService`, `PhoneVerificationService`, `StaffAccounts`: the rules.
- `IdentityRepository`, `SessionRepository`, `PhoneChallengeRepository`: SQL (parameterised).
- `AppleIdentityVerifier`, `GoogleIdentityVerifier`, `TwilioPhoneCodeSender`, `DevelopmentPhoneCodeSender`: outside providers.
- `AuditLog`, `OtpRateLimiter`, `Secrets`.

Imports `foundation` and `security`. Must not import `request`.
