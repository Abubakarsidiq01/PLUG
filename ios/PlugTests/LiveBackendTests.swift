import OSLog
import XCTest
@testable import Plug

/// Drives the real client against a real running backend, over a real socket, with nothing
/// stubbed. Skipped unless `PLUG_INTEGRATION_API_URL` is set, so an ordinary test run and
/// CI are unaffected.
///
/// It exists for the one thing the mocked tests cannot show: that a request leaving the app
/// and a line in the backend's log are the same request. The correlation id printed here is
/// the value to search for on the server side, and it is the mechanic the connected
/// checkpoint in manual.docx §7 step 5 depends on.
///
///     PLUG_INTEGRATION_API_URL=http://127.0.0.1:8081 \
///       xcodebuild test -project ios/Plug.xcodeproj -scheme Plug -only-testing:PlugTests/LiveBackendTests ...
@MainActor
final class LiveBackendTests: XCTestCase {
    /// Defaults to the address `docs/phases/P1-ONE.md` tells you to run the backend on, so
    /// the checkpoint needs no extra plumbing. Override with PLUG_INTEGRATION_API_URL when
    /// pointing at staging.
    private static let defaultURL = "http://127.0.0.1:8080"

    private var environment: AppEnvironment!

    /// The precondition is "a backend is reachable", so that is what is checked, rather than
    /// a flag that says one ought to be. CI has nothing listening and skips; a developer who
    /// started the backend gets the test without having to remember to ask for it.
    override func setUp() async throws {
        try await super.setUp()
        let configured = ProcessInfo.processInfo.environment["PLUG_INTEGRATION_API_URL"] ?? ""
        let value = configured.isEmpty ? Self.defaultURL : configured
        guard let url = URL(string: value), url.host != nil else {
            throw XCTSkip("PLUG_INTEGRATION_API_URL is not a usable address: \(value)")
        }
        guard await Self.isReachable(url) else {
            throw XCTSkip("No backend is answering at \(value). Start one to run this test.")
        }
        environment = AppEnvironment(baseURL: url)
    }

