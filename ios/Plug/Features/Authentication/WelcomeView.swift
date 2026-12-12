import AuthenticationServices
import SwiftUI
import GoogleSignIn

/// Separate method selection, verification and recovery; one model owns the session.
struct WelcomeView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: AuthenticationModel
    let environment: AppEnvironment

    private enum Page: Hashable { case welcome, email, phone, recovery, phoneRecovery, googleRecovery, appleRecovery }
    @State private var page: Page = .welcome
    @State private var creatingAccount: Bool?
    @State private var email = ""
    @State private var appleNotice = false
    @AppStorage("plug.lastAuthMethod") private var lastMethod = ""
    @State private var googlePending = false
    @State private var nonce = SignInNonce()
    @State private var phoneNumber = ""

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if page == .welcome {
                        Color.clear
                            .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 140 : 190)
                            .overlay {
                                Image("Neighborhood").resizable().scaledToFill().accessibilityHidden(true)
                            }
                            .clipped()
                            .overlay(alignment: .top) {
                                LinearGradient(colors: [PlugTokens.Color.paper.opacity(0.8), .clear],
                                               startPoint: .top, endPoint: .bottom)
                                    .frame(height: 92).allowsHitTesting(false)
                            }
                        PlugLogotype(size: 32)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        navigation
                    }
                    VStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 16) { content }
                            .disabled(googlePending)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if page != .welcome { Spacer(minLength: 16) }
                        ConsentNotice(environment: environment)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, page == .welcome ? 0 : 24)
                    .padding(.bottom, 4)
                    .frame(maxWidth: AuthLayout.contentWidth)
                    .frame(maxWidth: .infinity)
                }
                .frame(minHeight: viewport.size.height, alignment: .top)
            }
            .scrollDismissesKeyboard(.interactively)
            .id(page)
            .transition(.opacity)
        }
        .ignoresSafeArea(edges: page == .welcome ? .top : [])
        .background(PlugTokens.Color.paper.ignoresSafeArea())
        .alert("Apple sign-in is unavailable in this build", isPresented: $appleNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Choose Google or continue as a guest.")
        }
        .foregroundStyle(PlugTokens.Color.ink900)
        .buttonStyle(AuthActionStyle())
        .preferredColorScheme(.light)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: page)
    }

    private func home() {
        creatingAccount = nil
        email = ""
        phoneNumber = ""
        page = .welcome
        model.startOver()
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            HStack {
                Button { home() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 17, weight: .medium))
                        .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlugPressStyle())
                .accessibilityLabel("Back to welcome")
                Spacer()
                Button(action: home) {
                    PlugLogotype(size: PlugTokens.Layout.mark)
                        .frame(minWidth: 88, minHeight: PlugTokens.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlugPressStyle()).accessibilityLabel("PLUG home")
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
        (Bundle.main.object(forInfoDictionaryKey: "PlugAppleSignInEnabled") as? String) == "YES"
    }

    private var phoneEnabled: Bool {
        #if DEBUG
        if CommandLine.arguments.contains("-plug-ui-test-reset") {
            return ProcessInfo.processInfo.environment["PLUG_PHONE_SIGN_IN_ENABLED"] == "YES"
        }
        #endif
        return (Bundle.main.object(forInfoDictionaryKey: "PlugPhoneSignInEnabled") as? String) == "YES"
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .signedOut:
            selectedPage
        case .working(let step):
            ProgressView(title(for: step))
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
            StateMessage(title: "You are signed in.", detail: "Your requests will stay with this account.",
                         systemImage: "checkmark")
        case .failed(let message, let canRetry):
            StateMessage(title: "That did not work", detail: message, systemImage: "exclamationmark.triangle")
            if canRetry { retryButton }
            backToMethods
        case .offline(let retryPreserved):
            StateMessage(title: "You are offline",
                         detail: retryPreserved
                            ? "Nothing was lost. We will pick up where you left off once you are back online."
                            : "Reconnect and try again.",
                         systemImage: "wifi.slash")
            retryButton
        case .rateLimited(let retryAfterSeconds):
            StateMessage(title: "Too many attempts",
                         detail: "Wait about \(max(1, retryAfterSeconds / 60)) minutes, then try again.",
                         systemImage: "clock")
            startOverButton("Start over")
        case .unavailable(let message):
            // The message names the paths that still work, so this is not a dead end.
            StateMessage(title: "Sign-in is unavailable",
                         detail: page == .phone ? "Text-message sign-in is unavailable. Choose another method." : message,
                         systemImage: "message")
            selectedPage
        case .accountExists:
            StateMessage(title: "You already have an account",
                         detail: "Sign in with the same method to access your PLUG account.",
                         systemImage: "person.crop.circle")
            Button("Sign in") { home(); creatingAccount = false }
                .buttonStyle(AuthActionStyle(primary: true))
        case .accountNotFound:
            StateMessage(title: "Create an account first",
                         detail: "This sign-in method is not connected to a PLUG account yet.",
                         systemImage: "person.crop.circle")
            Button("Create account") { home(); creatingAccount = true }
                .buttonStyle(AuthActionStyle(primary: true))
        case .accountLinkConflict(let message):
            StateMessage(title: "That account already exists", detail: message, systemImage: "person.badge.key")
            Button("Sign in without merging guest activity") { home(); creatingAccount = false }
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
            providerChoices
        case .email:
            Text("Continue with email").plugText(.title)
            Text("Use the email address on your Google Account. Google will verify it and let you choose the account to use.")
                .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
            PlugTextField(title: "Email address", text: $email)
                .keyboardType(.emailAddress).textContentType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            PlugPrimaryButton(title: googlePending ? "Opening Google…" : "Continue with Google", isBusy: googlePending) {
                Task { await handleGoogle(hint: email.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            .disabled(!validEmail)
            backToMethods
        case .phone:
            if phoneEnabled {
                phoneEntry
            } else {
                StateMessage(title: "Phone sign-in is not available yet",
                             detail: "Text-message verification is being set up. You can use Google now, or continue as a guest from the welcome page.",
                             systemImage: "message")
            }
            backToMethods
        case .recovery:
            Text("How did you sign in?").plugText(.title)
            Button("Phone number") { page = .phoneRecovery }
            Button("Google") { page = .googleRecovery }
            Button("Apple") { page = .appleRecovery }
            backToMethods
        case .phoneRecovery:
            Text("Get a new sign-in code").plugText(.title)
            Text("Phone accounts do not use a password. Verify the same number with a new text message. If you lost that number, contact your mobile provider to recover it first.")
            if phoneEnabled {
                PlugPrimaryButton(title: "Continue with phone") { page = .phone }
            } else {
                Text("Text message sign-in is currently unavailable.").foregroundStyle(PlugTokens.Color.ink600)
            }
            backToMethods
        case .googleRecovery:
            Text("Recover your Google account").plugText(.title)
            Text("Your password is managed by Google. Recover it with Google, then return and choose Continue with Google.")
            if let url = URL(string: "https://accounts.google.com/signin/recovery") {
                Link("Open Google account recovery", destination: url)
            }
            backToMethods
        case .appleRecovery:
            Text("Recover your Apple Account").plugText(.title)
            Text("Your password is managed by Apple. Recover it with Apple, then return and sign in with Apple.")
            if let url = URL(string: "https://iforgot.apple.com") {
                Link("Open Apple account recovery", destination: url)
            }
            backToMethods
        }
    }

    private var validEmail: Bool {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
    }

    private var backToMethods: some View {
        Button("Other sign-in methods", action: home)
            .buttonStyle(PlugButtonStyle(kind: .tertiary))
    }

    private var providerChoices: some View {
        VStack(spacing: 12) {
            Group {
                if appleEnabled {
                    SignInWithAppleButton(.continue) { request in
                        request.requestedScopes = [.fullName]
                        request.nonce = nonce.hashedForApple
                    } onCompletion: { result in handleApple(result) }
                    .signInWithAppleButtonStyle(.black)
                    .frame(height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                } else {
                    Button { appleNotice = true } label: {
                        VStack(spacing: 1) {
                            Label("Continue with Apple", systemImage: "apple.logo").font(.headline)
                            Text("Unavailable in this build").font(.caption).foregroundStyle(.white.opacity(0.8))
                        }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Continue with Apple")
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .foregroundStyle(.white)
                            .background(.black, in: RoundedRectangle(cornerRadius: PlugShape.control))
                    }
                    .buttonStyle(PlugPressStyle())
                    .accessibilityHint("Unavailable in this build. Shows alternatives.")
                }
            }
            .lastUsed(lastMethod == "apple")
            Button { Task { await handleGoogle() } } label: {
                HStack(spacing: 10) {
                    if googlePending { ProgressView().controlSize(.small) }
                    else if let icon = Self.googleIcon {
                        Image(uiImage: icon).resizable().scaledToFit().frame(width: 22, height: 22)
                            .accessibilityHidden(true)
                    }
                    Text(googlePending ? "Opening Google…" : "Continue with Google")
                }
                .font(.headline)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(.white, in: RoundedRectangle(cornerRadius: PlugShape.control))
                .overlay { RoundedRectangle(cornerRadius: PlugShape.control).strokeBorder(PlugTokens.Color.ruleControl) }
            }
            .buttonStyle(PlugPressStyle())
            .accessibilityIdentifier("googleAuthButton")
            .lastUsed(lastMethod == "google")
            Button { page = .email } label: {
                Label("Continue with email", systemImage: "envelope")
            }
            .lastUsed(lastMethod == "email")
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 20) { secondaryMethods }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 0) { secondaryMethods }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(PlugTokens.Color.brandGreen)
            .buttonStyle(PlugPressStyle())
            .frame(minHeight: 44)
            Button { page = .recovery } label: {
                Text("Trouble signing in?").frame(minHeight: 44)
            }
                .font(.subheadline)
                .foregroundStyle(PlugTokens.Color.ink600)
                .buttonStyle(PlugPressStyle())
                .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private var secondaryMethods: some View {
        Button { page = .phone } label: {
            Text("Continue with phone").frame(minHeight: 44)
        }
        .lastUsed(lastMethod == "phone", below: true)
        Button { Task { await model.continueAsGuest() } } label: {
            Text("Continue as guest").frame(minHeight: 44)
        }
        .lastUsed(lastMethod == "guest", below: true)
    }

    // Reuse Google's unmodified bundled brand image; no remote image/font loading.
    private static let googleIcon: UIImage? = {
        guard let path = Bundle.main.path(forResource: "GoogleSignIn_GoogleSignIn", ofType: "bundle"),
              let bundle = Bundle(path: path) else { return nil }
        return UIImage(named: "google", in: bundle, compatibleWith: nil)
    }()

    @MainActor
    private func handleGoogle(hint: String? = nil) async {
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
                withPresenting: presenter, hint: hint, additionalScopes: nil, nonce: attempt.raw)
            guard let token = result.user.idToken?.tokenString else {
                model.providerFailed("Google did not complete sign-in. Please try again.")
                return
            }
            await model.signInWithGoogle(identityToken: token, nonce: attempt.raw, creatingAccount: creatingAccount, fromEmail: hint != nil)
            GIDSignIn.sharedInstance.signOut()
        } catch {
            if (error as NSError).code != GIDSignInError.canceled.rawValue {
                model.providerFailed("Google sign-in could not finish. Please try again.")
            }
        }
    }

    private var phoneEntry: some View {
        VStack(alignment: .leading, spacing: PlugSpacing.small) {
            Text("Continue with phone").plugText(.title)
            PlugTextField(title: "Phone number, including country code", text: $phoneNumber)
                .textContentType(.telephoneNumber)
                .keyboardType(.phonePad)
            Text("Include + and your country code, such as +1 312 555 0123 or +234 803 123 4567. We will text you a six-digit code; no password is needed.")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
            PlugPrimaryButton(title: "Send me a code") {
                Task { await model.sendCode(to: phoneNumber.trimmingCharacters(in: .whitespaces)) }
            }
            .disabled(AuthenticationModel.normalizedPhone(phoneNumber) == nil)
        }
    }

    private func codeEntry(challengeID: String, expiresAt: Date?, attemptsRemaining: Int?,
                           problem: AuthenticationState.CodeRejection?) -> some View {
        CodeEntryView(challengeID: challengeID, expiresAt: expiresAt, attemptsRemaining: attemptsRemaining,
                      problem: problem, environment: environment,
                      onSubmit: { code in Task { await model.verifyCode(code, challengeID: challengeID, creatingAccount: creatingAccount) } },
                      onStartOver: { page = .phone; model.startOver() },
                      onResend: { Task { await model.sendCode(to: phoneNumber) } })
    }

    private var consentUpdate: some View {
        VStack(alignment: .leading, spacing: PlugSpacing.medium) {
            StateMessage(title: "Our Terms have been updated",
                         detail: "Please review them before you continue.",
                         systemImage: "doc.text")
            Text("Review the notices below before continuing.").foregroundStyle(PlugTokens.Color.ink600)
            PlugPrimaryButton(title: "I agree") {
                Task { await model.acceptConsent() }
            }
        }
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
        Task { await model.signInWithApple(identityToken: identityToken, rawNonce: raw, creatingAccount: creatingAccount) }
    }

    private func title(for step: AuthenticationState.SignInStep) -> String {
        switch step {
        case .google: return "Signing you in with Google"
        case .apple: return "Signing you in with Apple"
        case .guest: return "Setting up a guest account"
        case .sendingCode: return "Sending your code"
        case .checkingCode: return "Checking your code"
        case .restoring: return "Checking your session"
        }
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
                Image(systemName: systemImage).font(.system(size: 17, weight: .regular))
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
    func lastUsed(_ active: Bool, below: Bool = false) -> some View {
        VStack(spacing: below ? 0 : 3) {
            if active && !below { lastUsedBadge }
            self
            if active && below { lastUsedBadge }
        }
    }

    private var lastUsedBadge: some View {
        Text("Last used").font(.caption.weight(.medium))
            .foregroundStyle(PlugTokens.Color.brandGreen)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(PlugTokens.Color.sunk, in: Capsule())
    }
}
