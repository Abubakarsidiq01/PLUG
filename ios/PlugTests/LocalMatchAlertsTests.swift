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
        var addError: Error?
        var duringAdd: (@MainActor @Sendable () -> Void)?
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
            let error = lock.withLock { () -> Error? in
                if let addError { return addError }
                posted.append((identifier, payload))
                return nil
            }
            if let error { throw error }
            await duringAdd?()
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

    private final class StubNotification: NSObject, @unchecked Sendable {
        private let storedRequest: UNNotificationRequest
        init(request: UNNotificationRequest) { self.storedRequest = request }
        @objc var request: UNNotificationRequest { storedRequest }
    }

    private final class StubNotificationResponse: NSObject, @unchecked Sendable {
        private let storedNotification: StubNotification
        init(notification: StubNotification) { self.storedNotification = notification }
        @objc var notification: AnyObject { storedNotification }
    }

    private func item(id: String, status: InboxItem.Status = .open, service: String = "Barber",
                      distanceM: Int = 800, neededBy: Date? = nil, notifiedAt: Date,
                      respondBy: Date? = nil, reservation: Reservation? = nil) -> InboxItem {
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
            respondBy: respondBy ?? notifiedAt.addingTimeInterval(300),
            notifiedAt: notifiedAt,
            reservation: reservation
        )
    }

    func testForegroundSeenDuringDeliveryIsPreserved() async {
        let now = Date()
        let store = InMemoryAlertStore()
        let poster = RecordingPoster()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { now })
        let user = UUID().uuidString
        let first = item(id: "mat_first", notifiedAt: now)
        let second = item(id: "mat_second", notifiedAt: now.addingTimeInterval(-1))
        poster.duringAdd = { [weak coordinator] in coordinator?.markSeen([second], for: user) }
        let inbox = ProviderInbox(items: [first, second], notificationsPerHour: 4)
        let count = await coordinator.processInbox(inbox, for: user)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(Set(store.seenMatchIds(for: user)), [first.matchId, second.matchId])
        XCTAssertEqual(poster.posted.first?.identifier, "match-mat_first")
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

    func testSelectedPendingReservationAlertsEvenAfterOpenMatchWasSeen() async {
        let now = Date(timeIntervalSince1970: 1_791_568_800)
        let poster = RecordingPoster()
        let store = InMemoryAlertStore()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { now })

        let open = item(id: "mat_sel1", status: .open, service: "Haircut", distanceM: 1600,
                        notifiedAt: now.addingTimeInterval(-30))
        coordinator.markSeen([open], for: "usr_p")

        let reservation = Reservation(
            reservationId: "rsv_1",
            offerId: "off_1",
            status: .pending,
            bookingRef: "K7QM",
            confirmBy: now.addingTimeInterval(600),
            createdAt: now.addingTimeInterval(-5)
        )
        let selected = item(id: "mat_sel1", status: .selected, service: "Haircut", distanceM: 1600,
                            notifiedAt: now.addingTimeInterval(-30), reservation: reservation)
        let inbox = ProviderInbox(items: [selected], notificationsPerHour: 4)

        let count = await coordinator.processInbox(inbox, for: "usr_p")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(poster.posted.count, 1)
        XCTAssertEqual(poster.posted[0].payload.title, "Customer chose your offer")
        XCTAssertEqual(poster.posted[0].payload.userInfo["match_id"], "mat_sel1")

        let repeatCount = await coordinator.processInbox(inbox, for: "usr_p")
        XCTAssertEqual(repeatCount, 0)
        XCTAssertEqual(poster.posted.count, 1)
    }

    func testCapDeniedAndFailedAddDoNotMarkMatchesSeen() async {
        var now = Date(timeIntervalSince1970: 1_791_568_800)
        let poster = RecordingPoster()
        let store = InMemoryAlertStore()
        let coordinator = LocalMatchAlertCoordinator(poster: poster, store: store, now: { now })

        // Denied permission must not mark the match seen.
        poster.status = .denied
        let deniedItem = item(id: "mat_denied", notifiedAt: now)
        let deniedCount = await coordinator.processInbox(ProviderInbox(items: [deniedItem], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(deniedCount, 0)
        XCTAssertFalse(store.seenMatchIds(for: "usr_p").contains("mat_denied"))

        poster.status = .authorized
        let authorizedCount = await coordinator.processInbox(ProviderInbox(items: [deniedItem], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(authorizedCount, 1)
        XCTAssertEqual(poster.posted.last?.identifier, "match-mat_denied")

        // A throwing add must not mark the match seen.
        poster.addError = NSError(domain: "PlugTests", code: 1)
        let failItem = item(id: "mat_fail", notifiedAt: now)
        let failCount = await coordinator.processInbox(ProviderInbox(items: [failItem], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(failCount, 0)
        XCTAssertFalse(store.seenMatchIds(for: "usr_p").contains("mat_fail"))

        poster.addError = nil
        let retryCount = await coordinator.processInbox(ProviderInbox(items: [failItem], notificationsPerHour: 4), for: "usr_p")
        XCTAssertEqual(retryCount, 1)
        XCTAssertEqual(poster.posted.last?.identifier, "match-mat_fail")

        // Hourly cap overflow must not be marked seen and alerts once the cap resets.
        let capUser = "usr_cap"
        let first = item(id: "mat_cap1", notifiedAt: now.addingTimeInterval(2),
                         respondBy: now.addingTimeInterval(2 * 3600))
        let overflow = item(id: "mat_cap2", notifiedAt: now.addingTimeInterval(1),
                            respondBy: now.addingTimeInterval(2 * 3600))
        let cappedCount = await coordinator.processInbox(
            ProviderInbox(items: [first, overflow], notificationsPerHour: 1),
            for: capUser
        )
        XCTAssertEqual(cappedCount, 1)
        XCTAssertTrue(store.seenMatchIds(for: capUser).contains("mat_cap1"))
        XCTAssertFalse(store.seenMatchIds(for: capUser).contains("mat_cap2"))

        // While remaining == 0, a new item is still not marked seen.
        let zeroRemainingItem = item(id: "mat_cap3", notifiedAt: now,
                                     respondBy: now.addingTimeInterval(2 * 3600))
        let blockedCount = await coordinator.processInbox(
            ProviderInbox(items: [overflow, zeroRemainingItem], notificationsPerHour: 1),
            for: capUser
        )
        XCTAssertEqual(blockedCount, 0)
        XCTAssertFalse(store.seenMatchIds(for: capUser).contains("mat_cap2"))
        XCTAssertFalse(store.seenMatchIds(for: capUser).contains("mat_cap3"))

        // After an hour, the cap resets and the overflow item alerts.
        now = now.addingTimeInterval(61 * 60)
        let afterResetCount = await coordinator.processInbox(
            ProviderInbox(items: [overflow], notificationsPerHour: 1),
            for: capUser
        )
        XCTAssertEqual(afterResetCount, 1)
        XCTAssertEqual(poster.posted.last?.identifier, "match-mat_cap2")
    }

    func testPausedProviderStillAlertsSelectedReservation() async throws {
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
         "time_zone":"America/Chicago","accepting":false,"licence_on_file":false,
         "score":{"state":"new","completed_jobs":0},"created_at":"2026-10-01T12:00:00Z"}
        """.utf8)
        let inboxJson = Data("""
        {"items":[
          {"match_id":"mat_open-paused","request_id":"req_open-paused","status":"open","service_name":"Barber",
           "skill_tags":["barber"],"budget_cents":4000,"currency":"USD","needed_by":null,"distance_m":1600,
           "respond_by":"2026-10-09T18:10:00Z","notified_at":"2026-10-09T18:00:00Z"},
          {"match_id":"mat_sel-paused","request_id":"req_sel-paused","status":"selected","service_name":"Haircut",
           "skill_tags":["barber"],"budget_cents":4000,"currency":"USD","needed_by":null,"distance_m":1600,
           "respond_by":"2026-10-09T18:10:00Z","notified_at":"2026-10-09T18:00:00Z",
           "offer":{"offer_id":"off_paused1","distance_m":1600,"service_name":"Haircut","price_cents":2800,
                    "currency":"USD","available_at":"2026-10-09T18:20:00Z","expires_at":"2026-10-09T18:35:00Z",
                    "observed_at":"2026-10-09T18:00:08Z","truth_label":"confirmed","source":"portal",
                    "provider_score":{"state":"new","completed_jobs":1}},
           "reservation":{"reservation_id":"rsv_paused1","offer_id":"off_paused1","status":"pending",
                          "booking_ref":"K7QM","confirm_by":"2026-10-09T18:15:00Z",
                          "created_at":"2026-10-09T18:00:30Z"}}
        ],"notifications_per_hour":4}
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
        XCTAssertEqual(poster.posted[0].payload.title, "Customer chose your offer")
        XCTAssertEqual(poster.posted[0].payload.userInfo["match_id"], "mat_sel-paused")
    }

    func testNotificationDelegateRoutesValidMatchIdToOnOpenMatch() async {
        func deliver(userInfo: [AnyHashable: Any], to delegate: LocalNotificationDelegate) async {
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = LocalMatchAlertCoordinator.categoryIdentifier
            content.userInfo = userInfo
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            let notification = StubNotification(request: request)
            let response = StubNotificationResponse(notification: notification)
            await delegate.userNotificationCenter(
                UNUserNotificationCenter.current(),
                didReceive: unsafeBitCast(response, to: UNNotificationResponse.self)
            )
            _ = (notification, response)
        }

        let delegate = LocalNotificationDelegate()
        var openedMatches: [String] = []
        var inboxOpens = 0
        delegate.onOpenMatch = { openedMatches.append($0) }
        delegate.onOpenInbox = { inboxOpens += 1 }

        let validId = "mat_01JA3P2B6D0F4H8K2M6P0R4T8V"
        let cold = LocalNotificationDelegate()
        await deliver(userInfo: ["match_id": validId], to: cold)
        var deferred: [String] = []
        cold.onOpenMatch = { deferred.append($0) }
        cold.onOpenMatch = { deferred.append($0) }
        XCTAssertEqual(deferred, [validId])

        await deliver(userInfo: ["match_id": validId], to: delegate)
        XCTAssertEqual(openedMatches, [validId])
        XCTAssertEqual(inboxOpens, 0)

        for invalidUserInfo in [[:], ["match_id": "mat_../bad"], ["match_id": "req_123"],
                                ["match_id": "mat_"], ["match_id": 42]] as [[AnyHashable: Any]] {
            await deliver(userInfo: invalidUserInfo, to: delegate)
        }
        XCTAssertEqual(openedMatches, [validId])
        XCTAssertEqual(inboxOpens, 5)

        delegate.onOpenMatch = nil
        await deliver(userInfo: ["match_id": validId], to: delegate)
        XCTAssertEqual(inboxOpens, 6)
    }
}
