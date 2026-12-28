import Foundation
import OSLog

/// One view model for the whole sign-in flow, owning exactly one state enum.
///
/// It never stores a token itself: the tokens go straight to the SessionStore, which puts
/// them in the Keychain. What this type holds is the state a screen draws, and none of the
/// values in it are secret.
@MainActor
final class AuthenticationModel: ObservableObject {
    @Published private(set) var state: AuthenticationState = .signedOut

    var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    private let client: APIClient
    let sessions: SessionStore
    private let consentVersion: String
    private let defaults: UserDefaults
    private let log = Logger(subsystem: "app.plug", category: "Authentication")

    init(client: APIClient, sessions: SessionStore, consentVersion: String = PlugConsent.version,
         defaults: UserDefaults = .standard) {
        self.client = client
        self.sessions = sessions
        self.consentVersion = consentVersion
        self.defaults = defaults
        defaults.removeObject(forKey: SavedPlace.sharedKey)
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
            guard let session = await sessions.current() else {
                state = .signedOut
                return
            }
            try await adopt(session.updating(account: me.account, consent: me.consent))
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
            guard let session = await sessions.current() else { throw APIError.signedOut() }
            try await adopt(session.updating(account: session.account, consent: consent))
        } catch {
            state = mapped(error, retryPreserved: false)
        }
    }

    func signOut() async {
        let userId = shownUserId
        await sessions.signOut()
        eraseSavedPlaces(of: userId)
        state = .signedOut
    }

    func deleteAccount() async throws {
        let userId = shownUserId
        let accessToken = try await sessions.validAccessToken()
        try await client.sendExpectingNoContent(Endpoint.delete("v1/me", accessToken: accessToken))
        await sessions.forget()
        eraseSavedPlaces(of: userId)
        state = .signedOut
    }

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
        } catch {
            state = mapped(error, retryPreserved: false)
        }
    }

    private func adopt(_ session: Session) async throws {
        try await sessions.adopt(session)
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
    static let version = "2026-12-28"
}