    private static func isReachable(_ baseURL: URL) async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "health"))
        // One second at most: with nothing listening the probe must skip, not stall the suite.
        request.timeoutInterval = 1
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 1
        guard let (_, response) = try? await URLSession(configuration: configuration).data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    func testTheWholeSignInFlowAgainstARealServer() async throws {
        let credentials = InMemoryCredentialStore()
        let client = APIClient(environment: environment)
        let sessions = SessionStore(client: client, credentials: credentials)
        let model = AuthenticationModel(client: client, sessions: sessions)

        await model.continueAsGuest()
        guard case .signedIn(let session) = model.state else {
            return XCTFail("Live guest sign-in did not reach the signed-in state: \(model.state)")
        }
        XCTAssertEqual(session.account.type, .guest)
        XCTAssertTrue(session.account.userId.hasPrefix("usr_"))
        XCTAssertFalse(credentials.isEmpty, "A real session must be written to storage.")

        // The session survives being rebuilt from storage, which is what a relaunch is.
        let afterRelaunch = SessionStore(client: client, credentials: credentials)
        let restored = await afterRelaunch.restore()
        XCTAssertEqual(restored?.account.userId, session.account.userId)

        let me: Me = try await client.send(
            Endpoint.get("v1/me", accessToken: try await afterRelaunch.validAccessToken()), as: Me.self)
        XCTAssertEqual(me.account.userId, session.account.userId)

        // The guest limit, enforced by the real server rather than by the client.
        do {
            _ = try await client.send(
                Endpoint.get("v1/me/sessions", accessToken: session.accessToken), as: SessionList.self)
            XCTFail("A guest must not be able to list sessions.")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "forbidden")
            logCorrelation("guest_denied_sessions", error.requestID)
        }

        // Logout, then prove the server agrees the session is over.
        await afterRelaunch.signOut()
        XCTAssertTrue(credentials.isEmpty)
        do {
            _ = try await client.send(Endpoint.get("v1/me", accessToken: session.accessToken), as: Me.self)
            XCTFail("The access token must stop working the moment logout returns.")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "unauthenticated")
            logCorrelation("revoked_after_logout", error.requestID)
        }
    }

    private func localGuest() async throws -> RequestService {
        let client = APIClient(environment: environment)
        let store = SessionStore(client: client, credentials: InMemoryCredentialStore())
        let auth = AuthenticationModel(client: client, sessions: store)
        await auth.continueAsGuest()
        let current = await store.current()
        let session = try XCTUnwrap(current)
        return RequestService(client: client, sessions: store, userId: session.account.userId)
    }

    func testLocalLiveCheckLifecycle() async throws {
        guard ["http://127.0.0.1:18089", "http://127.0.0.1:18090"].contains(environment.baseURL?.absoluteString ?? ""),
              ProcessInfo.processInfo.environment["PLUG_P4_LOCAL_CHECKS"] == "YES" else {
            throw XCTSkip("Requires the isolated Phase 4 pilot")
        }
        let guest = try await localGuest()
        do {
            let places = try await guest.liveDirectory()
            let place = try XCTUnwrap(places.first { $0.placeId == "plc_pilot" })
            let history = try await guest.trends(place.placeId, topic: .line)
            XCTAssertTrue(history.isEmpty)
            let branchPrompt = AskBody(text: "Is parking easy at Riverside Market right now?",
                                       location: RequestLocation(latitude: 30, longitude: -97, precision: .coarse))
            let branchAsk = try await guest.ask(branchPrompt, key: UUID().uuidString)
            let choices = try XCTUnwrap(branchAsk.placeQuestion?.liveContext)
            XCTAssertEqual(choices.topic, .parking)
            XCTAssertEqual(choices.places.map(\.name), ["Riverside Market · North", "Riverside Market · South"])
            XCTAssertNil(branchAsk.placeQuestion?.answer)
            XCTAssertEqual(branchAsk.placeQuestion?.progress.notified, 0)
            for topic in LiveTopic.allCases {
                let prompt = try XCTUnwrap(KnowBefore.Topic(rawValue: topic.rawValue))
                let words = try XCTUnwrap(KnowBefore.question(prompt, place: place.name))
                let location = RequestLocation(latitude: 30, longitude: -97, precision: .coarse)
                let ask = try await guest.ask(.init(text: words, location: location), key: UUID().uuidString)
                let question = try XCTUnwrap(ask.placeQuestion)
                XCTAssertEqual(question.liveContext?.places, [place])
                XCTAssertEqual(question.liveContext?.topic, topic)
                XCTAssertEqual(question.progress.notified, 0)
                let result = try await guest.nowResult(place.placeId, topic: topic)
                XCTAssertEqual(result.status, .unknown)
                let key = UUID().uuidString
                let check = try await guest.startCheck(place.placeId, topic: topic, key: key)
                XCTAssertEqual(check.status, .asking)
                let retry = try await guest.startCheck(place.placeId, topic: topic, key: key)
                XCTAssertEqual(retry.checkId, check.checkId)
                let stop = try await guest.loadCheck(check.checkId, stopKey: UUID().uuidString)
                XCTAssertEqual(stop.status, .stopped)
                let saved = try await guest.loadCheck(check.checkId)
                XCTAssertEqual(saved.status, .stopped)
            }
            do {
                _ = try await guest.startCheck(place.placeId, topic: .busy, key: UUID().uuidString)
                XCTFail("A fifth check must be limited")
            } catch let error as APIError {
                XCTAssertEqual(error.code, "rate_limited")
                XCTAssertGreaterThan(try XCTUnwrap(error.retryAfterSeconds), 0)
            }
        } catch {
            await guest.sessions.signOut()
            throw error
        }
        await guest.sessions.signOut()
    }

    func testLocalPlacePromptsWithoutEvidence() async throws {
        guard ["http://127.0.0.1:18089", "http://127.0.0.1:18090"].contains(environment.baseURL?.absoluteString ?? ""),
              ProcessInfo.processInfo.environment["PLUG_P3_LOCAL_BOOKING"] == "YES" else {
            throw XCTSkip("Requires the isolated local backend")
        }
        let guest = try await localGuest()
        let location = RequestLocation(latitude: 30.23, longitude: -97.75, precision: .coarse)
        let place = "Walmart on Ben White"
        do {
            for topic in KnowBefore.Topic.allCases where topic != .other {
                let text = try XCTUnwrap(KnowBefore.question(topic, place: place))
                let result = try await guest.ask(.init(text: text, location: location), key: UUID().uuidString)
                let question = try XCTUnwrap(result.placeQuestion, text)
                XCTAssertEqual(question.placeName, place, text)
                XCTAssertEqual(question.status, .unknown, text)
                XCTAssertEqual(question.progress.answered, 0)
                XCTAssertNil(question.answer)
                XCTAssertNil(question.webAnswer)
            }
        } catch {
            await guest.sessions.signOut()
            throw error
        }
        await guest.sessions.signOut()
    }

    /// Two independent iOS session stores on a disposable PostGIS backend with SMS disabled.
    func testLocalProviderOfferAndCustomerConfirmation() async throws {
        guard ["http://127.0.0.1:18089", "http://127.0.0.1:18090"].contains(environment.baseURL?.absoluteString ?? ""),
              ProcessInfo.processInfo.environment["PLUG_P3_LOCAL_BOOKING"] == "YES" else {
            throw XCTSkip("Requires the isolated P3 booking backend")
        }
        let customer = try await localGuest()
        let provider = try await localGuest()
        XCTAssertNotEqual(customer.userId, provider.userId)
        do {
            try await verifyLocalBooking(customer: customer, provider: provider)
        } catch {
            await provider.sessions.signOut()
            await customer.sessions.signOut()
            throw error
        }
        await provider.sessions.signOut()
        await customer.sessions.signOut()
    }

    private func verifyLocalBooking(customer: RequestService, provider: RequestService) async throws {
        let location = RequestLocation(latitude: 45, longitude: -102, precision: .coarse)
        let setup = ProviderSetup(skillTags: ["barber"], travelRadiusM: 4828, baseLocation: location,
                                  availability: [.init(days: .everyDay, from: "00:00", to: "24:00")],
                                  timeZone: "America/Chicago")
        _ = try await provider.setProvider(setup)
        let body = CreateServiceRequest(text: "Barber under $35 in 30 minutes", location: location)
        let request = try await customer.create(body, key: UUID().uuidString)
        let inbox = InboxModel(service: provider)
        for _ in 0..<15 {
            await inbox.load()
            if inbox.items.contains(where: { $0.requestId == request.requestId }) { break }
            try await Task.sleep(for: .seconds(1))
        }
        let match = try XCTUnwrap(inbox.items.first { $0.requestId == request.requestId })
        XCTAssertEqual(match.status, .open)
        let sent = await inbox.send(match, body: .init(priceCents: 3000, availableAt: Date().addingTimeInterval(1200)))
        XCTAssertTrue(sent)
        let offer = try XCTUnwrap(inbox.item(match.matchId)?.offer)
        for _ in 0..<15 {
            if try await customer.get(request.requestId).status == .ranked { break }
            try await Task.sleep(for: .seconds(1))
        }
        let selected = try await customer.select(request.requestId, offerId: offer.offerId, key: UUID().uuidString)
        XCTAssertEqual(selected.reservation?.status, .pending)
        await inbox.load()
        let chosen = try XCTUnwrap(inbox.item(match.matchId))
        XCTAssertEqual(chosen.status, .selected)
        await inbox.answer(chosen, .confirm)
        XCTAssertEqual(inbox.item(match.matchId)?.status, .confirmed)
        let result = try await customer.get(request.requestId)
        XCTAssertEqual(result.status, .confirmed)
        XCTAssertEqual(result.reservation?.reservationId, selected.reservation?.reservationId)
    }

    /// Printed as well as logged: the point is to have a value to grep for in the backend's
    /// own log, and the test output is where whoever runs the checkpoint will look for it.
    private func logCorrelation(_ label: String, _ requestID: String?) {
        guard let requestID else { return }
        Logger(subsystem: "app.plug", category: "Integration")
            .info("checkpoint \(label, privacy: .public) request_id=\(requestID, privacy: .public)")
        print("CORRELATION \(label) request_id=\(requestID)")
    }

    private struct SessionList: Decodable {
        let sessions: [SessionSummary]
        struct SessionSummary: Decodable { let sessionId: String }
    }
}
