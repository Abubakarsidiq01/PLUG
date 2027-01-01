import AuthenticationServices
import SwiftUI
import GoogleSignIn

/// Separate method selection, verification and recovery; one model owns the session.
struct WelcomeView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: AuthenticationModel
    let environment: AppEnvironment

    private enum Page: Hashable { case welcome, phone, recovery, phoneRecovery, googleRecovery, appleRecovery }
    @State private var page: Page = .welcome
    private static let deletedText = "Your account is deleted. Your history is locked for 30 days, then erased. A few records stay longer, as the Privacy Policy explains."
    @AppStorage("lastAuthMethod") private var lastMethod = ""
    // A guest may explicitly choose an existing account after a link conflict.
    @State private var existingOnly = false
    @State private var adultConfirmed = false
    /// The re-accept screen drops the welcome header so the notice links stay in view.
    private var showsWelcomeHeader: Bool {
        if case .consentRequired = model.state { return false }
        return page == .welcome
    }
    /// The drawn street and its glass panel; large text gets plain paper instead.
    private var showsStreet: Bool { showsWelcomeHeader && !typeSize.isAccessibilitySize }
    /// Waiting, error and account messages use quieter inks, so the panel is solid under them.
    private var solidPanel: Bool {
        if case .signedOut = model.state { return existingOnly || model.accountDeleted }
        return true
    }
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var headlineBottom: CGFloat = 0
    @State private var scrolled = false
    private var accountIntent: Bool? { existingOnly ? false : nil }
    @State private var googlePending = false
    @State private var hasGuestSession = false
    @State private var nonce = SignInNonce()
    @State private var phoneNumber = ""
    @ScaledMetric(relativeTo: .title3) private var methodIconSize: CGFloat = 22

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if showsWelcomeHeader {
                        header
                        Text("Ask for a service or ask about a place nearby.")
                            .plugText(.hero)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, PlugTokens.Space.s6)
                            .padding(.top, PlugTokens.Space.s8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityAddTraits(.isHeader)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("welcome")).maxY } action: { headlineBottom = $0 }
                        Spacer(minLength: showsStreet ? PlugTokens.Space.s16 : PlugTokens.Space.s6)
                    } else if page != .welcome {
                        navigation
                    }
                    VStack(alignment: .leading, spacing: showsStreet ? 0 : PlugTokens.Space.s6) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s6) { content }
                            .disabled(googlePending)
                            .frame(maxWidth: page == .welcome ? PlugTokens.Layout.authColumn + PlugTokens.Space.s12 : .infinity,
                                   alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .center)
                        if page != .welcome { Spacer(minLength: PlugTokens.Space.s4) }
                        ConsentNotice(environment: environment, onGlass: showsStreet && !solidPanel)
                            .padding(.top, showsStreet && onlyGuest ? PlugTokens.Space.s4 : 0)
                    }
                    .padding(.horizontal, showsStreet ? PlugTokens.Space.s4 : PlugTokens.Space.s6)
                    .padding(.top, showsStreet ? PlugTokens.Space.s2 : showsWelcomeHeader ? 0 : PlugTokens.Space.s8)
                    .padding(.bottom, PlugTokens.Space.s2)
                    .background {
                        if showsStreet { Color.clear.plugGlass(radius: PlugTokens.Radius.sheet, solid: solidPanel) }
                    }
                    .padding(.horizontal, showsStreet ? PlugTokens.Space.s2 : 0)
                    .frame(maxWidth: AuthLayout.contentWidth)
                    .frame(maxWidth: .infinity)
                }
                .frame(minHeight: viewport.size.height, alignment: .top)
                .coordinateSpace(name: "welcome")
                .background {
                    if showsStreet {
                        // Past both screen edges, so a pull on the page shows more sky or road.
                        let overrun = PlugTokens.Space.s16 * 2
                        PlugStreetScene(skyline: overrun + headlineBottom + PlugTokens.Space.s4)
                            .padding(.vertical, -overrun)
                            .ignoresSafeArea(edges: .horizontal)
                    }
                }
                .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY < -PlugTokens.Space.s2 } action: { scrolled = $0 }
            }
            .scrollDismissesKeyboard(.interactively)
            .id(page)
            .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                                              removal: .opacity))
        }
        .background(PlugTokens.Color.paper.ignoresSafeArea())
        .plugStatusStrip(hero: showsStreet, scrolled: scrolled)
        .foregroundStyle(PlugTokens.Color.ink900)
        .buttonStyle(AuthActionStyle())
        .animation(.plugSheet(reduceMotion: reduceMotion), value: page)
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            HStack {
                Button { page = .welcome; model.startOver() } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.medium))
                        .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to welcome")
                Spacer()
                Button { page = .welcome; model.startOver() } label: { PlugLogotype(size: PlugTokens.Layout.mark) }
                    .buttonStyle(.plain).accessibilityLabel("PLUG home")
                    .frame(minHeight: PlugTokens.minTouchTarget)
                Spacer()
                Color.clear.frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                    .accessibilityHidden(true)
            }
            .disabled(googlePending || model.isWorking)
            .padding(.horizontal, PlugTokens.Space.s2)
            .padding(.vertical, PlugTokens.Space.s1)
            PlugDivider()
        }
    }

    private var appleEnabled: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PLUG_TEST_APPLE_UNAVAILABLE"] == "YES" { return false }
        #endif
        return (Bundle.main.object(forInfoDictionaryKey: "PlugAppleSignInEnabled") as? String) == "YES"
    }

    /// The two client IDs, or nil unless they and the URL scheme that returns from Google are set.
    private static let googleIDs: (String, String)? = {
        guard let clientID = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String,
              let serverID = Bundle.main.object(forInfoDictionaryKey: "GIDServerClientID") as? String,
              clientID.hasSuffix(".apps.googleusercontent.com"),
              serverID.hasSuffix(".apps.googleusercontent.com") else { return nil }
        let reversedID = clientID.split(separator: ".").reversed().joined(separator: ".")
        let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        return urlTypes.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains(reversedID) == true }
            ? (clientID, serverID) : nil
    }()
    private var googleEnabled: Bool { Self.googleIDs != nil }
    /// No other way in is set up; there is nothing to recover either.
    private var onlyGuest: Bool { !googleEnabled && !appleEnabled && !phoneEnabled }

    private var phoneEnabled: Bool {
        #if DEBUG
        if CommandLine.arguments.contains("-plug-ui-test-reset") {
            return ProcessInfo.processInfo.environment["PLUG_PHONE_SIGN_IN_ENABLED"] == "YES"
        }
        #endif
        return (Bundle.main.object(forInfoDictionaryKey: "PlugPhoneSignInEnabled") as? String) == "YES"
    }

    private var header: some View {
        HStack(spacing: PlugTokens.Space.s2) {
            // A guest who came from Profile still holds a session and can go back to it.
            if hasGuestSession {
                Button { Task { await model.restore() } } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.medium))
                        .frame(width: PlugTokens.Space.s12, height: PlugTokens.Space.s12)
                        .background { if showsStreet { Color.clear.plugGlass() } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(googlePending || model.isWorking)
                .accessibilityLabel("Back")
                .accessibilityIdentifier("welcome-back")
            }
            PlugLogotype(size: 32)
                .padding(.horizontal, PlugTokens.Space.s4)
                .frame(minHeight: PlugTokens.Space.s12)
                .background { if showsStreet { Color.clear.plugGlass() } }
        }
        .task { hasGuestSession = await model.sessions.current()?.account.isGuest == true }
            .padding(.horizontal, PlugTokens.Space.s2)
            .padding(.top, PlugTokens.Space.s2)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .signedOut:
            selectedPage
        case .working(let step):
            ProgressView(title(for: step))
                .plugText(.bodySmall)
                .foregroundStyle(PlugTokens.Color.ink600)
                .frame(maxWidth: .infinity, minHeight: PlugTokens.Layout.stateMinHeight)
                .accessibilityLabel(title(for: step))
        case .awaitingCode(let challengeID, let expiresAt, let attemptsRemaining):
            codeEntry(challengeID: challengeID, expiresAt: expiresAt,
                      attemptsRemaining: attemptsRemaining, problem: nil)
        case .codeRejected(let challengeID, let reason):
            codeEntry(challengeID: challengeID, expiresAt: nil, attemptsRemaining: nil, problem: reason)
        case .consentRequired:
            consentUpdate
        case .signedIn:
            StateMessage(title: "You’re signed in", detail: "Your requests stay with this account.",
                         systemImage: "checkmark")
        case .failed(let message, let canRetry):
            StateMessage(title: "Couldn’t sign you in", detail: message, systemImage: "exclamationmark.triangle")
            if canRetry { retryButton }
            backToMethods
        case .offline(let retryPreserved):
            StateMessage(title: "You’re offline",
                         detail: retryPreserved
                            ? "Nothing was lost. We’ll pick up where you left off when you’re back online."
                            : "Reconnect and try again.",
                         systemImage: "wifi.slash")
            retryButton
        case .rateLimited(let retryAfterSeconds):
            let minutes = max(1, retryAfterSeconds / 60)
            StateMessage(title: "Too many attempts",
                         detail: "Wait about \(minutes) \(minutes == 1 ? "minute" : "minutes"), then try again.",
                         systemImage: "clock")
            startOverButton("Start over")
        case .unavailable(let message):
            // The message names the paths that still work, so this is not a dead end.
            StateMessage(title: "Sign-in is unavailable",
                         detail: page == .phone ? "Text-message sign-in isn’t available right now. Choose another method below." : message,
                         systemImage: "message")
            selectedPage
        case .accountExists, .accountNotFound:
            StateMessage(title: "Check your account", detail: "Try another sign-in method below.", systemImage: "person.crop.circle")
            backToMethods
        case .accountLinkConflict(let message):
            StateMessage(title: "That account already exists", detail: message, systemImage: "person.badge.key")
            Text("Your guest activity will stay separate if you switch accounts.")
                .plugText(.bodySmall)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            Button("Use existing account") {
                existingOnly = true
                page = .welcome
                model.startOver()
            }
            backToMethods
        case .notificationsDenied:
            // Notifications are declined, not sign-in. The manual path is still open, which
            // is the difference between a permission state and a dead end.
            StateMessage(title: "Notifications are off",
                         detail: "You can still ask for what you need and check back in the app for replies.",
                         systemImage: "bell.slash")
            selectedPage
        }
    }

    @ViewBuilder
    private var selectedPage: some View {
        switch page {
        case .welcome:
            VStack(spacing: PlugTokens.Space.s2) {
                if model.accountDeleted {
                    Text(Self.deletedText)
                        .plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("account-deleted")
                        .task {
                            // VoiceOver drops an announcement made while the Settings sheet is still closing.
                            try? await Task.sleep(for: .seconds(1))
                            guard !Task.isCancelled else { return }
                            AccessibilityNotification.Announcement(Self.deletedText).post()
                        }
                        .onDisappear { model.dismissAccountDeleted() }
                }
                if existingOnly {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                        Text("Choose the method linked to your existing account.")
                            .plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Cancel") { existingOnly = false }
                            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                AdultConfirmation(isOn: $adultConfirmed, onGlass: showsStreet && !solidPanel)
                providerChoices.disabled(!adultConfirmed)
                if !onlyGuest {
                    secondaryActions
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .buttonStyle(.plain)
                        .plugText(.label)
                        .foregroundStyle(showsStreet && !solidPanel ? PlugTokens.Color.ink900 : PlugTokens.Color.brandGreen)
                }
            }
        case .phone:
            phoneEntry
            backToMethods
        case .recovery:
            Text("How did you sign in?").plugText(.title)
            if phoneEnabled { Button("Phone number") { page = .phoneRecovery } }
            if googleEnabled { Button("Google") { page = .googleRecovery } }
            if appleEnabled { Button("Apple") { page = .appleRecovery } }
            backToMethods
        case .phoneRecovery:
            Text("Get a new sign-in code").plugText(.title)
            Text("Phone accounts don’t use a password. Verify the same number with a new text message. If you lost access to that number, contact your mobile provider first.")
                .plugText(.body)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            if phoneEnabled {
                AdultConfirmation(isOn: $adultConfirmed)
                PlugPrimaryButton(title: "Continue with phone") { page = .phone }
                    .disabled(!adultConfirmed)
            } else {
                Text("Text-message sign-in isn’t available right now.").plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
            }
            backToMethods
        case .googleRecovery:
            Text("Recover your Google account").plugText(.title)
            Text("Your password is managed by Google. Recover it there, then come back and choose Continue with Google.")
                .plugText(.body)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            if let url = URL(string: "https://accounts.google.com/signin/recovery") {
                Link("Open Google account recovery", destination: url)
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .frame(minHeight: PlugTokens.minTouchTarget, alignment: .leading)
            }
            backToMethods
        case .appleRecovery:
            Text("Recover your Apple Account").plugText(.title)
            Text("Your password is managed by Apple. Recover it there, then come back and sign in with Apple.")
                .plugText(.body)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            if let url = URL(string: "https://iforgot.apple.com") {
                Link("Open Apple account recovery", destination: url)
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .frame(minHeight: PlugTokens.minTouchTarget, alignment: .leading)
            }
            backToMethods
        }
    }

    @ViewBuilder private var secondaryActions: some View {
        Button { page = .recovery } label: {
            Text("Trouble signing in?").underline(showsStreet)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .contentShape(Rectangle())
        }
    }

    private var backToMethods: some View {
        Button("Other sign-in methods") { page = .welcome; model.startOver() }
            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
    }

    private func methodLabel<Icon: View>(_ title: String, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: PlugTokens.Space.s3) {
            icon()
                .frame(width: methodIconSize, height: methodIconSize)
                .accessibilityHidden(true)
            Text(title)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var providerChoices: some View {
        VStack(spacing: PlugTokens.Space.s2) {
            if appleEnabled {
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.fullName]
                    request.nonce = nonce.hashed
                } onCompletion: { result in handleApple(result) }
                .signInWithAppleButtonStyle(.black)
                .frame(maxWidth: .infinity).frame(height: PlugShape.buttonHeight)
                .clipShape(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                // Apple's button does not follow PlugButtonStyle, so it is dimmed here while disabled.
                .opacity(adultConfirmed ? 1 : 0.4)
                .lastUsed(lastMethod == "apple")
            }
            if googleEnabled {
                Button { Task { await handleGoogle() } } label: {
                    methodLabel("Continue with Google") {
                        if googlePending {
                            ProgressView().controlSize(.small)
                        } else if let icon = Self.googleIcon {
                            Image(uiImage: icon).resizable().scaledToFit().frame(width: PlugTokens.Layout.icon, height: PlugTokens.Layout.icon)
                        }
                    }
                }
                .accessibilityIdentifier("googleAuthButton")
                .solidFill()
                // "email" was the same Google sign-in under an earlier name.
                .lastUsed(lastMethod == "google" || lastMethod == "email")
            }
            if phoneEnabled {
                Button { page = .phone } label: {
                    methodLabel("Continue with phone") { Image(systemName: "phone") }
                }
                .solidFill()
                .lastUsed(lastMethod == "phone")
            }
            Button { Task { await model.continueAsGuest() } } label: {
                methodLabel("Continue as guest") { Image(systemName: "person") }
            }
            .buttonStyle(PlugButtonStyle(kind: onlyGuest ? .primary : .secondary))
            .solidFill()
            .lastUsed(lastMethod == "guest" && !onlyGuest)
            if onlyGuest {
                Text("Guests can’t offer services.").plugText(.bodySmall)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // Reuse Google's unmodified bundled brand image; no remote image/font loading.
    private static let googleIcon: UIImage? = {
        guard let path = Bundle.main.path(forResource: "GoogleSignIn_GoogleSignIn", ofType: "bundle"),
              let bundle = Bundle(path: path) else { return nil }
        return UIImage(named: "google", in: bundle, compatibleWith: nil)
    }()

    @MainActor
    private func handleGoogle() async {
        guard !googlePending else { return }
        guard let (clientID, serverID) = Self.googleIDs else {
            model.providerFailed("Google sign-in is not available yet. Please choose another sign-in method.")
            return
        }
        guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController else { return }
        var presenter = root
        while let presented = presenter.presentedViewController { presenter = presented }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID, serverClientID: serverID)
        await model.continueWithGoogle(creatingAccount: accountIntent, identityToken: { nonce in
            // Only while Google's sheet is up; after that the model's state covers the wait.
            googlePending = true
            defer { googlePending = false }
            return try await GIDSignIn.sharedInstance.signIn(
                withPresenting: presenter, hint: nil, additionalScopes: nil, nonce: nonce)
                .user.idToken?.tokenString
        }, forgetGoogle: { GIDSignIn.sharedInstance.signOut() })
    }

    private var phoneEntry: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            Text("Continue with phone").plugText(.title)
            PlugTextField(title: "Phone number, including country code", text: $phoneNumber,
                          error: AuthenticationModel.isNonUSPhone(phoneNumber) ? AuthenticationModel.nonUSPhoneMessage : nil)
                .textContentType(.telephoneNumber)
                .keyboardType(.phonePad)
            Text("US numbers only for now. Start with +1, such as +1 312 555 0123. We’ll text you a six-digit code. No password needed.")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            PlugPrimaryButton(title: "Send me a code") {
                Task { await model.sendCode(to: phoneNumber.trimmingCharacters(in: .whitespaces)) }
            }
            .disabled(AuthenticationModel.normalizedPhone(phoneNumber) == nil
                      || AuthenticationModel.isNonUSPhone(phoneNumber))
        }
    }

    private func codeEntry(challengeID: String, expiresAt: Date?, attemptsRemaining: Int?,
                           problem: AuthenticationState.CodeRejection?) -> some View {
        CodeEntryView(challengeID: challengeID, expiresAt: expiresAt, attemptsRemaining: attemptsRemaining,
                      problem: problem, environment: environment,
                      onSubmit: { code in Task { await model.verifyCode(code, challengeID: challengeID, creatingAccount: accountIntent) } },
                      onStartOver: { page = .phone; model.startOver() },
                      onResend: { Task { await model.sendCode(to: phoneNumber) } })
    }

    private var consentUpdate: some View {
        VStack(alignment: .leading, spacing: PlugSpacing.medium) {
            StateMessage(title: "Confirm your age",
                         detail: "PLUG is for people 18 or older, and our Terms now say so. Our Privacy Policy changed too: Home now sends your approximate search area to Apple Maps to list nearby places.",
                         systemImage: "doc.text")
            AdultConfirmation(isOn: $adultConfirmed)
            PlugPrimaryButton(title: "Agree to Terms and continue") {
                Task { await model.acceptConsent() }
            }
            .disabled(!adultConfirmed)
            Text("Under 18? You can’t use PLUG. Sign out, and ask the person who invited you to close your account.")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            Button("Sign out") {
                Task {
                    adultConfirmed = false
                    page = .welcome
                    await model.signOut()
                }
            }
            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
        }
        // The tick must be made here, not carried over from the welcome page.
        .onAppear { adultConfirmed = false }
    }

    private func startOverButton(_ title: String) -> some View {
        Button(title) { model.startOver() }
            .buttonStyle(AuthActionStyle())
            .frame(minHeight: PlugTokens.minTouchTarget)
    }

    private var retryButton: some View {
        Button("Try again") {
            if page == .welcome { Task { await model.retry() } }
            else { model.startOver() }
        }
            .buttonStyle(AuthActionStyle())
            .frame(minHeight: PlugTokens.minTouchTarget)
    }

    private func handleApple(_ result: Result<ASAuthorization, Error>) {
        guard case .success(let authorization) = result,
              let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let tokenData = credential.identityToken,
              let identityToken = String(data: tokenData, encoding: .utf8) else {
            // A cancelled sign-in is not a failure to report. Anything else that leaves us
            // without a token is reported as a retryable problem rather than a silent stop.
            if case .failure(let error) = result,
               (error as? ASAuthorizationError)?.code == .canceled {
                return
            }
            model.providerFailed("Apple sign-in could not finish. Please try again or choose another method.")
            return
        }
        let raw = nonce.raw
        // A fresh nonce for the next attempt, so one cannot be reused across two sign-ins.
        nonce = SignInNonce()
        Task { await model.signInWithApple(identityToken: identityToken, rawNonce: raw, creatingAccount: accountIntent) }
    }

    private func title(for step: AuthenticationState.SignInStep) -> String {
        switch step {
        case .google: return "Signing you in with Google…"
        case .apple: return "Signing you in with Apple…"
        case .guest: return "Setting up your guest account…"
        case .sendingCode: return "Sending your code…"
        case .checkingCode: return "Checking your code…"
        case .restoring: return "Checking your session…"
        }
    }
}

