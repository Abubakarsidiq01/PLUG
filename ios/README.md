# iOS

Person One owns the entire project under [the ownership policy](../docs/OWNERSHIP.md). Open `Plug.xcodeproj`, select the `Plug` scheme and run on iOS 17 or later.

The shared Debug launch scheme enables requests and points to the Mac's loopback API on port 8080. Run the backend with `PLUG_REQUESTS_V2_ENABLED=true` and `PLUG_PROVIDER_INBOX_ENABLED=true` to exercise Ask, Activity and provider booking. Leave supplier messaging off for app-only testing. For staging on a physical phone, use a reachable staging HTTPS URL. Release configuration remains separate.

Activity links back to Ask. Provider profiles also get an Inbox tab.

## Checking a place

Use a pilot backend with Live Checks enabled and set `PLUG_LIVE_CHECKS_ENABLED=YES` in the app’s Debug environment. Open a directory place from Home to choose crowds, wait time, opening status or parking. A search like “parking spots at Campus Gym” can open the relevant report directly. A place name alone or a question with multiple topics leaves the choice open.

Select **Set an alert** to choose the condition. A matching recent or confirmed report can trigger immediately. The app checks every minute for up to 15 minutes while the screen is active. Closing the page or changing the topic stops the watch. Background push delivery is unavailable. **Ask something else** uses the regular place question flow and has no automatic alert.

A **Live Check** invites Scouts separately. To test concurrent use, start a crowd check, dismiss the place, reopen it from Home and choose parking. The original check should still be manageable from Now.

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

A Release build reads its server from the `PLUG_RELEASE_API_URL` build setting, empty until a server
is deployed. It stops with an error while that address or a Google client id is missing or invalid.

Tokens live in the Keychain and nowhere else — not `UserDefaults`, not a file, not a log
line, not an analytics property, not a crash breadcrumb. `SessionStore` is the only type
that touches session tokens. Signing out clears the phone at once, then calls the server's
revoke endpoint. If that fails, the ended session waits in its own Keychain item and is retried at
launch, on return to the app and after a sign-in, because clearing only the device leaves a working
session behind. The first launch after a reinstall clears what the earlier install left there.

## Boundaries

- `App` — composition and environment selection
- `Core/Networking` — transport and API models
- `Core/DesignSystem` — reusable tokens/components
- `Core/Models`, `Storage`, `Utilities` — shared client concerns
- `Features` — feature-owned screens and state
- `Resources` — assets and non-secret configuration

The authentication and request flows live under `Features`. The tab layout is composed in `App/PlugApp.swift`; Activity and Profile are in `Features/Activity/ActivityView.swift` and `Features/Profile/ProfileView.swift`.
