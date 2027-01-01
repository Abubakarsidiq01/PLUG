import Foundation

/// Holds the current session, keeps it in the Keychain so it survives a relaunch, and is
/// the only place that decides when to refresh.
///
/// Sign-out clears the phone at once and then ends the session on the server. Clearing only
/// the phone leaves a working session on the server, so an ended session waits in its own
/// Keychain item until the server confirms, and is never restored from there.
actor SessionStore {
    static let account = "session"
    static let endedAccount = "ended-sessions"

    private let credentials: CredentialStore
    private let client: APIClient
    private let now: () -> Date
    private var session: Session?
    private var refreshInFlight: Task<Session, Error>?
    private var isRevoking = false

    init(client: APIClient, credentials: CredentialStore = KeychainStore(), now: @escaping () -> Date = Date.init) {
        self.client = client
        self.credentials = credentials
        self.now = now
    }

    /// Called once at launch. A stored session whose refresh window has closed is removed
    /// rather than shown as a signed-in state the first request would then contradict.
    func restore() -> Session? {
        session = nil
        guard let data = try? credentials.read(account: Self.account),
              let stored = try? PlugJSON.decoder.decode(Session.self, from: data) else { return nil }
        // A sign-out that was cut short leaves the session here too. The waiting copy wins.
        let isEnded = (try? endedSessions())?.contains { $0.refreshToken == stored.refreshToken } ?? false
        guard stored.canRefresh(at: now()), !isEnded else {
            try? credentials.delete(account: Self.account)
            return nil
        }
        session = stored
        return stored
    }

    func current() -> Session? { session }

    func adopt(_ new: Session) throws {
        let replaced = session
        try save(new)
        // A guest upgraded in place keeps its user ID, and the server has already ended its old session.
        if let replaced, replaced.refreshToken != new.refreshToken,
           !(replaced.account.isGuest && replaced.account.userId == new.account.userId) {
            try? replaceEnded(replaced, with: replaced)
        }
    }

    /// Writes what the server said about the account onto the tokens that asked for it. If the
    /// session was refreshed, replaced or ended while the request was out, nothing is written.
    /// Returns the session that is current afterwards.
    func update(account: Account? = nil, consent: Consent, ifAccessToken accessToken: String) throws -> Session? {
        if let session, session.accessToken == accessToken {
            try save(session.updating(account: account ?? session.account, consent: consent))
        }
        return session
    }

    private func save(_ new: Session) throws {
        try credentials.save(try PlugJSON.encoder.encode(new), account: Self.account)
        session = new
    }

    /// The token to put on the next request. Refreshing is deduplicated: two screens waking
    /// at once would otherwise both spend the refresh token, and the second one to arrive
    /// would look exactly like a replay and revoke the chain.
    func validAccessToken() async throws -> String {
        guard let current = session else { throw APIError.signedOut() }
        if current.isAccessTokenUsable(at: now()) { return current.accessToken }
        if let refreshInFlight { return try await refreshInFlight.value.accessToken }
        let task = Task { try await refresh(current) }
        refreshInFlight = task
        defer { refreshInFlight = nil }
        return try await task.value.accessToken
    }

    private func refresh(_ current: Session) async throws -> Session {
        do {
            let rotated = try await rotate(current)
            try Task.checkCancellation()
            guard session?.refreshToken == current.refreshToken else { throw APIError.signedOut() }
            try save(rotated)
            return rotated
        } catch let error as APIError where error.code == "unauthenticated" {
            // The server ended the session: expired, revoked, or a replay it detected. The
            // device agrees with the server rather than holding a credential it cannot use.
            if session?.refreshToken == current.refreshToken { await forget() }
            throw error
        }
    }

    func signOut() async {
        // Queued before the phone is cleared, so an app closed at any point here still ends it.
        var unqueued: Session?
        if let session {
            do { try replaceEnded(session, with: session) } catch { unqueued = session }
        }
        await forget()
        if let unqueued {
            // It could not be kept for a retry, so this is the only chance to end it.
            let usable = unqueued.isAccessTokenUsable(at: now()) ? unqueued : try? await rotate(unqueued)
            if let usable { try? await sendLogout(usable) }
        }
        await revokeEndedSessions()
    }

    /// Ends every waiting session on the server, trying each once per call. One that cannot be
    /// reached stays for the next call: at launch, on return to the app and after a sign-in.
    func revokeEndedSessions() async {
        guard !isRevoking else { return }
        isRevoking = true
        defer { isRevoking = false }
        var tried = Set<String>()
        while let next = (try? endedSessions())?.first(where: { !tried.contains($0.refreshToken) }) {
            tried.insert(next.refreshToken)
            var ended = next
            do {
                if ended.canRefresh(at: now()) {
                    // A 401 here may only mean that the access token expired, so the refresh token decides.
                    if !(try await logOut(ended)) {
                        // If this answer is lost, sending the spent token again makes the server end the whole chain.
                        let rotated = try await rotate(ended)
                        try? replaceEnded(ended, with: rotated)
                        ended = rotated
                        tried.insert(ended.refreshToken)
                        try await sendLogout(ended)
                    }
                }
                try? replaceEnded(ended, with: nil)
            } catch let error as APIError where error.code == "unauthenticated" {
                try? replaceEnded(ended, with: nil)
            } catch { /* Unreachable: it stays for the next call. */ }
        }
    }

    private func logOut(_ ended: Session) async throws -> Bool {
        guard ended.isAccessTokenUsable(at: now()) else { return false }
        do {
            try await sendLogout(ended)
            return true
        } catch let error as APIError where error.code == "unauthenticated" { return false }
    }

    private func sendLogout(_ ended: Session) async throws {
        try await client.sendExpectingNoContent(Endpoint.post("v1/auth/logout", accessToken: ended.accessToken))
    }

    private func rotate(_ current: Session) async throws -> Session {
        try await client.send(
            try Endpoint.post("v1/auth/refresh", body: RefreshRequest(refreshToken: current.refreshToken)),
            as: Session.self)
    }

    private func endedSessions() throws -> [Session] {
        guard let data = try credentials.read(account: Self.endedAccount) else { return [] }
        return (try? PlugJSON.decoder.decode([Session].self, from: data)) ?? []
    }

    /// Adds, swaps or (with nil) removes one waiting session.
    private func replaceEnded(_ old: Session, with new: Session?) throws {
        let waiting = try endedSessions().filter { $0.refreshToken != old.refreshToken } + [new].compactMap { $0 }
        if waiting.isEmpty { try credentials.delete(account: Self.endedAccount) }
        else { try credentials.save(try PlugJSON.encoder.encode(waiting), account: Self.endedAccount) }
    }

    func forget() async {
        session = nil
        refreshInFlight?.cancel()
        refreshInFlight = nil
        try? credentials.delete(account: Self.account)
    }

    /// Removes another Keychain item that belongs to the account, such as its block history.
    func erase(account: String) {
        try? credentials.delete(account: account)
    }

    private struct RefreshRequest: Encodable {
        let refreshToken: String
    }

}

extension APIError {
    static func signedOut() -> APIError {
        APIError(status: 401, body: Data(), requestID: nil)
    }
}
