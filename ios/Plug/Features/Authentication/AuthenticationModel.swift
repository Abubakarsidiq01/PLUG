import Combine
import Foundation
import GoogleSignIn
import OSLog

/// One view model for the whole sign-in flow, owning exactly one state enum.
///
/// It never stores a token itself: the tokens go straight to the SessionStore, which puts
/// them in the Keychain. What this type holds is the state a screen draws, and none of the
/// values in it are secret.
@MainActor
final class AuthenticationModel: ObservableObject {
    @Published private(set) var state: AuthenticationState = .signedOut
    /// True after a deletion, until the sign-in page has shown it once.
    @Published private(set) var accountDeleted = false

    var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    private let client: APIClient
    let sessions: SessionStore
    private let consentVersion: String
    private let defaults: UserDefaults
    private var observers: [AnyCancellable] = []
    private var rechecking = false
    private let log = Logger(subsystem: "app.plug", category: "Authentication")

    init(client: APIClient, sessions: SessionStore, consentVersion: String = PlugConsent.version,
         defaults: UserDefaults = .standard) {
        self.client = client
        self.sessions = sessions
        self.consentVersion = consentVersion
        self.defaults = defaults
        defaults.removeObject(forKey: SavedPlace.sharedKey)
        observers = [
            NotificationCenter.default.publisher(for: Self.sessionDoubted).sink { [weak self] _ in
                Task { await self?.recheckSession() }
            },
            NotificationCenter.default.publisher(for: Self.signInWanted).sink { [weak self] _ in
                Task { @MainActor in self?.startOver() }
            }
        ]
    }

    // MARK: Signals from the signed-in screens

    /// A call was refused because the session ended or newer terms are waiting.
    nonisolated static let sessionDoubted = Notification.Name("plug.session.doubted")
    /// A guest chose to create an account or sign in, outside Profile.
    nonisolated static let signInWanted = Notification.Name("plug.session.signInWanted")

    /// Screens pass every refusal here; only the two that the sign-in flow answers are sent on.
    nonisolated static func report(_ error: Error) {
        guard let api = error as? APIError,
              api.code == "unauthenticated" || api.fieldCode == "consent_required" else { return }
        NotificationCenter.default.post(name: sessionDoubted, object: nil)
    }

    /// Asks the server about the session the screens use. A late refusal of a session that was
    /// refreshed or replaced since signs nobody out, and neither does a lost connection.
    func recheckSession() async {
        guard case .signedIn(let shown) = state, !rechecking else { return }
        rechecking = true
        defer { rechecking = false }
        var asked: String?
        do {
            let accessToken = try await sessions.validAccessToken()
            asked = accessToken
            let me: Me = try await client.send(Endpoint.get("v1/me", accessToken: accessToken), as: Me.self)
            let session = try await sessions.update(account: me.account, consent: me.consent, ifAccessToken: accessToken)
            guard case .signedIn(let now) = state, now.account.userId == shown.account.userId else { return }
            if let session { show(session) } else { state = .signedOut }
        } catch let error as APIError where error.code == "unauthenticated" {
            let held = await sessions.current()
            guard held == nil || held?.accessToken == asked,
                  case .signedIn(let now) = state, now.account.userId == shown.account.userId else { return }
            state = .signedOut
            await sessions.forget()
        } catch { /* The screen that was refused keeps its own message. */ }
    }

    /// Called at launch. A session restored from the Keychain is proved against the server
    /// before the app treats the person as signed in, so a session revoked on another
    /// device shows as signed out here rather than as a screen that fails on first use.
    func restore() async {
        state = .working(.restoring)
        guard await sessions.restore() != nil else {
            state = .signedOut
            return
        }
        do {
            let accessToken = try await sessions.validAccessToken()
            let me: Me = try await client.send(Endpoint.get("v1/me", accessToken: accessToken), as: Me.self)
            guard let session = try await sessions.update(account: me.account, consent: me.consent,
                                                          ifAccessToken: accessToken) else {
                state = .signedOut
                return
            }
            show(session)
        } catch {
            await handleRestoreFailure(error)
        }
    }

