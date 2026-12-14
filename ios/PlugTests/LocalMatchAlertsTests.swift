import XCTest
import UserNotifications
@testable import Plug

@MainActor
final class LocalMatchAlertsTests: XCTestCase {
    func testScoutTapCarriesOnlyAnOpaqueTaskAndSurvivesColdStart() throws {
        let link = try XCTUnwrap(ScoutLink(category: "scout_task", payload: ["task_id": "tsk_abc", "aps": [:]]))
        XCTAssertNil(ScoutLink(category: "provider_match", payload: ["task_id": "tsk_abc"]))
        XCTAssertNil(ScoutLink(category: "scout_task", payload: ["task_id": "tsk_../bad"]))
        XCTAssertNil(ScoutLink(category: "scout_task", payload: ["task_id": "tsk_abc", "requester": "private"]))
        let delegate = LocalNotificationDelegate()
        delegate.openScout(link)
        var received: [ScoutLink] = []
        delegate.onOpenScout = { received.append($0) }
        delegate.onOpenScout = { received.append($0) }
        XCTAssertEqual(received, [link])
    }

    func testMuteIsAccountScopedAndDoesNotReplaySeenMatches() async {
        let now = Date()
        let poster = RecordingPoster()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: InMemoryAlertStore(), now: { now })
        let user = UUID().uuidString
        let key = LocalMatchAlertCoordinator.muteKey(for: user)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        let inbox = ProviderInbox(items: [item(id: "mat_muted", notifiedAt: now)], notificationsPerHour: 4)
        let muted = await coordinator.processInbox(inbox, for: user)
        XCTAssertEqual(muted, 0)
        let other = await coordinator.processInbox(inbox, for: UUID().uuidString)
        XCTAssertEqual(other, 1)
        UserDefaults.standard.set(false, forKey: key)
        let replay = await coordinator.processInbox(inbox, for: user)
        XCTAssertEqual(replay, 0)
        let fresh = ProviderInbox(items: [item(id: "mat_new", notifiedAt: now)], notificationsPerHour: 4)
        let resumed = await coordinator.processInbox(fresh, for: user)
        XCTAssertEqual(resumed, 1)
    }

    override func tearDown() {
        TestTransport.handler = nil
        super.tearDown()
    }

    private final class RecordingPoster: LocalNotificationPosting, @unchecked Sendable {
        private let lock = NSLock()
        var status: UNAuthorizationStatus = .authorized
        var registeredCategories: [String] = []
        var posted: [(identifier: String, payload: LocalNotificationPayload)] = []

        func authorizationStatus() async -> UNAuthorizationStatus { status }
        func requestAuthorization() async throws -> Bool { status == .authorized }
        func registerCategory(_ identifier: String) {
            lock.lock(); defer { lock.unlock() }
            if !registeredCategories.contains(identifier) {
                registeredCategories.append(identifier)
            }
        }
        func add(identifier: String, payload: LocalNotificationPayload) async throws {
            lock.withLock { posted.append((identifier, payload)) }
        }
    }

    private final class InMemoryAlertStore: LocalAlertStateStoring {
        private var seen: [String: [String]] = [:]
        private var sent: [String: [Date]] = [:]

        func seenMatchIds(for userId: String) -> [String] { seen[userId] ?? [] }
        func saveSeenMatchIds(_ ids: [String], for userId: String) { seen[userId] = ids }
        func alertTimestamps(for userId: String) -> [Date] { sent[userId] ?? [] }
        func saveAlertTimestamps(_ dates: [Date], for userId: String) { sent[userId] = dates }
    }

    private func item(id: String, status: InboxItem.Status = .open, service: String = "Barber",
                      distanceM: Int = 800, neededBy: Date? = nil, notifiedAt: Date) -> InboxItem {
        InboxItem(
            matchId: id,
            requestId: "req_\(id)",
            status: status,
            serviceName: service,
            skillTags: ["barber"],
            budgetCents: 3500,
            currency: "USD",
            neededBy: neededBy,
            distanceM: distanceM,
            respondBy: notifiedAt.addingTimeInterval(300),
            notifiedAt: notifiedAt
        )
    }

    func testNewOpenMatchPostsLocalNotificationWithProviderMatchSoundAndCategory() async {
        let now = Date(timeIntervalSince1970: 1_791_568_800)
        let poster = RecordingPoster()
        let store = InMemoryAlertStore()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { now })

        let fresh = item(id: "mat_1", status: .open, service: "Haircut", distanceM: 1609, notifiedAt: now.addingTimeInterval(-10))
        let offered = item(id: "mat_2", status: .offered, service: "Fade", distanceM: 800, notifiedAt: now.addingTimeInterval(-20))
        let inbox = ProviderInbox(items: [fresh, offered], notificationsPerHour: 4)

        let count = await coordinator.processInbox(inbox, for: "usr_provider1")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(poster.registeredCategories, ["provider_match"])
        XCTAssertEqual(poster.posted.count, 1)
        let note = poster.posted[0]
        XCTAssertEqual(note.identifier, "match-mat_1")
        XCTAssertEqual(note.payload.title, "New request nearby")
        XCTAssertEqual(note.payload.body, "Haircut, 1.0 mi away, as soon as possible. Tap to offer or decline.")
        XCTAssertEqual(note.payload.categoryIdentifier, "provider_match")
        XCTAssertEqual(note.payload.soundName, "provider_match.caf")
        XCTAssertEqual(note.payload.userInfo, ["match_id": "mat_1"])

        // Polling again with the same match does not notify a second time.
        let repeatCount = await coordinator.processInbox(inbox, for: "usr_provider1")
        XCTAssertEqual(repeatCount, 0)
        XCTAssertEqual(poster.posted.count, 1)
    }

    func testDuplicateAndExpiredMatchesDoNotConsumeAlertQuota() async {
        let now = Date()
        let poster = RecordingPoster()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: InMemoryAlertStore(), now: { now })
        let fresh = item(id: "fresh", notifiedAt: now)
        let expired = item(id: "expired", notifiedAt: now.addingTimeInterval(-300))
        let inbox = ProviderInbox(items: [expired, fresh, fresh], notificationsPerHour: 4)
        await coordinator.processInbox(inbox, for: "usr_provider")
        XCTAssertEqual(poster.posted.map(\.identifier), ["match-fresh"])
    }

    func testSimultaneousMatchesAreCappedAtHourlyLimitAndResetAfterAnHour() async {
        var now = Date(timeIntervalSince1970: 1_791_568_800)
        let poster = RecordingPoster()
        let store = InMemoryAlertStore()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { now })

        let burst = (1...10).map { index in
            item(id: "mat_\(index)", status: .open, service: "Barber", distanceM: 400,
                 notifiedAt: now.addingTimeInterval(TimeInterval(index)))
        }
        let firstCount = await coordinator.processInbox(ProviderInbox(items: burst, notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(firstCount, 4)
        XCTAssertEqual(poster.posted.count, 4)
        // Newest 4 matches win when sorted descending by notifiedAt.
        XCTAssertEqual(Set(poster.posted.map(\.identifier)), Set(["match-mat_10", "match-mat_9", "match-mat_8", "match-mat_7"]))

        // An 11th match 10 minutes later is held back by the hourly cap.
        now = now.addingTimeInterval(10 * 60)
        let extra = item(id: "mat_11", status: .open, notifiedAt: now)
        let blockedCount = await coordinator.processInbox(ProviderInbox(items: [extra], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(blockedCount, 0)

        // After 61 minutes from initial alerts, capacity opens again.
        now = now.addingTimeInterval(51 * 60)
        let next = item(id: "mat_12", status: .open, notifiedAt: now)
        let resumedCount = await coordinator.processInbox(ProviderInbox(items: [next], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(resumedCount, 1)
    }

    func testDeniedPermissionAndForegroundSeenMatchesPreventAlerts() async {
        let now = Date(timeIntervalSince1970: 1_791_568_800)
        let poster = RecordingPoster()
        poster.status = .denied
        let store = InMemoryAlertStore()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { now })

        let m1 = item(id: "mat_seen", status: .open, notifiedAt: now)
        coordinator.markSeen([m1], for: "usr_p")
        poster.status = .authorized
        let seenResult = await coordinator.processInbox(ProviderInbox(items: [m1], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(seenResult, 0)

        poster.status = .denied
        let m2 = item(id: "mat_unauth", status: .open, notifiedAt: now)
        let deniedResult = await coordinator.processInbox(ProviderInbox(items: [m2], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(deniedResult, 0)

        // Switching to another account does not share seen state with usr_p.
        poster.status = .authorized
        let otherResult = await coordinator.processInbox(ProviderInbox(items: [m1], notificationsPerHour: 4), for: "usr_other")
        XCTAssertEqual(otherResult, 1)
    }

    func testRefreshOncePollsProviderInboxAndUsesBundledSoundAssetWithoutAPNs() async throws {
        // Sound file and background refresh config exist in the main bundle, and no APNs is configured.
        let mainBundle = Bundle(for: RequestModel.self)
        XCTAssertNotNil(mainBundle.url(forResource: "provider_match", withExtension: "caf"))
        let permitted = mainBundle.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        XCTAssertEqual(permitted, [LocalMatchAlertCoordinator.refreshTaskIdentifier])

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestTransport.self]
        let client = APIClient(environment: .local, session: URLSession(configuration: configuration))
        let credentials = InMemoryCredentialStore()
        let sessions = SessionStore(client: client, credentials: credentials)
        let session = Session(
            accessToken: "tok_test",
            accessTokenExpiresAt: Date().addingTimeInterval(3600),
            refreshToken: "ref_test",
            refreshTokenExpiresAt: Date().addingTimeInterval(86400),
            account: Account(userId: "usr_provider", type: .guest, scopes: ["all"]),
            consent: Consent(currentVersion: PlugConsent.version, acceptedVersion: PlugConsent.version, acceptedAt: Date())
        )
        try await sessions.adopt(session)

        let poster = RecordingPoster()
        let store = InMemoryAlertStore()
        let fixtureTime = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-09T18:01:00Z"))
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { fixtureTime })

        let profileJson = Data("""
        {"user_id":"usr_provider","skills":[{"tag":"barber","display":"Barber","parent":"personal_care","requires_licence":false}],
         "travel_radius_m":5000,"availability":[{"days":"every_day","from":"09:00","to":"21:00"}],
         "time_zone":"America/Chicago","accepting":true,"licence_on_file":false,
         "score":{"state":"new","completed_jobs":0},"created_at":"2026-10-01T12:00:00Z"}
        """.utf8)
        let inboxJson = Data("""
        {"items":[{"match_id":"mat_bg1","request_id":"req_bg1","status":"open","service_name":"Barber",
         "skill_tags":["barber"],"budget_cents":4000,"currency":"USD","needed_by":null,"distance_m":1600,
         "respond_by":"2026-10-09T18:10:00Z","notified_at":"2026-10-09T18:00:00Z"}],
         "notifications_per_hour":4}
        """.utf8)

        TestTransport.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                         headerFields: ["Content-Type": "application/json"]))
            if url.path == "/v1/providers/me" { return (response, profileJson) }
            if url.path == "/v1/providers/me/inbox" { return (response, inboxJson) }
            XCTFail("Unexpected request path: \(url.path)")
            return (response, Data())
        }

        let succeeded = await coordinator.refreshOnce(client: client, sessions: sessions)
        XCTAssertTrue(succeeded)
        XCTAssertEqual(poster.posted.count, 1)
        XCTAssertEqual(poster.posted[0].payload.userInfo["match_id"], "mat_bg1")
    }
}
