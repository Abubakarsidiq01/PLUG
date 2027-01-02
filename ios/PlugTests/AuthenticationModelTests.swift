import CryptoKit
import GoogleSignIn
import XCTest
@testable import Plug

/// Every state the sign-in screens can be in, driven from the responses that produce it.
/// The screens switch exhaustively over these cases, so a state proved here is a state the
/// person can actually reach.
@MainActor
final class AuthenticationModelTests: XCTestCase {
    private var credentials = InMemoryCredentialStore()

    override func setUp() {
        super.setUp()
        credentials = InMemoryCredentialStore()
        TestTransport.handler = nil
    }

    override func tearDown() {
        TestTransport.handler = nil
        super.tearDown()
    }

    func testPhoneFormattingAndMissingCountryCode() {
        XCTAssertEqual(AuthenticationModel.normalizedPhone("+1 (312) 555-0123"), "+13125550123")
        XCTAssertEqual(AuthenticationModel.normalizedPhone("+234 803 123 4567"), "+2348031234567")
        XCTAssertNil(AuthenticationModel.normalizedPhone("08031234567"))
        XCTAssertNil(AuthenticationModel.normalizedPhone("+123abc45678"))
        XCTAssertNil(AuthenticationModel.normalizedPhone("+0123456789"))
    }

    func testInvalidPhoneDoesNotCallTheServer() async {
        TestTransport.handler = { _ in XCTFail("Invalid number must not reach the server"); throw URLError(.badURL) }
        let model = makeModel()
        await model.sendCode(to: "08031234567")
        guard case .failed(let message, _) = model.state else { return XCTFail("Expected phone guidance") }
        XCTAssertTrue(message.contains("country code"))
    }

    func testNonUSPhoneDoesNotCallTheServer() async {
        TestTransport.handler = { _ in XCTFail("Non-US number must not reach the server"); throw URLError(.badURL) }
        let model = makeModel()
        await model.sendCode(to: "+234 803 123 4567")
        XCTAssertEqual(model.state, .failed(message: "PLUG can text US numbers only for now. Use a number that starts with +1.",
                                            canRetry: true))
    }

    func testOnlyACompleteNonUSNumberIsFlagged() {
        XCTAssertTrue(AuthenticationModel.isNonUSPhone("+234 803 123 4567"))
        XCTAssertFalse(AuthenticationModel.isNonUSPhone("+1 (312) 555-0123"))
        XCTAssertFalse(AuthenticationModel.isNonUSPhone("+234"))
        XCTAssertFalse(AuthenticationModel.isNonUSPhone(""))
    }

