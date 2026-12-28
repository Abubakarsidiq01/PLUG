import AuthenticationServices
import SwiftUI
import GoogleSignIn

/// Separate method selection, verification and recovery; one model owns the session.
struct WelcomeView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: AuthenticationModel
    let environment: AppEnvironment

    private enum Page: Hashable { case welcome, email, phone, recovery, phoneRecovery, googleRecovery, appleRecovery }
    @State private var page: Page = .welcome
    @AppStorage("lastAuthMethod") private var lastMethod = ""
    // A guest may explicitly choose an existing account after a link conflict.
    @State private var existingOnly = false
    @State private var adultConfirmed = false
    /// The re-accept screen drops the welcome header so the notice links stay in view.
    private var showsWelcomeHeader: Bool {
        if case .consentRequired = model.state { return false }
        return page == .welcome
    }
    private var accountIntent: Bool? { existingOnly ? false : nil }
    @State private var email = ""
    private var emailHint: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validEmail: Bool {
        emailHint.wholeMatch(of: #/[^@\s]+@[^@\s]+\.[^@\s]+/#) != nil
    }
    @State private var googlePending = false
    @State private var nonce = SignInNonce()
    @State private var phoneNumber = ""
    @ScaledMetric(relativeTo: .title3) private var methodIconSize: CGFloat = 22

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if showsWelcomeHeader {
                        header
                        Spacer(minLength: PlugTokens.Space.s4 + PlugTokens.Space.s1)
                        Text("Ask for a service or ask about a place nearby.")
                            .plugText(.display)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 390)
                            .padding(.horizontal, PlugTokens.Space.s6)
                            .frame(maxWidth: .infinity)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: PlugTokens.Space.s6)
                    } else if page != .welcome {
                        navigation
                    }
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s6) { content }
                            .disabled(googlePending)
                            .frame(maxWidth: page == .welcome ? PlugTokens.Layout.authColumn + PlugTokens.Space.s12 : .infinity,
                                   alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .center)
                        if page != .welcome { Spacer(minLength: PlugTokens.Space.s4) }
                        ConsentNotice(environment: environment)
                    }
                    .padding(.horizontal, PlugTokens.Space.s6)
                    .padding(.top, showsWelcomeHeader ? 0 : PlugTokens.Space.s8)
                    .padding(.bottom, PlugTokens.Space.s2)
                    .frame(maxWidth: AuthLayout.contentWidth)
                    .frame(maxWidth: .infinity)
                }
                .frame(minHeight: viewport.size.height, alignment: .top)
            }
            .scrollDismissesKeyboard(.interactively)
            .id(page)
            .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                                              removal: .opacity))
        }
        .background(PlugTokens.Color.paper.ignoresSafeArea())
        .overlay(alignment: .top) {
            if showsWelcomeHeader {
                GeometryReader { proxy in
                    PlugTokens.Color.sunk
                        .frame(height: proxy.safeAreaInsets.top)
                        .offset(y: -proxy.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
        }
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

    private var phoneEnabled: Bool {
        #if DEBUG
        if CommandLine.arguments.contains("-plug-ui-test-reset") {
            return ProcessInfo.processInfo.environment["PLUG_PHONE_SIGN_IN_ENABLED"] == "YES"
        }
        #endif
        return (Bundle.main.object(forInfoDictionaryKey: "PlugPhoneSignInEnabled") as? String) == "YES"
    }

    private var header: some View {
        VStack(spacing: PlugTokens.Space.s3) {
            PlugLogotype(size: 54).padding(.vertical, PlugTokens.Space.s8)
        }
        .padding(.top, PlugTokens.Space.s4 + PlugTokens.Space.s1)
        .frame(maxWidth: .infinity)
        .background(PlugTokens.Color.sunk)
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
            VStack(spacing: PlugTokens.Space.s3) {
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
                AdultConfirmation(isOn: $adultConfirmed)
                providerChoices.disabled(!adultConfirmed)
                secondaryActions
                .buttonStyle(.plain)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(PlugTokens.Color.brandGreen)
            }
        case .email:
            Text("Continue with email").plugText(.title)
            Text("This signs you in with a Google account. Enter the email linked to it, and Google will verify it before you continue.")
                .plugText(.body)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            PlugTextField(title: "Email address", text: $email)
                .keyboardType(.emailAddress).textContentType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Verify with Google") { Task { await handleGoogle() } }
                .buttonStyle(AuthActionStyle(primary: true))
                .disabled(!validEmail)
            backToMethods
        case .phone:
            if phoneEnabled {
                phoneEntry
            } else {
                StateMessage(title: "Phone sign-in isn’t available yet",
                             detail: "Text-message verification is being set up. You can use Google now, or continue as a guest from the welcome screen.",
                             systemImage: "message")
            }
            backToMethods
        case .recovery:
            Text("How did you sign in?").plugText(.title)
            if phoneEnabled { Button("Phone number") { page = .phoneRecovery } }
            Button("Google") { page = .googleRecovery }
            Button("Apple") { page = .appleRecovery }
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
            Text("Trouble signing in?")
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
        VStack(spacing: PlugTokens.Space.s3) {
            if appleEnabled {
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.fullName]
                    request.nonce = nonce.hashedForApple
                } onCompletion: { result in handleApple(result) }
                .signInWithAppleButtonStyle(.black)
                .frame(maxWidth: .infinity).frame(height: PlugTokens.Space.s12)
                .clipShape(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                // Apple's button does not follow PlugButtonStyle, so it is dimmed here while disabled.
                .opacity(adultConfirmed ? 1 : 0.4)
                .lastUsed(lastMethod == "apple")
            }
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
            .lastUsed(lastMethod == "google")
            Button { page = .email } label: {
                methodLabel("Continue with email") { Image(systemName: "envelope") }
            }
            .lastUsed(lastMethod == "email")
            if phoneEnabled {
                Button { page = .phone } label: {
                    methodLabel("Continue with phone") { Image(systemName: "phone") }
                }
                .lastUsed(lastMethod == "phone")
            }
            Button { Task { await model.continueAsGuest() } } label: {
                methodLabel("Continue as guest") { Image(systemName: "person") }
            }
            .buttonStyle(PlugButtonStyle(kind: .secondary))
            .lastUsed(lastMethod == "guest")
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
        guard let clientID = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String,
              let serverID = Bundle.main.object(forInfoDictionaryKey: "GIDServerClientID") as? String,
              clientID.hasSuffix(".apps.googleusercontent.com"),
              serverID.hasSuffix(".apps.googleusercontent.com") else {
            model.providerFailed("Google sign-in is not available yet. Please choose another sign-in method.")
            return
        }
        let reversedID = clientID.split(separator: ".").reversed().joined(separator: ".")
        let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        guard urlTypes.contains(where: { ($0["CFBundleURLSchemes"] as? [String])?.contains(reversedID) == true }) else {
            model.providerFailed("Google sign-in is not available yet. Please choose another sign-in method.")
            return
        }
        guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController else { return }
        var presenter = root
        while let presented = presenter.presentedViewController { presenter = presented }
        googlePending = true
        defer { googlePending = false }
        let attempt = SignInNonce()
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID, serverClientID: serverID)
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(
                withPresenting: presenter, hint: page == .email ? emailHint : nil, additionalScopes: nil, nonce: attempt.raw)
            guard let token = result.user.idToken?.tokenString else {
                model.providerFailed("Google did not complete sign-in. Please try again.")
                return
            }
            await model.signInWithGoogle(identityToken: token, nonce: attempt.raw, viaEmail: page == .email, creatingAccount: accountIntent)
            GIDSignIn.sharedInstance.signOut()
        } catch {
            if (error as NSError).code != GIDSignInError.canceled.rawValue {
                model.providerFailed("Google sign-in could not finish. Please try again.")
            }
        }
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
                    await model.signOut()
                    adultConfirmed = false
                    page = .welcome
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

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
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
                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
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
    var lastBadge: some View {
        let shape = RoundedRectangle(cornerRadius: PlugTokens.Radius.badge, style: .continuous)
        return Text("Last used").plugText(.caption).fontWeight(.medium)
            .foregroundStyle(PlugTokens.Color.ink600)
            .padding(.horizontal, PlugTokens.Space.s2).padding(.vertical, 2)
            .background(PlugTokens.Color.card, in: shape)
            .overlay(shape.strokeBorder(PlugTokens.Color.rule200, lineWidth: PlugShape.rule))
    }

    func lastUsed(_ active: Bool) -> some View {
        overlay(alignment: .topTrailing) {
            if active { lastBadge.padding(.trailing, PlugTokens.Space.s3).offset(y: -PlugTokens.Space.s2).allowsHitTesting(false) }
        }
    }
}
