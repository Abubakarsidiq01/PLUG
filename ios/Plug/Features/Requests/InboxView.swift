import SwiftUI
import UserNotifications

/// The provider's side of a request (manual v4 Figure A2, P3.S16): what was matched, the offer
/// they send, and the confirmation they owe once chosen. Every state comes from the server; the
/// app never moves a match or a reservation by itself.
@MainActor
final class InboxModel: ObservableObject {
    enum Availability { case unknown, unavailable, available }
    @Published private(set) var availability = Availability.unknown
    @Published private(set) var items: [InboxItem] = []
    @Published private(set) var notificationsPerHour: Int?
    @Published private(set) var isWorking = false
    @Published private(set) var errorMessage: String?
    /// Inline composer errors from the server's 400 details.
    @Published private(set) var fieldErrors: [OfferDraft.Field: String] = [:]
    /// Bookings this screen showed as confirmed until the server said otherwise.
    @Published private(set) var endedBookings: Set<String> = []
    /// The inbox says confirmed for completed jobs too, so only the outcome tells a closed booking apart.
    @Published private(set) var outcomes: [String: BookingOutcome.State] = [:]
    private var outcomesRead: Set<String> = []
    let service: RequestServing
    /// One key per offer: a retry of the same offer after a lost response replays it.
    private var offerAttempt: (matchId: String, body: ProviderOfferCreate, key: String)?

    init(service: RequestServing) {
        self.service = service
    }

    func item(_ matchId: String) -> InboxItem? { items.first { $0.matchId == matchId } }

