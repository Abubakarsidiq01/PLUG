import BackgroundTasks
import Foundation
import UserNotifications

/// P3-local-alerts: Background app refresh polls GET /v1/providers/me/inbox and posts local
/// notifications with PLUG's provider_match sound and category, capped at the server's hourly limit.
/// No APNs or remote push registration is used. No ask text, coordinates, or PII are stored.
struct LocalNotificationPayload: Equatable, Sendable {
    let title: String
    let body: String
    let categoryIdentifier: String
    let soundName: String
    let userInfo: [String: String]
}

protocol LocalNotificationPosting: Sendable {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization() async throws -> Bool
    func registerCategory(_ identifier: String)
    func add(identifier: String, payload: LocalNotificationPayload) async throws
}

struct UserNotificationPoster: LocalNotificationPosting {
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func requestAuthorization() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func registerCategory(_ identifier: String) {
        let category = UNNotificationCategory(identifier: identifier, actions: [], intentIdentifiers: [])
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    func add(identifier: String, payload: LocalNotificationPayload) async throws {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.categoryIdentifier = payload.categoryIdentifier
        content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: payload.soundName))
        content.userInfo = payload.userInfo
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }
}

protocol LocalAlertStateStoring: AnyObject {
    func seenMatchIds(for userId: String) -> [String]
    func saveSeenMatchIds(_ ids: [String], for userId: String)
    func alertTimestamps(for userId: String) -> [Date]
    func saveAlertTimestamps(_ dates: [Date], for userId: String)
}

final class UserDefaultsAlertStateStore: LocalAlertStateStoring {
    private let defaults: UserDefaults
    private let seenPrefix = "plug.local_alerts.seen."
    private let sentPrefix = "plug.local_alerts.sent."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func seenMatchIds(for userId: String) -> [String] {
        defaults.stringArray(forKey: seenPrefix + userId) ?? []
    }

    func saveSeenMatchIds(_ ids: [String], for userId: String) {
        defaults.set(ids, forKey: seenPrefix + userId)
    }

    func alertTimestamps(for userId: String) -> [Date] {
        (defaults.array(forKey: sentPrefix + userId) as? [Double] ?? []).map(Date.init(timeIntervalSince1970:))
    }

    func saveAlertTimestamps(_ dates: [Date], for userId: String) {
        defaults.set(dates.map(\.timeIntervalSince1970), forKey: sentPrefix + userId)
    }
}

@MainActor
final class LocalMatchAlertCoordinator {
    nonisolated static let categoryIdentifier = "provider_match"
    static let soundName = "provider_match.caf"
    static let refreshTaskIdentifier = "app.plug.inbox-refresh"
    static let refreshIntervalSeconds: TimeInterval = 15 * 60
    private static let hourSeconds: TimeInterval = 3600
    private static let maxSeenStored = 200

    private let poster: LocalNotificationPosting
    private let store: LocalAlertStateStoring
    private let now: () -> Date
    private var processingUsers = Set<String>()
    private var didRegisterTask = false

    init(poster: LocalNotificationPosting = UserNotificationPoster(),
         store: LocalAlertStateStoring = UserDefaultsAlertStateStore(),
         now: @escaping () -> Date = Date.init) {
        self.poster = poster
        self.store = store
        self.now = now
    }

    func registerCategory() {
        poster.registerCategory(Self.categoryIdentifier)
    }

    static func muteKey(for userId: String) -> String {
        "plug.localMatchAlerts.muted." + userId
    }