    func continueAsGuest() async {
        if await sessions.current()?.account.isGuest == true {
            await restore()
            return
        }
        await signIn(step: .guest) {
            try await self.client.send(
                try Endpoint.post("v1/auth/guest", body: ConsentBody(consentVersion: self.consentVersion)),
                as: Session.self)
        }
    }

    /// `identityToken` and `rawNonce` come from ASAuthorizationAppleIDCredential. The app
    /// verifies nothing about the token: verification is the server's job, because a client
    /// that decides a token is valid is a client an attacker can rewrite.
    func signInWithApple(identityToken: String, rawNonce: String, creatingAccount: Bool? = nil) async {
        await signIn(step: .apple) {
            let guestToken = creatingAccount != false ? try await self.guestAccessToken() : nil
            return try await self.client.send(
                try Endpoint.post("v1/auth/apple",
                                  body: ProviderBody(identityToken: identityToken, nonce: rawNonce,
                                                  consentVersion: self.consentVersion,
                                                  intent: creatingAccount.map { $0 ? "sign_up" : "sign_in" }),
                                  // Sent only when the caller is a guest, which is what
                                  // upgrades that account in place instead of making a
                                  // second one and losing what the guest had started.
                                  accessToken: guestToken),
                as: Session.self)
        }
    }

    func providerFailed(_ message: String) {
        state = .failed(message: message, canRetry: true)
    }

    /// One Google attempt. The two closures are the Google SDK, so the order here can be tested:
    /// the SDK keeps its own tokens, and they are dropped before PLUG is called.
    func continueWithGoogle(viaEmail: Bool = false, creatingAccount: Bool? = nil,
                            identityToken: @MainActor (_ hashedNonce: String) async throws -> String?,
                            forgetGoogle: @MainActor () -> Void) async {
        let nonce = SignInNonce()
        let token: String?
        do {
            defer { forgetGoogle() }
            token = try await identityToken(nonce.hashed)
        } catch {
            googleFailed(error)
            return
        }
        guard let token else {
            providerFailed("Google did not complete sign-in. Please try again.")
            return
        }
        await signInWithGoogle(identityToken: token, nonce: nonce.raw, viaEmail: viaEmail, creatingAccount: creatingAccount)
    }

    /// The type carries the error domain. The number alone does not: AppAuth's network error is
    /// also -5, and reading that as a cancel made a dropped connection look like nothing happened.
    private func googleFailed(_ error: Error) {
        if (error as? GIDSignInError)?.code == .canceled { return }
        let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error ?? error
        if let network = cause as? URLError, isOffline(network) {
            state = .offline(retryPreserved: false)
        } else {
            providerFailed("Google sign-in could not finish. Please try again.")
        }
    }

    func signInWithGoogle(identityToken: String, nonce: String, viaEmail: Bool = false, creatingAccount: Bool? = nil) async {
        await signIn(step: .google, viaEmail: viaEmail) {
            let guestToken = creatingAccount != false ? try await self.guestAccessToken() : nil
            return try await self.client.send(
                try Endpoint.post("v1/auth/google",
                                  body: ProviderBody(identityToken: identityToken, nonce: nonce,
                                                  consentVersion: self.consentVersion,
                                                  intent: creatingAccount.map { $0 ? "sign_up" : "sign_in" }), accessToken: guestToken),
                as: Session.self)
        }
    }

    static func normalizedPhone(_ input: String) -> String? {
        let compact = input.filter { !" ()-.".contains($0) && !$0.isWhitespace }
        guard compact.range(of: "^\\+[1-9][0-9]{7,14}$", options: .regularExpression) != nil else { return nil }
        return compact
    }

    static let nonUSPhoneMessage = "PLUG can text US numbers only for now. Use a number that starts with +1."

    /// True only for a complete number outside +1; empty or half-typed input is not judged.
    static func isNonUSPhone(_ input: String) -> Bool {
        normalizedPhone(input).map { !$0.hasPrefix("+1") } ?? false
    }