    func load() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        await reload()
        await readClosedOutcomes()
    }

    func isNotVerified(_ item: InboxItem) -> Bool {
        item.status == .confirmed && item.offer?.answersClosed() == true
            && outcomes[item.requestId].map { $0 != .completed } ?? false
    }

    func note(_ outcome: BookingOutcome, for requestId: String) {
        if outcomes[requestId] != outcome.state { outcomes[requestId] = outcome.state }
    }

    /// Once for each closed booking; the open booking's own card reports later changes.
    private func readClosedOutcomes() async {
        guard let live = service as? RequestService, errorMessage == nil else { return }
        for item in items where item.status == .confirmed && item.offer?.answersClosed() == true
            && !outcomesRead.contains(item.requestId) {
            do {
                if let outcome = try await live.outcome(item.requestId) { note(outcome, for: item.requestId) }
                outcomesRead.insert(item.requestId)
            } catch { return }
        }
    }

    /// Never interrupts the composer or a confirmation action.
    func follows(_ openMatch: String?, accepting: Bool) -> Bool {
        let moving: [InboxItem.Status] = [.offered, .confirmed]
        if let openMatch { return item(openMatch).map { moving.contains($0.status) } ?? false }
        return accepting || items.contains { moving.contains($0.status) }
    }

    // Stop on failure so a timed refresh cannot erase the retry message or hammer a rate limit.
    func followChanges(wait: () async throws -> Void = { try await Task.sleep(for: .seconds(15)) }) async {
        while availability == .available, errorMessage == nil, !Task.isCancelled {
            do { try await wait() } catch { return }
            guard !Task.isCancelled, availability == .available, errorMessage == nil else { return }
            await load()
        }
    }

    private func reload() async {
        do {
            let snapshot = try await service.inbox()
            guard !Task.isCancelled else { return }
            let nextItems = snapshot?.items ?? []
            let ended = items.filter { old in
                old.status == .confirmed && nextItems.contains { $0.matchId == old.matchId && $0.status != .confirmed }
            }
            if !ended.isEmpty { endedBookings.formUnion(ended.map(\.matchId)) }
            let nextAvailability: Availability = snapshot == nil ? .unavailable : .available
            if items != nextItems { items = nextItems }
            if notificationsPerHour != snapshot?.notificationsPerHour {
                notificationsPerHour = snapshot?.notificationsPerHour
            }
            if availability != nextAvailability { availability = nextAvailability }
            if errorMessage != nil { errorMessage = nil }
        } catch where Task.isCancelled {
            return
        } catch let api as APIError where api.code == "not_found" {
            // inbox() already maps its 404 to nil; this only keeps message(for:) from reloading again.
            errorMessage = "We couldn’t load your inbox."
        } catch {
            errorMessage = await message(for: error, action: "load your inbox")
        }
    }

    func clearFieldError(_ field: OfferDraft.Field) { fieldErrors[field] = nil }

    /// True when the server accepted the offer; the inbox is then reloaded so the item reads offered.
    @discardableResult
    func send(_ item: InboxItem, body: ProviderOfferCreate) async -> Bool {
        guard !isWorking, item.status == .open else { return false }
        if offerAttempt?.matchId != item.matchId || offerAttempt?.body != body {
            offerAttempt = (item.matchId, body, UUID().uuidString)
        }
        guard let attempt = offerAttempt else { return false }
        isWorking = true
        errorMessage = nil
        fieldErrors = [:]
        defer { isWorking = false }
        do {
            _ = try await service.sendOffer(item.requestId, attempt.body, key: attempt.key)
            offerAttempt = nil
            await reload()
            return true
        } catch let api as APIError where api.code == "validation_failed" {
            offerAttempt = nil
            switch api.fieldCode {
            case "over_budget": fieldErrors[.price] = "Your price is above what this request allows."
            case "outside_window": fieldErrors[.start] = OfferDraft.windowError
            case "contact_in_note": fieldErrors[.note] = "Leave out phone numbers, emails, and links. Contact happens after the booking is confirmed."
            default: errorMessage = "Check the price, time, and note, then send again. Nothing was sent."
            }
        } catch let api as APIError where api.code == "conflict" && api.fieldCode == "request_in_progress" {
            // The first send is still being handled: keep the key so a retry replays it.
            errorMessage = "Your offer is still being sent. Wait a moment, then send again safely."
        } catch let api as APIError where api.code == "conflict" {
            offerAttempt = nil
            await reload()
            switch api.fieldCode {
            case "already_offered": errorMessage = "You already sent an offer for this request."
            case "request_closed": errorMessage = "This request has closed. This is where it stands now."
            default: errorMessage = "We couldn’t confirm whether your offer was sent. This is where it stands now."
            }
        } catch {
            errorMessage = await message(for: error, action: "confirm whether your offer was sent. Send again safely")
        }
        return false
    }

    func decline(_ item: InboxItem, reason: DeclineReason?) async {
        await change(item) { try await self.service.decline(item.matchId, reason: reason) }
    }

    func answer(_ item: InboxItem, _ answer: ReservationAnswer) async {
        await change(item, confirming: answer == .confirm) { try await self.service.answerReservation(item.matchId, answer) }
    }

    private func change(_ item: InboxItem, confirming: Bool = false, _ call: () async throws -> InboxItem) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let updated = try await call()
            if let index = items.firstIndex(where: { $0.matchId == updated.matchId }) { items[index] = updated }
        } catch let api as APIError where api.code == "conflict" {
            await reload()
            // Still waiting for an answer after the reload, so the time was refused, not the booking.
            errorMessage = confirming && api.fieldCode == "reservation_closed" && self.item(item.matchId)?.status == .selected
                ? "Couldn’t confirm. It may overlap another booking, or the start time has passed. If you can’t go, tap Can’t make it."
                : api.fieldCode == "reservation_closed" || api.fieldCode == "no_reservation"
                ? "This booking can no longer be answered. This is where it stands now."
                : "This request has closed. This is where it stands now."
        } catch {
            errorMessage = await message(for: error, action: "confirm your answer. Try again")
        }
    }

    /// Fails closed: a signed-out caller sees nothing of the inbox, and a match that is gone
    /// (or an inbox switched off, both 404) is reloaded so the screen shows the server's state.
    private func message(for error: Error, action: String) async -> String {
        if let api = error as? APIError {
            switch api.code {
            case "rate_limited": return "Too many tries. Wait, then try again."
            case "unauthenticated":
                items = []
                notificationsPerHour = nil
                availability = .unknown
                return "Your session ended. Sign in again to continue."
            case "forbidden": return "Your provider account can’t do this right now."
            case "not_found":
                await reload()
                return "This request is no longer in your inbox."
            default: break
            }
        }
        return "We couldn’t \(action)."
    }
}

