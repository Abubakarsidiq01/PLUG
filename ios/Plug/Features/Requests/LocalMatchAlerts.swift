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
        // The center keeps one set, so every PLUG category is registered together.
        let identifiers: Set<String> = [identifier, LocalMatchAlertCoordinator.categoryIdentifier, NeighborAskAlerts.categoryIdentifier]
        UNUserNotificationCenter.current().setNotificationCategories(
            Set(identifiers.map { UNNotificationCategory(identifier: $0, actions: [], intentIdentifiers: []) }))
    }

    func add(identifier: String, payload: LocalNotificationPayload) async throws {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.categoryIdentifier = payload.categoryIdentifier
        content.sound = payload.soundName.isEmpty ? .default : UNNotificationSound(named: UNNotificationSoundName(rawValue: payload.soundName))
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

    /// For a deleted account: its alert history and its mute setting.
    func erase(for userId: String) {
        for key in [seenPrefix + userId, sentPrefix + userId, LocalMatchAlertCoordinator.muteKey(for: userId)] {
            defaults.removeObject(forKey: key)
        }
    }
}

@MainActor
final class LocalMatchAlertCoordinator {
    static let shared = LocalMatchAlertCoordinator()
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

    nonisolated static func muteKey(for userId: String) -> String {
        "plug.localMatchAlerts.muted." + userId
    }