    func sendCode(to phoneNumber: String) async {
        guard let phoneNumber = Self.normalizedPhone(phoneNumber) else {
            state = .failed(message: "Enter your country code and number, for example +1 312 555 0123.", canRetry: true)
            return
        }
        guard !Self.isNonUSPhone(phoneNumber) else {
            state = .failed(message: Self.nonUSPhoneMessage, canRetry: true)
            return
        }
        state = .working(.sendingCode)
        do {
            let challenge: PhoneChallenge = try await client.send(
                try Endpoint.post("v1/auth/phone/start", body: PhoneStartBody(phoneNumber: phoneNumber)),
                as: PhoneChallenge.self)
            state = .awaitingCode(challengeID: challenge.challengeId, expiresAt: challenge.expiresAt,
                                  attemptsRemaining: challenge.attemptsRemaining)
        } catch {
            state = mapped(error, retryPreserved: true)
        }
    }

    func verifyCode(_ code: String, challengeID: String, creatingAccount: Bool? = nil) async {
        state = .working(.checkingCode)
        do {
            let guestToken = creatingAccount != false ? try await guestAccessToken() : nil
            let session: Session = try await client.send(
                try Endpoint.post("v1/auth/phone/verify",
                                  body: VerifyBody(challengeId: challengeID, code: code,
                                                   consentVersion: consentVersion, intent: creatingAccount.map { $0 ? "sign_up" : "sign_in" }),
                                  accessToken: guestToken),
                as: Session.self)
            try await adopt(session)
            UserDefaults.standard.set("phone", forKey: "lastAuthMethod")
            await sessions.revokeEndedSessions()
        } catch let error as APIError where error.code == "validation_failed" {
            // The server said which problem it is. The screen says so too, rather than
            // showing one message for two situations the person can act on differently.
            let reason = AuthenticationState.CodeRejection(rawValue: error.fieldCode ?? "") ?? .invalid
            state = .codeRejected(challengeID: challengeID, reason: reason)
        } catch {
            state = mapped(error, retryPreserved: true)
        }
    }

    func acceptConsent() async {
        guard await sessions.current() != nil else {
            state = .signedOut
            return
        }
        do {
            let accessToken = try await sessions.validAccessToken()
            let consent = try await client.send(
                try Endpoint.post("v1/me/consent", body: ConsentVersionBody(version: consentVersion),
                                  accessToken: accessToken),
                as: Consent.self)
            let session = try await sessions.update(consent: consent, ifAccessToken: accessToken)
            // Signing out while this was in flight has already chosen the screen.
            guard case .consentRequired = state else { return }
            if let session { show(session) } else { state = .signedOut }
        } catch {
            guard case .consentRequired = state else { return }
            state = mapped(error, retryPreserved: false)
        }
    }

    func signOut() async {
        // The phone first: the server call can take many seconds on a poor connection.
        eraseSavedPlaces(of: shownUserId)
        state = .signedOut
        await sessions.signOut()
    }

    func deleteAccount() async throws {
        let userId = shownUserId
        let accessToken = try await sessions.validAccessToken()
        try await client.sendExpectingNoContent(Endpoint.delete("v1/me", accessToken: accessToken))
        await sessions.forget()
        eraseSavedPlaces(of: userId)
        if let userId {
            await sessions.erase(account: BlockHistory.key(for: userId))
            UserDefaultsAlertStateStore(defaults: defaults).erase(for: userId)
        }
        if let userId { defaults.removeObject(forKey: LiveCheckRecovery.key(for: userId, in: client.environment)) }
        accountDeleted = true
        state = .signedOut
    }

    func dismissAccountDeleted() { accountDeleted = false }

    /// Read from the screen's state, because the store may already have dropped an expired session.
    private var shownUserId: String? {
        switch state {
        case .signedIn(let session), .consentRequired(let session): return session.account.userId
        default: return nil
        }
    }

    private func eraseSavedPlaces(of userId: String?) {
        if let userId { defaults.removeObject(forKey: SavedPlace.key(for: userId)) }
    }

    /// Recorded so the person can be offered the manual path instead of a dead end. A
    /// denied notification permission never blocks sign-in.
    func notificationPermissionDenied() {
        if case .signedIn = state { return }
        state = .notificationsDenied
    }

    func startOver() {
        state = .signedOut
    }

    func retry() async {
        if await sessions.current() != nil { await restore() }
        else { startOver() }
    }

    private func guestAccessToken() async throws -> String? {
        guard await sessions.current()?.account.isGuest == true else { return nil }
        return try await sessions.validAccessToken()
    }