/// The 18+ confirmation, used before sign-in and when an account accepts new terms.
private struct AdultConfirmation: View {
    @Binding var isOn: Bool
    /// Words on glass are ink.900 only.
    var onGlass = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The switch keeps its own touches; the label lets them through to the row behind it,
            // so a tap anywhere toggles exactly once.
            Toggle(isOn: $isOn) { Text("I’m 18 or older").allowsHitTesting(false) }
                .plugText(.body).tint(PlugTokens.Color.brandGreen)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .background {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { isOn.toggle() }
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("adult-confirmation")
            if !isOn {
                Text("Confirm your age to continue.")
                    .plugText(.bodySmall).foregroundStyle(onGlass ? PlugTokens.Color.ink900 : PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A named state with one explanation and, where there is one, one action. The layout is
/// the same in every state so the screen does not jump as it moves between them.
struct StateMessage: View {
    let title: String
    let detail: String
    let systemImage: String

    var body: some View {
        // The title is its own static text, read first as a heading, so the state can be found
        // by its exact words; the symbol is decorative.
        VStack(alignment: .leading, spacing: PlugSpacing.small) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                Image(systemName: systemImage).font(.body)
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .accessibilityHidden(true)
                Text(title)
                    .plugText(.title2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(detail)
                .plugText(.body)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

private extension View {
    /// Outline buttons have no fill of their own; on glass they need one.
    func solidFill() -> some View {
        background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
    }

    var lastBadge: some View {
        let shape = RoundedRectangle(cornerRadius: PlugTokens.Radius.badge, style: .continuous)
        return Text("Last used").plugText(.caption).fontWeight(.medium)
            .foregroundStyle(PlugTokens.Color.ink600)
            .padding(.horizontal, PlugTokens.Space.s2)
            .background(PlugTokens.Color.card, in: shape)
            .overlay(shape.strokeBorder(PlugTokens.Color.rule200, lineWidth: PlugShape.rule))
    }

    func lastUsed(_ active: Bool) -> some View {
        overlay(alignment: .trailing) {
            if active { lastBadge.padding(.trailing, PlugTokens.Space.s4).allowsHitTesting(false) }
        }
    }
}