/// The provider's Inbox (manual v4 §2.3). It shows only when this account has a provider
/// profile. While the server's inbox is off it says so plainly instead of showing invented requests.
struct InboxView: View {
    let service: RequestServing
    let profile: ProviderProfile
    let onChange: (ProviderProfile) -> Void
    @StateObject private var location = RequestLocationModel()
    @StateObject private var inbox: InboxModel
    @State private var editing = false
    @State private var path: [String] = []
    @State private var alertsStatus: UNAuthorizationStatus = .notDetermined
    @Binding private var openMatchId: String?
    @AppStorage private var alertsMuted: Bool
    let isSelected: Bool
    let onVisible: ([InboxItem]) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    init(service: RequestServing, profile: ProviderProfile, onChange: @escaping (ProviderProfile) -> Void,
         isSelected: Bool, onVisible: @escaping ([InboxItem]) -> Void,
         openMatchId: Binding<String?> = .constant(nil)) {
        self.isSelected = isSelected
        self.onVisible = onVisible
        self.service = service
        self.profile = profile
        self.onChange = onChange
        _openMatchId = openMatchId
        _alertsMuted = AppStorage(wrappedValue: false, LocalMatchAlertCoordinator.muteKey(for: profile.userId))
        _inbox = StateObject(wrappedValue: InboxModel(service: service))
    }

    private var active: Bool { isSelected && scenePhase == .active }
    private var listVisible: Bool { active && path.isEmpty && !editing }