    private func signIn(step: AuthenticationState.SignInStep, viaEmail: Bool = false,
                        _ work: @escaping () async throws -> Session) async {
        state = .working(step)
        do {
            try await adopt(try await work())
            switch step {
            case .apple: UserDefaults.standard.set("apple", forKey: "lastAuthMethod")
            case .google: UserDefaults.standard.set(viaEmail ? "email" : "google", forKey: "lastAuthMethod")
            case .guest: UserDefaults.standard.set("guest", forKey: "lastAuthMethod")
            default: break
            }
            await sessions.revokeEndedSessions()
        } catch {
            state = mapped(error, retryPreserved: false)
        }
    }

    private func adopt(_ session: Session) async throws {
        try await sessions.adopt(session)
        show(session)
    }

    private func show(_ session: Session) {
        // Only this account's list may stay on the phone. A guest upgrade keeps its user ID, so it keeps its list.
        let ownKey = SavedPlace.key(for: session.account.userId)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(SavedPlace.sharedKey) && key != ownKey {
            defaults.removeObject(forKey: key)
        }
        state = session.consent.needsAcceptance ? .consentRequired(session) : .signedIn(session)
    }

    private func handleRestoreFailure(_ error: Error) async {
        if let urlError = error as? URLError, isOffline(urlError) {
            // A stored session and no network is not a signed-out person. Saying so would
            // throw away a session that is still perfectly good.
            state = .offline(retryPreserved: true)
            return
        }
        if let apiError = error as? APIError, apiError.code == "unauthenticated" {
            await sessions.forget()
            state = .signedOut
        } else {
            state = mapped(error, retryPreserved: true)
        }
    }

    /// One place where a failure becomes a state. Every branch names something the person
    /// can do next, which is what separates an error state from an apology.
    private func mapped(_ error: Error, retryPreserved: Bool) -> AuthenticationState {
        if let urlError = error as? URLError {
            if urlError.code == .cannotFindHost || urlError.code == .dnsLookupFailed {
                return .failed(message: "PLUG’s server address is unavailable. Please reconnect and try again.", canRetry: true)
            }
            return isOffline(urlError)
                ? .offline(retryPreserved: retryPreserved)
                : .failed(message: "We could not reach PLUG. Please try again.", canRetry: true)
        }
        guard let apiError = error as? APIError else {
            return .failed(message: "Something went wrong. Please try again.", canRetry: true)
        }
        if let requestID = apiError.requestID {
            // The identifier, never the message and never anything from the request body.
            log.error("auth_failed code=\(apiError.code, privacy: .public) request_id=\(requestID, privacy: .public)")
        }
        switch apiError.code {
        case "rate_limited":
            return .rateLimited(retryAfterSeconds: apiError.retryAfterSeconds ?? 60)
        case "conflict":
            if apiError.fieldCode == "account_exists" { return .accountExists }
            if apiError.fieldCode == "account_not_found" { return .accountNotFound }
            return .accountLinkConflict(message: apiError.message)
        case "dependency_unavailable":
            return .unavailable(message: apiError.message)
        case "unauthenticated":
            return .failed(message: apiError.message, canRetry: true)
        case "validation_failed":
            return .failed(message: "We couldn’t complete sign-in. Please try again.", canRetry: true)
        default:
            return .failed(message: apiError.message, canRetry: true)
        }
    }

    private func isOffline(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
         .cannotConnectToHost, .timedOut].contains(error.code)
    }

    private struct ConsentBody: Encodable { let consentVersion: String }
    private struct ConsentVersionBody: Encodable { let version: String }
    private struct PhoneStartBody: Encodable { let phoneNumber: String }
    private struct ProviderBody: Encodable {
        let identityToken: String
        let nonce: String
        let consentVersion: String
        let intent: String?
    }
    private struct VerifyBody: Encodable {
        let challengeId: String
        let code: String
        let consentVersion: String
        let intent: String?
    }
}

/// The published version of the Terms and Privacy Policy this build displays. It is sent
/// with every sign-in, and the server refuses a version it has not published — so this
/// constant and the server's `plug.identity.consent-version` move together or not at all.
enum PlugConsent {
    static let version = "2026-12-29"
}