    private func muted(_ userId: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.muteKey(for: userId))
    }

    func requestAuthorizationIfNeeded(for userId: String) async {
        guard !muted(userId) else { return }
        registerCategory()
        let status = await poster.authorizationStatus()
        guard status == .notDetermined, !muted(userId) else { return }
        _ = try? await poster.requestAuthorization()
    }

    /// Marks matches the provider already sees in the foreground inbox as seen so a later background
    /// refresh does not buzz for them again.
    func markSeen(_ items: [InboxItem], for userId: String) {
        var seen = store.seenMatchIds(for: userId)
        var seenSet = Set(seen)
        for item in items where !seenSet.contains(item.matchId) {
            seen.append(item.matchId)
            seenSet.insert(item.matchId)
        }
        if seen.count > Self.maxSeenStored {
            seen = Array(seen.suffix(Self.maxSeenStored))
        }
        store.saveSeenMatchIds(seen, for: userId)
    }

    /// Processes an inbox snapshot fetched by background refresh, posting up to the hourly cap of
    /// local notifications for newly arrived open matches. Returns the count of alerts posted.
    @discardableResult
    func processInbox(_ inbox: ProviderInbox, for userId: String) async -> Int {
        // MainActor can re-enter during notification authorization or delivery.
        guard processingUsers.insert(userId).inserted else { return 0 }
        defer { processingUsers.remove(userId) }
        registerCategory()
        let currentNow = now()
        let recent = store.alertTimestamps(for: userId).filter {
            let delta = currentNow.timeIntervalSince($0)
            return delta >= 0 && delta < Self.hourSeconds
        }
        var seen = store.seenMatchIds(for: userId)
        var seenSet = Set(seen)

        var batch = Set<String>()
        let freshOpen = inbox.items
            .filter { $0.status == .open && $0.respondBy > currentNow
                && !seenSet.contains($0.matchId) && batch.insert($0.matchId).inserted }
            .sorted { $0.notifiedAt > $1.notifiedAt }

        for item in inbox.items where !seenSet.contains(item.matchId) {
            seen.append(item.matchId)
            seenSet.insert(item.matchId)
        }
        if seen.count > Self.maxSeenStored {
            seen = Array(seen.suffix(Self.maxSeenStored))
        }
        store.saveSeenMatchIds(seen, for: userId)

        let cap = min(max(inbox.notificationsPerHour, 0), 10)
        let remaining = max(0, cap - recent.count)
        guard !muted(userId), remaining > 0, !freshOpen.isEmpty else {
            store.saveAlertTimestamps(recent, for: userId)
            return 0
        }

        let status = await poster.authorizationStatus()
        guard status == .authorized || status == .provisional || status == .ephemeral else {
            store.saveAlertTimestamps(recent, for: userId)
            return 0
        }

        var updatedTimestamps = recent
        var posted = 0
        for item in freshOpen.prefix(remaining) {
            guard !muted(userId) else { break }
            let payload = Self.payload(for: item, now: currentNow)
            do {
                try await poster.add(identifier: "match-\(item.matchId)", payload: payload)
                updatedTimestamps.append(currentNow)
                posted += 1
            } catch {
                continue
            }
        }
        store.saveAlertTimestamps(updatedTimestamps, for: userId)
        return posted
    }

    func registerBackgroundRefresh(client: APIClient, sessions: SessionStore) {
        guard !didRegisterTask else { return }
        didRegisterTask = true
        registerCategory()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskIdentifier, using: nil) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    refreshTask.setTaskCompleted(success: false)
                    return
                }
                self.scheduleBackgroundRefresh()
                let work = Task { @MainActor in
                    await self.refreshOnce(client: client, sessions: sessions)
                }
                refreshTask.expirationHandler = {
                    work.cancel()
                }
                let ok = await work.value
                refreshTask.setTaskCompleted(success: ok)
            }
        }
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
        request.earliestBeginDate = now().addingTimeInterval(Self.refreshIntervalSeconds)
        try? BGTaskScheduler.shared.submit(request)
    }

    func refreshOnce(client: APIClient, sessions: SessionStore) async -> Bool {
        let restored: Session?
        if let active = await sessions.current() {
            restored = active
        } else {
            restored = await sessions.restore()
        }
        guard let session = restored else { return true }
        let service = RequestService(client: client, sessions: sessions, userId: session.account.userId)
        do {
            guard let profile = try await service.providerProfile(), profile.accepting,
                  let inbox = try await service.inbox() else {
                return true
            }
            _ = await processInbox(inbox, for: session.account.userId)
            return true
        } catch {
            return false
        }
    }

    /// Formats `contracts/messages/templates.v1.json` (`push.provider_match`):
    /// title: "New request nearby"
    /// body:  "{service}, {distance} away, {window}. Tap to offer or decline."
    static func payload(for item: InboxItem, now: Date = Date(),
                        timeZone: TimeZone = .current) -> LocalNotificationPayload {
        let service = item.serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let miles = max(0.1, Double(min(item.distanceM, 80_000)) / 1609.344)
        let distance = String(format: "%.1f mi", locale: Locale(identifier: "en_US_POSIX"), miles)
        let window = windowText(neededBy: item.neededBy, now: now, timeZone: timeZone)
        let body = "\(service), \(distance) away, \(window). Tap to offer or decline."
        return LocalNotificationPayload(
            title: "New request nearby",
            body: body,
            categoryIdentifier: categoryIdentifier,
            soundName: soundName,
            userInfo: ["match_id": item.matchId]
        )
    }

    static func windowText(neededBy: Date?, now: Date, timeZone: TimeZone) -> String {
        guard let neededBy else { return "as soon as possible" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = calendar.isDate(neededBy, inSameDayAs: now) ? "h:mm a" : "EEE h:mm a"
        return "by \(formatter.string(from: neededBy))"
    }
}

struct ScoutLink: Identifiable, Equatable, Sendable {
    static let category = "scout_task"
    let id: String

    init?(category: String, payload: [AnyHashable: Any]) {
        guard category == Self.category,
              payload.keys.allSatisfy({ ($0 as? String) == "aps" || ($0 as? String) == "task_id" }),
              let task = payload["task_id"] as? String,
              task.wholeMatch(of: #/tsk_[a-zA-Z0-9-]{1,60}/#) != nil else { return nil }
        id = task
    }
}

final class LocalNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    @MainActor private var pendingScout: ScoutLink?
    @MainActor var onOpenScout: ((ScoutLink) -> Void)? {
        didSet {
            if let pendingScout, let onOpenScout {
                self.pendingScout = nil
                onOpenScout(pendingScout)
            }
        }
    }
    @MainActor func openScout(_ link: ScoutLink) {
        if let onOpenScout { onOpenScout(link) } else { pendingScout = link }
    }

    var onOpenInbox: (@MainActor () -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.categoryIdentifier == LocalMatchAlertCoordinator.categoryIdentifier {
            await onOpenInbox?()
        } else if let link = ScoutLink(category: response.notification.request.content.categoryIdentifier,
                                       payload: response.notification.request.content.userInfo) {
            await openScout(link)
        }
    }
}