    private var followsChanges: Bool {
        guard active, !editing, inbox.availability == .available, inbox.errorMessage == nil else { return false }
        return inbox.follows(path.last, accepting: profile.accepting)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        PageTitle(title: "Inbox")
                        Label(profile.accepting ? "Receiving requests" : "Paused",
                              systemImage: profile.accepting ? "tray.and.arrow.down" : "pause.circle")
                            .plugText(.body)
                            .foregroundStyle(profile.accepting ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                    }
                    if alertsStatus == .denied {
                        PlugNotice(
                            title: "Alerts are off",
                            message: "New request and booking confirmation alerts are turned off in iPhone Settings. Check Inbox so you don’t miss a deadline.",
                            actionTitle: "Open Settings"
                        ) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .accessibilityIdentifier("inbox-alerts-off")
                    } else if alertsMuted {
                        PlugNotice(
                            title: "Alerts are muted",
                            message: "Nearby request and booking confirmation alerts are muted for this account in Profile. Check Inbox so you don’t miss a deadline."
                        )
                        .accessibilityIdentifier("inbox-alerts-off")
                    }
                    if let error = inbox.errorMessage {
                        PlugNotice(message: error, tone: .alert, actionTitle: "Try again", actionDisabled: inbox.isWorking) {
                            Task { await inbox.load() }
                        }
                    }
                    switch inbox.availability {
                    case .available where !inbox.items.isEmpty: list
                    case .available: emptyState(title: "No requests yet", line: emptyLine)
                    case .unavailable:
                        emptyState(title: "Requests aren’t switched on yet",
                                   line: "Your skills and hours are saved.")
                    case .unknown:
                        if inbox.errorMessage == nil {
                            PlugLoadingRows(label: "Checking your inbox")
                        }
                    }
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["PLUG_RATINGS_ENABLED"] == "YES",
                       let client = service as? RequestService {
                        NavigationLink { ProviderRatingsView(service: client) } label: {
                            Label("Ratings and reviews", systemImage: "text.bubble")
                        }.buttonStyle(PlugButtonStyle(kind: .outline))
                    }
                    #endif
                    profileCard
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
            }
            .background(PlugTokens.Color.paper)
            .toolbar(.hidden, for: .navigationBar)
            .refreshable { await inbox.load() }
            .navigationDestination(for: String.self) { matchId in InboxItemView(model: inbox, matchId: matchId) }
            .sheet(isPresented: $editing) {
                ProviderOnboardingView(service: service, location: location, current: profile,
                                       inboxAvailable: inbox.availability == .unknown ? nil : inbox.availability == .available) { saved in
                    editing = false
                    onChange(saved)
                }
            }
        }
        .task(id: active) {
            if active {
                consumeOpenMatch(reload: false)
                await refreshAlertStatus()
                await inbox.load()
            }
        }
        .task(id: followsChanges) { if followsChanges { await inbox.followChanges() } }
        .onChange(of: openMatchId) { _, _ in consumeOpenMatch(reload: true) }
        .onChange(of: listVisible) { _, visible in
            if visible { onVisible(inbox.items) }
        }
        .onChange(of: inbox.items) { _, items in
            if listVisible { onVisible(items) }
        }
    }

    private func refreshAlertStatus() async {
        let status = await LocalMatchAlertCoordinator.shared.authorizationStatus()
        guard !Task.isCancelled else { return }
        if alertsStatus != status { alertsStatus = status }
    }

    private func consumeOpenMatch(reload: Bool) {
        guard active, let matchId = openMatchId, !matchId.isEmpty else { return }
        openMatchId = nil
        if path.last != matchId {
            path = [matchId]
        }
        if reload { Task { await inbox.load() } }
    }

    private var emptyLine: String {
        let cap = inbox.notificationsPerHour.map { " " + capLine($0) } ?? ""
        if !profile.accepting { return "Turn on matching in your service settings to get new work." }
        return "PLUG can’t always alert you in time. Open Inbox often. Each request has a short reply deadline.\(cap)"
    }

    private func emptyState(title: String, line: String) -> some View {
        PlugEmptyState(systemImage: profile.accepting ? "tray" : "pause.circle", title: title, message: line)
            .foregroundStyle(PlugTokens.Color.ink900)
            .accessibilityIdentifier("inbox-empty")
    }

    /// Items that need an answer first, then the rest, each in the server's order.
    private var list: some View {
        let waiting = inbox.items.filter { [.open, .selected].contains($0.status) }
        let earlier = inbox.items.filter { ![.open, .selected].contains($0.status) }
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
            if !waiting.isEmpty { section("Needs your answer", waiting) }
            if !earlier.isEmpty { section("Earlier", earlier) }
            if let cap = inbox.notificationsPerHour {
                caption(capLine(cap))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox-list")
    }

    private func section(_ title: String, _ items: [InboxItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).plugText(.title2).accessibilityAddTraits(.isHeader).padding(.bottom, PlugTokens.Space.s4)
            PlugDivider()
            ForEach(items) { item in
                NavigationLink(value: item.matchId) { InboxRow(item: item, notVerified: inbox.isNotVerified(item)) }
                    .buttonStyle(PlugPressStyle())
                    .accessibilityIdentifier("inbox-item-\(item.status.rawValue)")
                PlugDivider()
            }
        }
    }

    private var profileCard: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            BusinessIdentity(name: profile.business?.name ?? "Your business", business: profile.business, score: profile.score)
            if let about = profile.business?.about { Text(about).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600) }
            if let links = profile.business?.links { BusinessLinks(links: links) }
            Text("What you offer").plugText(.title2).foregroundStyle(PlugTokens.Color.ink900)
            PlugFlowLayout {
                ForEach(profile.skills) { skill in
                    SkillKey(title: skill.display, fill: PlugTokens.Color.sunk)
                }
                ForEach(profile.customSkills ?? [], id: \.self) { label in
                    SkillKey(title: label, fill: PlugTokens.Color.card)
                        .accessibilityLabel("\(label), your own skill")
                }
            }
            FlowMetrics(items: [("Travel area", distance(profile.travelRadiusM), "location"),
                                ("Licence", profile.licenceOnFile ? "On file" : "None given", "doc.text")], compact: true)
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                Text("Your hours").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(profile.availability.map(\.summary).joined(separator: "\n")).plugText(.body)
            }
            Button("Edit business & services") { editing = true }
                .buttonStyle(PlugButtonStyle(kind: .secondary))
                .accessibilityIdentifier("provider-edit")
        }
        .marketCard()
    }
}

/// One wording for the hourly cap wherever it appears.
private func capLine(_ cap: Int) -> String { "PLUG sends you at most \(cap) \(cap == 1 ? "request" : "requests") an hour." }