    func testGuestSignInReachesTheSignedInState() async throws {
        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900,
                                                                 refreshExpiresIn: 86_400)), status: 201)
        let model = makeModel()
        await model.continueAsGuest()
        guard case .signedIn(let session) = model.state else {
            return XCTFail("Expected a signed-in state, got \(model.state)")
        }
        XCTAssertEqual(session.account.type, .guest)
        XCTAssertFalse(credentials.isEmpty, "The session must be stored so it survives a relaunch.")
    }

    func testAWrongCodeIsReportedAsWrongAndAnExpiredOneAsExpired() async throws {
        respond(with: Data(#"""
            {"error":{"code":"validation_failed","message":"That code is not correct.","request_id":"req_1",
             "details":[{"field":"code","code":"invalid"}]}}
            """#.utf8), status: 400)
        let model = makeModel()
        await model.verifyCode("000000", challengeID: "cha_1")
        XCTAssertEqual(model.state, .codeRejected(challengeID: "cha_1", reason: .invalid))

        respond(with: Data(#"""
            {"error":{"code":"validation_failed","message":"That code has expired.","request_id":"req_2",
             "details":[{"field":"code","code":"expired"}]}}
            """#.utf8), status: 400)
        await model.verifyCode("000000", challengeID: "cha_1")
        XCTAssertEqual(model.state, .codeRejected(challengeID: "cha_1", reason: .expired))
    }

    func testRunningOutOfAttemptsBecomesTheRateLimitedState() async throws {
        respond(with: Data(#"""
            {"error":{"code":"rate_limited","message":"Too many attempts. Try again shortly.",
             "request_id":"req_3","retry_after_seconds":900}}
            """#.utf8), status: 429)
        let model = makeModel()
        await model.verifyCode("000000", challengeID: "cha_1")
        XCTAssertEqual(model.state, .rateLimited(retryAfterSeconds: 900))
    }

    func testAnAccountLinkConflictIsItsOwnStateWithTheServersWording() async throws {
        respond(with: Data(#"""
            {"error":{"code":"conflict","message":"That sign-in is already connected to another PLUG account.",
             "request_id":"req_4"}}
            """#.utf8), status: 409)
        let model = makeModel()
        await model.signInWithApple(identityToken: "token", rawNonce: "nonce-value-0000000000000000")
        XCTAssertEqual(model.state,
                       .accountLinkConflict(message: "That sign-in is already connected to another PLUG account."))
    }

    func testNoCodeChannelBecomesTheUnavailableStateRatherThanAFailure() async throws {
        respond(with: Data(#"""
            {"error":{"code":"dependency_unavailable","message":"We cannot send codes right now.",
             "request_id":"req_5","retry_after_seconds":60}}
            """#.utf8), status: 503)
        let model = makeModel()
        await model.sendCode(to: "+15555550100")
        XCTAssertEqual(model.state, .unavailable(message: "We cannot send codes right now."))
    }

    func testBeingOfflineIsItsOwnStateAndSaysNothingWasLost() async {
        TestTransport.handler = { _ in throw URLError(.notConnectedToInternet) }
        let model = makeModel()
        await model.sendCode(to: "+15555550100")
        XCTAssertEqual(model.state, .offline(retryPreserved: true))
    }

    func testConsentBehindTheCurrentVersionAsksBeforeShowingTheProduct() async throws {
        let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400,
                                        acceptedVersion: "2020-01-01")
        respond(with: try TestSessions.encoded(session), status: 201)
        let model = makeModel()
        await model.continueAsGuest()
        guard case .consentRequired = model.state else {
            return XCTFail("Expected the consent state, got \(model.state)")
        }
    }

    func testADeniedNotificationPermissionDoesNotBlockSignIn() async throws {
        let model = makeModel()
        model.notificationPermissionDenied()
        XCTAssertEqual(model.state, .notificationsDenied)

        // The manual path is still open: the same sign-in choices are offered from here.
        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900,
                                                                 refreshExpiresIn: 86_400)), status: 201)
        await model.continueAsGuest()
        guard case .signedIn = model.state else {
            return XCTFail("A declined notification must not stop sign-in, got \(model.state)")
        }
    }

    func testSigningOutReturnsToTheSignedOutState() async throws {
        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900,
                                                                 refreshExpiresIn: 86_400)), status: 201)
        let model = makeModel()
        await model.continueAsGuest()
        respond(with: Data(), status: 204)
        await model.signOut()
        XCTAssertEqual(model.state, .signedOut)
        XCTAssertTrue(credentials.isEmpty)
    }

    func testExistingAccountSignupOffersSignInAndDoesNotSaveASession() async {
        respond(with: Data(#"{"error":{"code":"conflict","message":"Sign in instead.","details":[{"field":"intent","code":"account_exists","message":"Sign in instead."}]}}"#.utf8), status: 409)
        let model = makeModel()
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test", creatingAccount: true)
        XCTAssertEqual(model.state, .accountExists)
        XCTAssertTrue(credentials.isEmpty)
    }

    func testGoogleRequestsCarryTheSelectedIntent() async throws {
        for creating: Bool? in [nil, true, false] {
            TestTransport.handler = { request in
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: String])
                XCTAssertEqual(payload["intent"], creating.map { $0 ? "sign_up" : "sign_in" })
                let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 201,
                    httpVersion: nil, headerFields: ["Content-Type": "application/json"]))
                return (response, try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900,
                    refreshExpiresIn: 86_400, accountType: .google)))
            }
            let model = makeModel()
            await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test", creatingAccount: creating)
            guard case .signedIn = model.state else { return XCTFail("Expected verified session") }
        }
    }

    private nonisolated static func body(of request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            bytes.append(buffer, count: count)
        }
        return bytes
    }

    func testUnknownAccountSignInOffersSignup() async {
        respond(with: Data(#"{"error":{"code":"conflict","message":"Create an account.","details":[{"field":"intent","code":"account_not_found","message":"Create an account."}]}}"#.utf8), status: 409)
        let model = makeModel()
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test")
        XCTAssertEqual(model.state, .accountNotFound)
        XCTAssertTrue(credentials.isEmpty)
    }

    private func makeModel(defaults: UserDefaults = .standard) -> AuthenticationModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestTransport.self]
        let client = APIClient(environment: .local, session: URLSession(configuration: configuration))
        return AuthenticationModel(client: client,
                                   sessions: SessionStore(client: client, credentials: credentials),
                                   defaults: defaults)
    }

    // MARK: Refusals reported by the signed-in screens

    func testARefusalOnAnyScreenIsCheckedWithTheServerBeforeTheScreenChanges() async throws {
        let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400)
        let refused = Data(#"{"error":{"code":"unauthenticated","message":"Sign in again."}}"#.utf8)
        let terms = Data(#"{"error":{"code":"forbidden","message":"Accept.","details":[{"field":"consent","code":"consent_required"}]}}"#.utf8)

        // Lost for real: signed out, with nothing left on the phone.
        let lost = try await signedInGuest(defaults: emptyDefaults())
        respond(with: refused, status: 401)
        AuthenticationModel.report(APIError(status: 401, body: refused, requestID: nil))
        await settle(lost) { $0 == .signedOut }
        XCTAssertTrue(credentials.isEmpty)

        // The server still accepts it, or cannot be reached: nobody is signed out.
        let kept = try await signedInGuest(defaults: emptyDefaults())
        TestTransport.handler = { _ in throw URLError(.notConnectedToInternet) }
        await kept.recheckSession()
        XCTAssertEqual(kept.state, .signedIn(session))

        // Newer terms: the consent step.
        let behind = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400, acceptedVersion: nil)
        respond(with: try TestSessions.encoded(behind), status: 200)
        AuthenticationModel.report(APIError(status: 403, body: terms, requestID: nil))
        await settle(kept) { if case .consentRequired = $0 { true } else { false } }
    }

    private func settle(_ model: AuthenticationModel, until done: (AuthenticationState) -> Bool) async {
        for _ in 0..<200 where !done(model.state) { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(model.state), "Stayed at \(model.state)")
    }

    // MARK: Saved addresses

    func testSavedAddressesAreNotShownToAnotherAccount() throws {
        let defaults = try emptyDefaults()
        saveHome(for: "usr_a", in: defaults)
        XCTAssertEqual(savedNames(for: "usr_a", in: defaults), ["Home"])
        XCTAssertEqual(savedNames(for: "usr_b", in: defaults), [])
    }

    func testSignOutAndAccountDeletionEraseSavedAddresses() async throws {
        for deleting in [false, true] {
            let defaults = try emptyDefaults()
            let model = try await signedInGuest(defaults: defaults)
            saveHome(for: "usr_test", in: defaults)
            respond(with: Data(), status: 204)
            if deleting { try await model.deleteAccount() } else { await model.signOut() }
            XCTAssertEqual(savedNames(for: "usr_test", in: defaults), [], "deleting: \(deleting)")
        }
    }

    func testAccountDeletionErasesOnlyThatAccountsBlocksAndAlertRecords() async throws {
        let defaults = try emptyDefaults()
        let model = try await signedInGuest(defaults: defaults)
        let alerts = UserDefaultsAlertStateStore(defaults: defaults)
        for user in ["usr_test", "usr_other"] {
            try credentials.save(Data("{}".utf8), account: "interaction-blocks." + user)
            alerts.saveSeenMatchIds(["mat_1"], for: user)
            alerts.saveAlertTimestamps([Date()], for: user)
            defaults.set(true, forKey: LocalMatchAlertCoordinator.muteKey(for: user))
        }
        respond(with: Data(), status: 204)
        try await model.deleteAccount()
        for (user, kept) in [("usr_test", false), ("usr_other", true)] {
            XCTAssertEqual(try credentials.read(account: "interaction-blocks." + user) != nil, kept)
            XCTAssertEqual(!alerts.seenMatchIds(for: user).isEmpty, kept)
            XCTAssertEqual(!alerts.alertTimestamps(for: user).isEmpty, kept)
            XCTAssertEqual(defaults.bool(forKey: LocalMatchAlertCoordinator.muteKey(for: user)), kept)
        }
    }

    func testAccountDeletionForgetsOnlyThatAccountsRunningLiveCheck() async throws {
        let defaults = try emptyDefaults()
        let model = try await signedInGuest(defaults: defaults)
        let mine = LiveCheckRecovery.key(for: "usr_test", in: .local)
        let other = LiveCheckRecovery.key(for: "usr_other", in: .local)
        defaults.set("chk_mine", forKey: mine)
        defaults.set("chk_other", forKey: other)
        respond(with: Data(), status: 204)
        try await model.deleteAccount()
        XCTAssertNil(defaults.string(forKey: mine))
        XCTAssertEqual(defaults.string(forKey: other), "chk_other")
        XCTAssertTrue(model.accountDeleted)
        model.dismissAccountDeleted()
        XCTAssertFalse(model.accountDeleted)
    }

    func testGuestUpgradeKeepsSavedAddressesAndSwitchingAccountsErasesThem() async throws {
        let defaults = try emptyDefaults()
        let model = try await signedInGuest(defaults: defaults)
        saveHome(for: "usr_test", in: defaults)

        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400,
                                                                 accountType: .google)), status: 201)
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test", creatingAccount: true)
        XCTAssertEqual(savedNames(for: "usr_test", in: defaults), ["Home"])

        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400,
                                                                 accountType: .google, userId: "usr_other")), status: 201)
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test", creatingAccount: false)
        XCTAssertEqual(savedNames(for: "usr_test", in: defaults), [])
    }

    func testAnotherAccountAfterAnExpiredSessionErasesSavedAddresses() async throws {
        let defaults = try emptyDefaults()
        let model = try await signedInGuest(defaults: defaults)
        saveHome(for: "usr_test", in: defaults)
        respond(with: Data(#"{"error":{"code":"unauthenticated","message":"Sign in again."}}"#.utf8), status: 401)
        await model.restore()
        XCTAssertEqual(model.state, .signedOut)

        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400,
                                                                 accountType: .google, userId: "usr_other")), status: 201)
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test", creatingAccount: false)
        XCTAssertNil(defaults.object(forKey: "plug.saved_places.usr_test"))
    }

    func testAnExpiredSessionKeepsSavedAddresses() async throws {
        let defaults = try emptyDefaults()
        let model = try await signedInGuest(defaults: defaults)
        saveHome(for: "usr_test", in: defaults)
        respond(with: Data(#"{"error":{"code":"unauthenticated","message":"Sign in again."}}"#.utf8), status: 401)
        await model.restore()
        XCTAssertEqual(model.state, .signedOut)
        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400)), status: 201)
        await model.continueAsGuest()
        XCTAssertEqual(savedNames(for: "usr_test", in: defaults), ["Home"])
    }

    func testTheOldSharedAddressListIsRemovedAndNeverShown() throws {
        let defaults = try emptyDefaults()
        let old = SavedPlace(id: "old", name: "Home", address: "1 Test Street", latitude: 32.5, longitude: -92.6)
        defaults.set(try JSONEncoder().encode([old]), forKey: "plug.saved_places")
        XCTAssertEqual(savedNames(for: "usr_test", in: defaults), [])
        _ = makeModel(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "plug.saved_places"))
    }

    private func emptyDefaults() throws -> UserDefaults {
        let suite = "plug.tests.saved-addresses"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func signedInGuest(defaults: UserDefaults) async throws -> AuthenticationModel {
        respond(with: try TestSessions.encoded(TestSessions.make(accessExpiresIn: 900,
                                                                 refreshExpiresIn: 86_400)), status: 201)
        let model = makeModel(defaults: defaults)
        await model.continueAsGuest()
        return model
    }

    private func saveHome(for userId: String, in defaults: UserDefaults) {
        RequestLocationModel(userId: userId, defaults: defaults)
            .savePlace(name: "Home", address: "1 Test Street", latitude: 32.5, longitude: -92.6)
    }

    private func savedNames(for userId: String, in defaults: UserDefaults) -> [String] {
        RequestLocationModel(userId: userId, defaults: defaults).savedPlaces.map(\.name)
    }

    func testRestorePreservesCredentialsThroughAServerOutageAndRetry() async throws {
        let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400)
        try credentials.save(TestSessions.encoded(session), account: SessionStore.account)
        let model = makeModel()
        respond(with: Data(#"{"error":{"code":"dependency_unavailable","message":"Try again."}}"#.utf8), status: 503)
        await model.restore()
        XCTAssertFalse(credentials.isEmpty)
        respond(with: try TestSessions.encoded(session), status: 200)
        await model.retry()
        XCTAssertEqual(model.state, .signedIn(session))
    }

    func testGuestUpgradeRefreshesExpiredAccessAndKeepsTheGuestIdentity() async throws {
        let guest = TestSessions.make(accessExpiresIn: -60, refreshExpiresIn: 86_400)
        try credentials.save(TestSessions.encoded(guest), account: SessionStore.account)
        let rotated = TestSessions.make(accessToken: "pat_rotated", refreshToken: "prt_rotated",
                                        accessExpiresIn: 900, refreshExpiresIn: 86_400)
        let member = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400, accountType: .phone)
        let calls = Counter()
        TestTransport.handler = { request in
            calls.increment()
            let body: Data
            let status: Int
            if request.url?.path == "/v1/auth/refresh" {
                body = try TestSessions.encoded(rotated)
                status = 200
            } else {
                XCTAssertEqual(request.url?.path, "/v1/auth/phone/verify")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pat_rotated")
                body = try TestSessions.encoded(member)
                status = 201
            }
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), body)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestTransport.self]
        let client = APIClient(environment: .local, session: URLSession(configuration: configuration))
        let store = SessionStore(client: client, credentials: credentials)
        _ = await store.restore()
        let model = AuthenticationModel(client: client, sessions: store)
        await model.verifyCode("123456", challengeID: "cha_test", creatingAccount: true)
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(model.state, .signedIn(member))
    }

    func testContinuingAsGuestDuringUpgradeKeepsTheExistingAccount() async throws {
        let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400)
        respond(with: try TestSessions.encoded(session), status: 201)
        let model = makeModel()
        await model.continueAsGuest()
        model.startOver()
        TestTransport.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/me", "Do not create a second guest during upgrade.")
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])),
                try TestSessions.encoded(session))
        }
        await model.continueAsGuest()
        XCTAssertEqual(model.state, .signedIn(session))
    }

    func testAcceptedConsentIsPersistedForTheNextLaunch() async throws {
        let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400,
                                        acceptedVersion: "2020-01-01")
        respond(with: try TestSessions.encoded(session), status: 201)
        let model = makeModel()
        await model.continueAsGuest()
        let accepted = Consent(currentVersion: PlugConsent.version,
                               acceptedVersion: PlugConsent.version, acceptedAt: session.consent.acceptedAt)
        respond(with: try PlugJSON.encoder.encode(accepted), status: 200)
        await model.acceptConsent()
        let data = try XCTUnwrap(credentials.read(account: SessionStore.account))
        let saved = try PlugJSON.decoder.decode(Session.self, from: data)
        XCTAssertEqual(saved.consent, accepted)
        XCTAssertEqual(model.state, .signedIn(saved))
    }

    /// The interleaving: Sign out is tapped while the consent request is out. The late answer,
    /// accepted or refused, must leave the signed-out screen alone.
    func testSigningOutDuringTheConsentRequestStaysSignedOut() async throws {
        for status in [200, 401] {
            let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400, acceptedVersion: "2020-01-01")
            respond(with: try TestSessions.encoded(session), status: 201)
            let model = makeModel()
            await model.continueAsGuest()
            let started = expectation(description: "Consent request sent")
            let release = DispatchSemaphore(value: 0)
            let body = status == 200 ? try PlugJSON.encoder.encode(session.consent)
                : Data(#"{"error":{"code":"unauthenticated","message":"Sign in again."}}"#.utf8)
            TestTransport.handler = { request in
                // The logout fails at once; only the consent answer is held back.
                guard request.url?.path == "/v1/me/consent" else { throw URLError(.notConnectedToInternet) }
                started.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
                return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                    httpVersion: nil, headerFields: ["Content-Type": "application/json"])), body)
            }
            let consent = Task { await model.acceptConsent() }
            await fulfillment(of: [started], timeout: 5)
            // Signing out waits for the network, which this test holds, so it runs beside the release.
            let signOut = Task { await model.signOut() }
            while model.state != .signedOut { await Task.yield() }
            while await model.sessions.current() != nil { await Task.yield() }
            release.signal()
            await consent.value
            XCTAssertEqual(model.state, .signedOut, "status: \(status)")
            await signOut.value
            XCTAssertEqual(model.state, .signedOut)
            try credentials.deleteAll()
        }
    }

    func testExpiredTunnelShowsServerErrorInsteadOfClaimingUserIsOffline() async {
        TestTransport.handler = { _ in throw URLError(.cannotFindHost) }
        let model = makeModel()
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test")
        guard case .failed(let message, let canRetry) = model.state else { return XCTFail("Expected server guidance") }
        XCTAssertTrue(message.contains("server address"))
        XCTAssertTrue(canRetry)
    }

    // MARK: Google

    func testGoogleGetsTheHashedNoncePlugGetsTheRawOneAndGoogleIsForgottenFirst() async throws {
        var hashed = ""
        var forgotten = false
        let sent = LockedValue("")
        let order = LockedValue(false)
        TestTransport.handler = { request in
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: String])
            sent.value = payload["nonce"] ?? ""
            XCTAssertTrue(order.value, "Google's tokens must be gone before PLUG is called.")
            throw URLError(.notConnectedToInternet)
        }
        let model = makeModel()
        await model.continueWithGoogle(identityToken: { hashed = $0; return "synthetic" },
                                       forgetGoogle: { forgotten = true; order.value = true })
        XCTAssertTrue(forgotten)
        XCTAssertEqual(model.state, .offline(retryPreserved: false))
        XCTAssertGreaterThanOrEqual(sent.value.count, 16)
        XCTAssertEqual(hashed, SHA256.hash(data: Data(sent.value.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    func testOnlyGooglesOwnCancelIsSilentAndADroppedNetworkIsShown() async {
        TestTransport.handler = { _ in XCTFail("PLUG must not be called"); throw URLError(.badURL) }
        let failed = AuthenticationState.failed(message: "Google sign-in could not finish. Please try again.", canRetry: true)
        let appAuth = "org.openid.appauth.general"
        let cases: [(NSError, AuthenticationState)] = [
            (NSError(domain: kGIDSignInErrorDomain, code: -5), .signedOut),
            (NSError(domain: appAuth, code: -5, userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]),
             .offline(retryPreserved: false)),
            (NSError(domain: appAuth, code: -5), failed)
        ]
        for (error, expected) in cases {
            let model = makeModel()
            var forgotten = false
            await model.continueWithGoogle(identityToken: { _ in throw error }, forgetGoogle: { forgotten = true })
            XCTAssertEqual(model.state, expected)
            XCTAssertTrue(forgotten)
        }
    }

    func testUsingAnExistingAccountEndsTheReplacedGuestSessionOnTheServer() async throws {
        let model = try await signedInGuest(defaults: try emptyDefaults())
        let member = TestSessions.make(accessToken: "pat_member", refreshToken: "prt_member", accessExpiresIn: 900,
                                       refreshExpiresIn: 86_400, accountType: .google, userId: "usr_member")
        let ended = LockedValue([String]())
        TestTransport.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/v1/auth/logout" {
                ended.value.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
                return (try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)), Data())
            }
            return (try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])), try TestSessions.encoded(member))
        }
        await model.signInWithGoogle(identityToken: "synthetic", nonce: "synthetic-nonce-for-test", creatingAccount: false)
        XCTAssertEqual(model.state, .signedIn(member))
        XCTAssertEqual(ended.value, ["Bearer pat_test"])
        XCTAssertNil(try credentials.read(account: SessionStore.endedAccount))
    }

    private func respond(with body: Data, status: Int) {
        TestTransport.handler = { request in
            let headers = status == 204
                ? ["X-Request-Id": "req_test"]
                : ["Content-Type": "application/json", "X-Request-Id": "req_test"]
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                httpVersion: nil, headerFields: headers))
            return (response, body)
        }
    }
}

/// A value the stubbed network and the test both reach.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
