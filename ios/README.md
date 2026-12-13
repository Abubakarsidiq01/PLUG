# iOS

Person One owns the entire project under [the ownership policy](../docs/OWNERSHIP.md). Open `Plug.xcodeproj`, select the `Plug` scheme and run on iOS 17 or later.

The shared Debug launch scheme enables requests and points to the Mac's loopback API on port 8080. Run the backend with `PLUG_REQUESTS_V2_ENABLED=true` and `PLUG_PROVIDER_INBOX_ENABLED=true` to exercise Ask, Activity and provider booking. Leave supplier messaging off for app-only testing. For staging on a physical phone, use a reachable staging HTTPS URL. Release configuration remains separate.

Activity links back to Ask. Provider profiles also get an Inbox tab.

## Sign in with Apple

Until configured, the Apple button explains availability and offers Google. Email uses the address as a Google sign-in hint. Only a verified provider session completes authentication. Before enabling it, provision the app identifier with Sign in with Apple, add the corresponding entitlement in `Plug/Resources/Plug.entitlements`, verify signing and set `PLUG_APPLE_SIGN_IN_ENABLED = YES`. Test the resulting login on a physical device.

Simulator builds sign ad hoc and need nothing from the portal:

```bash
xcodebuild test -project ios/Plug.xcodeproj -scheme Plug \
  -destination 'platform=iOS Simulator,id=YOUR-SIMULATOR-UUID' \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER=""
```

For everyday runs use `sh tools/ios-test.sh [unit|ui|all] [Target/Class[/test]]` instead: it
reuses one booted simulator named `plug-test` and one DerivedData per checkout, so a warm unit
rerun takes seconds, and `ui` starts and stops the fixture server on a free port itself.

Signing matters for the tests, not just for running: an unsigned build has no entitlement,
the Keychain refuses every call, and `KeychainStoreTests` can only skip.

## Configuration

| Scheme environment variable | What it is |
|---|---|
| `PLUG_API_URL` | The backend. Release builds require `https` and will not fall back. |

Tokens live in the Keychain and nowhere else — not `UserDefaults`, not a file, not a log
line, not an analytics property, not a crash breadcrumb. `SessionStore` is the only type
that touches them, and signing out calls the server's revoke endpoint before it clears the
device, because clearing only the device leaves a working session behind.

## Boundaries

- `App` — composition and environment selection
- `Core/Networking` — transport and API models
- `Core/DesignSystem` — reusable tokens/components
- `Core/Models`, `Storage`, `Utilities` — shared client concerns
- `Features` — feature-owned screens and state
- `Resources` — assets and non-secret configuration

The authentication and request flows live under `Features`. The tab layout, Activity and Profile are composed in `App/PlugApp.swift`.