    private func muted(_ userId: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.muteKey(for: userId))
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await poster.authorizationStatus()
    }

    func requestAuthorizationIfNeeded(for userId: String) async {
        guard !muted(userId) else { return }
        registerCategory()
        let status = await poster.authorizationStatus()
        guard status == .notDetermined, !muted(userId) else { return }
        _ = try? await poster.requestAuthorization()
    }

    static func selectionKey(matchId: String, reservationId: String) -> String {
        "selected:\(matchId):\(reservationId)"
    }

    private func appendSeen(_ keys: [String], to seen: inout [String], set seenSet: inout Set<String>) {
        for key in keys where seenSet.insert(key).inserted {
            seen.append(key)
        }
        if seen.count > Self.maxSeenStored {
            seen = Array(seen.suffix(Self.maxSeenStored))
            seenSet = Set(seen)
        }
    }

    /// Marks matches the provider already sees in the foreground inbox as seen so a later background
    /// refresh does not buzz for them again. A `.selected` item uses a distinct key so seeing an
    /// `.open` match never suppresses a later selection alert.
    func markSeen(_ items: [InboxItem], for userId: String) {
        var seen = store.seenMatchIds(for: userId)
        var seenSet = Set(seen)
        var keys: [String] = []
        for item in items {
            keys.append(item.matchId)
            if item.status == .selected, let reservation = item.reservation {
                keys.append(Self.selectionKey(matchId: item.matchId, reservationId: reservation.reservationId))
            }
        }
        appendSeen(keys, to: &seen, set: &seenSet)
        store.saveSeenMatchIds(seen, for: userId)
    }

    /// Processes an inbox snapshot fetched by background refresh, posting up to the hourly cap of
    /// local notifications for newly arrived open matches and pending selections. Returns the count
    /// of alerts posted.
    @discardableResult
    func processInbox(_ inbox: ProviderInbox, for userId: String) async -> Int {
        await processInbox(inbox, for: userId, allowOpenMatches: true)
    }

    @discardableResult
    func processInbox(_ inbox: ProviderInbox, for userId: String, allowOpenMatches: Bool) async -> Int {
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

        var selectedBatch = Set<String>()
        let freshSelected = inbox.items
            .compactMap { item -> (item: InboxItem, reservation: Reservation, key: String)? in
                guard item.status == .selected,
                      let reservation = item.reservation,
                      reservation.status == .pending,
                      reservation.confirmBy > currentNow else { return nil }
                let key = Self.selectionKey(matchId: item.matchId, reservationId: reservation.reservationId)
                guard !seenSet.contains(key), selectedBatch.insert(key).inserted else { return nil }
                return (item, reservation, key)
            }
            .sorted { $0.reservation.confirmBy < $1.reservation.confirmBy }

        var openBatch = Set<String>()
        let freshOpen = allowOpenMatches ? inbox.items
            .filter { $0.status == .open && $0.respondBy > currentNow
                && !seenSet.contains($0.matchId) && openBatch.insert($0.matchId).inserted }
            .sorted { $0.notifiedAt > $1.notifiedAt } : []

        if muted(userId) {
            // Suppress matches received while explicitly muted so unmuting does not replay them.
            var suppressed = freshSelected.map(\.key)
            suppressed.append(contentsOf: freshOpen.map(\.matchId))
            if !suppressed.isEmpty {
                appendSeen(suppressed, to: &seen, set: &seenSet)
                store.saveSeenMatchIds(seen, for: userId)
            }
            store.saveAlertTimestamps(recent, for: userId)
            return 0
        }

        let cap = min(max(inbox.notificationsPerHour, 0), 10)
        var remaining = max(0, cap - recent.count)
        guard remaining > 0, (!freshSelected.isEmpty || !freshOpen.isEmpty) else {
            store.saveAlertTimestamps(recent, for: userId)
            return 0
        }

        let status = await poster.authorizationStatus()
        guard status == .authorized || status == .provisional || status == .ephemeral else {
            store.saveAlertTimestamps(recent, for: userId)
            return 0
        }

        guard !muted(userId) else {
            store.saveAlertTimestamps(recent, for: userId)
            return 0
        }

        var updatedTimestamps = recent
        var delivered: [String] = []
        var posted = 0

        for entry in freshSelected {
            guard remaining > 0, !muted(userId) else { break }
            // Authorization and earlier deliveries can suspend while the inbox marks rows seen.
            guard entry.reservation.confirmBy > now(),
                  !store.seenMatchIds(for: userId).contains(entry.key) else { continue }
            let payload = Self.selectedPayload(for: entry.item, reservation: entry.reservation, now: currentNow)
            do {
                try await poster.add(
                    identifier: "selected-\(entry.item.matchId)-\(entry.reservation.reservationId)",
                    payload: payload
                )
                delivered.append(entry.key)
                updatedTimestamps.append(currentNow)
                posted += 1
                remaining -= 1
            } catch {
                continue
            }
        }

        for item in freshOpen {
            guard remaining > 0, !muted(userId) else { break }
            guard item.respondBy > now(),
                  !store.seenMatchIds(for: userId).contains(item.matchId) else { continue }
            let payload = Self.payload(for: item, now: currentNow)
            do {
                try await poster.add(identifier: "match-\(item.matchId)", payload: payload)
                delivered.append(item.matchId)
                updatedTimestamps.append(currentNow)
                posted += 1
                remaining -= 1
            } catch {
                continue
            }
        }

        if !delivered.isEmpty {
            seen = store.seenMatchIds(for: userId)
            seenSet = Set(seen)
            appendSeen(delivered, to: &seen, set: &seenSet)
            store.saveSeenMatchIds(seen, for: userId)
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
            // Poll even while paused so pending confirmation alerts still reach the provider.
            guard let profile = try await service.providerProfile(),
                  let inbox = try await service.inbox() else {
                return true
            }
            _ = await processInbox(inbox, for: session.account.userId, allowOpenMatches: profile.accepting)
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

    /// Formats a lock-screen-safe selection alert with service name and confirm-by deadline.
    static func selectedPayload(for item: InboxItem, reservation: Reservation,
                                now: Date = Date(), timeZone: TimeZone = .current) -> LocalNotificationPayload {
        let service = item.serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deadline = deadlineText(reservation.confirmBy, now: now, timeZone: timeZone)
        let body = "\(service). Confirm \(deadline) to book it. Tap to open Inbox."
        return LocalNotificationPayload(
            title: "Customer chose your offer",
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

    static func deadlineText(_ date: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "h:mm a" : "EEE, MMM d, h:mm a"
        let stamp = formatter.string(from: date)
        if let zone = timeZone.abbreviation(for: date) {
            return "by \(stamp) \(zone)"
        }
        return "by \(stamp)"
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

    @MainActor private var pendingMatch: String?
    @MainActor var onOpenMatch: ((String) -> Void)? {
        didSet {
            if let pendingMatch, let onOpenMatch {
                self.pendingMatch = nil
                onOpenMatch(pendingMatch)
            }
        }
    }
    var onOpenInbox: (@MainActor () -> Void)?
    var onOpenNeighbors: (@MainActor () -> Void)?

    @MainActor private func openMatch(_ matchId: String) {
        if let onOpenMatch {
            onOpenMatch(matchId)
        } else if let onOpenInbox {
            onOpenInbox()
        } else {
            pendingMatch = matchId
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.categoryIdentifier == LocalMatchAlertCoordinator.categoryIdentifier {
            if let matchId = response.notification.request.content.userInfo["match_id"] as? String,
               matchId.range(of: "\\Amat_[A-Za-z0-9-]{1,60}\\z", options: .regularExpression) != nil {
                await openMatch(matchId)
            } else {
                await onOpenInbox?()
            }
        } else if response.notification.request.content.categoryIdentifier == NeighborAskAlerts.categoryIdentifier {
            await onOpenNeighbors?()
        } else if let link = ScoutLink(category: response.notification.request.content.categoryIdentifier,
                                       payload: response.notification.request.content.userInfo) {
            await openScout(link)
        }
    }
}
