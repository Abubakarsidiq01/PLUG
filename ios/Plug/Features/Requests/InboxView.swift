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
    fileprivate let service: RequestServing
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
            case "outside_window": fieldErrors[.start] = "Choose a time from now until they need it, within 7 days."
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
        await change(item) { try await self.service.answerReservation(item.matchId, answer) }
    }

    private func change(_ item: InboxItem, _ call: () async throws -> InboxItem) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let updated = try await call()
            if let index = items.firstIndex(where: { $0.matchId == updated.matchId }) { items[index] = updated }
        } catch let api as APIError where api.code == "conflict" {
            await reload()
            errorMessage = api.fieldCode == "reservation_closed" || api.fieldCode == "no_reservation"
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
        // Never interrupt the composer or a confirmation action.
        if let match = path.last { return inbox.item(match)?.status == .offered }
        return profile.accepting || inbox.items.contains { $0.status == .offered }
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
        return "Requests from people nearby show up here.\(cap)"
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
            Text(title).plugText(.title2).accessibilityAddTraits(.isHeader).padding(.bottom, PlugTokens.Space.s3)
            PlugDivider()
            ForEach(items) { item in
                NavigationLink(value: item.matchId) { InboxRow(item: item) }
                    .buttonStyle(PlugPressStyle())
                    .accessibilityIdentifier("inbox-item-\(item.status.rawValue)")
                PlugDivider()
            }
        }
    }

    private var profileCard: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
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

// MARK: - Shared pieces

/// One wording for the hourly cap wherever it appears.
private func capLine(_ cap: Int) -> String { "PLUG sends you at most \(cap) \(cap == 1 ? "request" : "requests") an hour." }

extension InboxItem {
    var budgetText: String { budgetCents.map { "Budget \(money($0, currency))" } ?? "No budget set" }
    var neededText: String { neededBy.map { "Needed by \(clock($0))" } ?? "As soon as possible" }
    var statusTitle: String {
        switch status {
        case .open: return "New"
        case .offered: return "Offer sent"
        case .declined: return "Declined"
        case .expired: return "Missed"
        case .selected: return "Chosen"
        case .confirmed: return "Confirmed"
        case .notChosen: return "Not chosen"
        case .closed: return "Closed"
        }
    }
}

/// The clock alone today, the day too otherwise.
private func clock(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
}

/// Day, date, local time, and short time zone so overnight deadlines and bookings are unambiguous.
private func fullMoment(_ date: Date) -> String {
    let day = date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    if let zone = TimeZone.current.abbreviation(for: date) {
        return "\(day) \(zone)"
    }
    return day
}

/// A small hairline tag; filled green only for the two states that need the provider.
private struct StatusTag: View {
    let item: InboxItem
    var body: some View {
        let strong = [.open, .selected].contains(item.status)
        let shape = RoundedRectangle(cornerRadius: PlugTokens.Radius.badge, style: .continuous)
        Text(item.statusTitle).plugText(.label)
            .foregroundStyle(strong ? PlugTokens.Color.paper : PlugTokens.Color.ink900)
            .padding(.horizontal, PlugTokens.Space.s2).padding(.vertical, PlugTokens.Space.s1)
            .background(strong ? PlugTokens.Color.brandGreen : Color.clear, in: shape)
            .overlay { if !strong { shape.strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule) } }
            .fixedSize()
    }
}

/// The server's deadline, counted down each second; shows "Deadline passed" once time runs out.
/// VoiceOver hears the clock time once, not a number changing every second.
private struct Countdown: View {
    let until: Date
    let verb: String
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = until.timeIntervalSince(context.date)
            if left > 0 {
                Label("\(Duration.seconds(Int(left.rounded(.up))).formatted(.time(pattern: .minuteSecond))) left to \(verb)",
                      systemImage: "timer")
                    .plugText(.bodySmall).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .accessibilityLabel("\(verb.capitalized) by \(fullMoment(until))")
            } else {
                Label("Deadline passed", systemImage: "clock.badge.exclamationmark")
                    .plugText(.bodySmall).fontWeight(.semibold)
                    .foregroundStyle(PlugTokens.Color.alert600)
                    .accessibilityLabel("Deadline passed. \(verb.capitalized) was due by \(fullMoment(until))")
            }
        }
    }
}

private struct InboxRow: View {
    let item: InboxItem
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                let titleLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: PlugTokens.Space.s3))
                titleLayout {
                    // Untrusted display text: a plain String, never markup.
                    Text(verbatim: item.serviceName).plugText(.title3)
                        .fixedSize(horizontal: false, vertical: true)
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    StatusTag(item: item)
                }
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text(item.budgetText)
                    Text(item.neededText)
                    Text("\(distance(item.distanceM)) away")
                }
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
                if item.status == .open { Countdown(until: item.respondBy, verb: "reply") }
                if item.status == .selected, let reservation = item.reservation {
                    Countdown(until: reservation.confirmBy, verb: "confirm")
                }
            }
            .multilineTextAlignment(.leading)
            Image(systemName: "chevron.right").font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                .foregroundStyle(PlugTokens.Color.brandGreen).accessibilityHidden(true)
        }
        .foregroundStyle(PlugTokens.Color.ink900)
        .padding(.vertical, PlugTokens.Space.s4)
        .frame(minHeight: PlugTokens.minTouchTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - One matched request

struct InboxItemView: View {
    @ObservedObject var model: InboxModel
    let matchId: String
    @State private var draft = OfferDraft(start: Date())
    @State private var showErrors = false
    @State private var prepared = false
    @State private var declining = false
    @State private var releasing = false
    @State private var toast: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                if let item = model.item(matchId) {
                    header(item)
                    if let error = model.errorMessage {
                        PlugNotice(message: error, tone: .alert, actionTitle: "Try again", actionDisabled: model.isWorking) {
                            Task { await model.load() }
                        }
                    }
                    state(item)
                    if RequestService.safetyEnabled, let client = model.service as? RequestService {
                        SafetyLink(service: client, reference: item.matchId)
                    }
                } else if model.availability == .unknown || model.isWorking {
                    PlugLoadingRows()
                } else {
                    PlugNotice(title: "Not in your inbox", message: "This request is no longer in your inbox. Go back and refresh.")
                }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(PlugTokens.Color.paper)
        .navigationTitle("Request")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
            }
        }
        .refreshable { await model.load() }
        .plugToast($toast)
        .tint(PlugTokens.Color.ink900)
        .onAppear(perform: prepare)
    }

    private func prepare() {
        guard !prepared, let item = model.item(matchId) else { return }
        prepared = true
        // Half an hour out on a five-minute mark, never past what the server accepts.
        let now = Date()
        let soon = now.addingTimeInterval(30 * 60)
        let rounded = Date(timeIntervalSinceReferenceDate: (soon.timeIntervalSinceReferenceDate / 300).rounded(.up) * 300)
        draft.start = max(now, min(rounded, OfferDraft.latestStart(neededBy: item.neededBy, now: now)))
    }

    private func header(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            let tagLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2))
                : AnyLayout(HStackLayout())
            tagLayout { Overline("A request near you"); if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }; StatusTag(item: item) }
            Text(verbatim: item.serviceName).plugText(.display)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if item.status == .open { Countdown(until: item.respondBy, verb: "reply") }
            VStack(spacing: 0) {
                PlugDivider()
                valueRow("Budget", item.budgetCents.map { money($0, item.currency) } ?? "No budget set")
                valueRow("When", item.neededBy.map { "By \(clock($0))" } ?? "As soon as possible")
                valueRow("Distance", "\(distance(item.distanceM)) from your base")
                valueRow("Sent to you", clock(item.notifiedAt), last: true)
            }
            caption(item.status == .confirmed
                ? "Confirmed booking. Keep coordination details inside your booking agreement."
                : "You see what they need, not who they are or where they are.")
        }
    }

    @ViewBuilder private func state(_ item: InboxItem) -> some View {
        switch item.status {
        case .open: composer(item); declineSection(item)
        case .offered:
            if let offer = item.offer { sentOffer(offer, title: "Offer sent",
                line: "They see your offer next to any others. If they choose it, you confirm it here.") }
        case .declined:
            PlugNotice(title: "You declined", message: "Declining is free. It never counts against you.")
        case .expired:
            PlugNotice(
                title: "Missed",
                message: "The time to reply ran out before you answered.",
                detail: "Reply deadline: \(fullMoment(item.respondBy))"
            )
        case .selected: selected(item)
        case .confirmed:
            if let reservation = item.reservation { booking(reservation, offer: item.offer, confirmed: true, requestId: item.requestId) }
            if let live = model.service as? RequestService {
                BookingCoordinationCard(requestId: item.requestId, service: live, myRole: .provider, isPortal: true)
            }
            if let offer = item.offer { sentOffer(offer, title: "Your offer", line: nil, showExpiry: false) }
        case .notChosen:
            PlugNotice(
                title: "Not chosen",
                message: notChosenLine(item),
                detail: notChosenDetail(item)
            )
            if let offer = item.offer { sentOffer(offer, title: "Your offer", line: nil) }
        case .closed:
            PlugNotice(title: "Closed", message: item.reservation?.status == .canceled
                       ? "They canceled the request. Nothing is booked."
                       : "The request was canceled or ended before it was settled. This doesn’t count against you.")
        }
    }

    private func notChosenLine(_ item: InboxItem) -> String {
        switch item.reservation?.status {
        case .released: return "You said you couldn’t make it. Nothing is booked."
        case .timedOut: return "The time to confirm ran out. Nothing is booked."
        default: return "They chose another offer, or your offer ended."
        }
    }

    private func notChosenDetail(_ item: InboxItem) -> String? {
        guard let reservation = item.reservation, reservation.status == .timedOut else { return nil }
        return "Confirm deadline: \(fullMoment(reservation.confirmBy))"
    }

    // MARK: Composer

    private func composer(_ item: InboxItem) -> some View {
        let now = Date()
        let latest = OfferDraft.latestStart(neededBy: item.neededBy, now: now)
        let errors = showErrors ? draft.errors(for: item, now: now).merging(model.fieldErrors) { local, _ in local }
            : model.fieldErrors
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            Text("Send an offer").plugText(.title)
            PlugTextField(title: "Your price in dollars", text: $draft.price, error: errors[.price])
                .keyboardType(.decimalPad)
                .onChange(of: draft.price) { _, _ in model.clearFieldError(.price) }
                .accessibilityIdentifier("offer-price")
            if item.budgetCents != nil {
                caption("You can quote above their budget. They’ll see your price before choosing.")
            }
            if latest > now {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    DisclosureGroup {
                        DatePicker("Start time", selection: $draft.start, in: now...latest,
                                   displayedComponents: [.date, .hourAndMinute])
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .onChange(of: draft.start) { _, _ in model.clearFieldError(.start) }
                            .accessibilityIdentifier("offer-start-picker")
                    } label: {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                            Text("Start time").plugText(.label)
                            Text(draft.start.formatted(date: .abbreviated, time: .shortened))
                                .plugText(.body).fontWeight(.semibold)
                        }
                        .foregroundStyle(PlugTokens.Color.ink950)
                        .frame(minHeight: PlugTokens.minTouchTarget, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .tint(PlugTokens.Color.brandGreen)
                    .accessibilityIdentifier("offer-start")
                    if let error = errors[.start] { fieldError(error) }
                }
            } else {
                fieldError("Their time has passed, so a start time can’t be offered.")
            }
            noteField(errors[.note])
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let ranOut = item.respondBy <= context.date
                VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                    if ranOut { PlugNotice(title: "Time to reply ran out", message: "This request no longer takes offers.") }
                    Button(model.isWorking ? "Sending…" : "Send offer") {
                        showErrors = true
                        guard draft.errors(for: item, now: Date()).isEmpty, let body = draft.body() else { return }
                        Task { if await model.send(item, body: body) { toast = "Offer sent" } }
                    }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .disabled(model.isWorking || latest <= now || ranOut)
                    .accessibilityIdentifier("offer-send")
                }
            }
            caption("They see your price, time, and note. Leave out phone numbers, emails, and links. Contact happens after the booking is confirmed.")
        }
        .plugCard()
    }

    private func noteField(_ error: String?) -> some View {
        OfferNoteField(note: $draft.note, error: error) {
            model.clearFieldError(.note)
        }
    }

    private func declineSection(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            PlugDivider().padding(.bottom, PlugTokens.Space.s4)
            Button("Decline this request") { declining = true }
                .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                .disabled(model.isWorking)
                .accessibilityIdentifier("inbox-decline")
            caption("Declining is free and never counts against you. Not replying does.")
        }
        .confirmationDialog("Decline this request?", isPresented: $declining, titleVisibility: .visible) {
            ForEach(DeclineReason.allCases) { reason in
                Button(reason.title) { Task { await model.decline(item, reason: reason) } }
            }
            Button("Decline without a reason") { Task { await model.decline(item, reason: nil) } }
            Button("Keep it", role: .cancel) { }
        } message: {
            Text("A reason is optional. It is never shown to the person who asked.")
        }
    }

    // MARK: Offer and booking

    private func sentOffer(_ offer: ServiceOffer, title: String, line: String?, showExpiry: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            Text(title).plugText(.title2)
            Text(money(offer.priceCents, offer.currency)).plugDisplay(PlugTokens.TypeSize.hero, weight: 500).monospacedDigit()
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.35)
            VStack(spacing: 0) {
                PlugDivider()
                valueRow("Start", showExpiry ? clock(offer.availableAt) : fullMoment(offer.availableAt),
                         last: !showExpiry && offer.note == nil)
                if showExpiry {
                    valueRow("Offer ends", clock(offer.expiresAt), last: offer.note == nil)
                }
            }
            if let note = offer.note {
                Text(verbatim: note).plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
            if let line { caption(line) }
        }
        .plugCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox-offer-sent")
    }

    private func booking(_ reservation: Reservation, offer: ServiceOffer?, confirmed: Bool, requestId: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if confirmed {
                Label { Text("You confirmed") } icon: { DrawnCheck(size: 22, circled: true) }
                    .plugText(.title3).foregroundStyle(PlugTokens.Color.brandGreen)
                Text("Booked").plugText(.display)
            } else {
                Overline("They chose your offer")
                Text("Can you make it?").plugText(.display)
            }
            if let offer, !confirmed {
                valueRow("Agreed price", money(offer.priceCents, offer.currency), last: true)
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text("Booking reference").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(reservation.bookingRef).plugDisplay(PlugTokens.TypeSize.hero, weight: 500).monospaced().kerning(4)
                    .accessibilityLabel(reservation.bookingRef.map(String.init).joined(separator: " "))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("booking-ref")
            if confirmed {
                VStack(spacing: 0) {
                    PlugDivider()
                    if let offer {
                        valueRow("Agreed price", money(offer.priceCents, offer.currency))
                        valueRow("Start", fullMoment(offer.availableAt))
                    }
                    if let confirmedAt = reservation.confirmedAt {
                        valueRow("Confirmed at", fullMoment(confirmedAt))
                    }
                    valueRow("Location", "Coordinate below", last: true)
                }
                if let live = model.service as? RequestService, let offer, let requestId {
                    BookingOutcomeCard(requestId: requestId, service: live, availableAt: offer.availableAt)
                }
                caption("Both of you can quote this reference.")
            } else {
                VStack(spacing: 0) {
                    PlugDivider()
                    valueRow("Confirm by", fullMoment(reservation.confirmBy), last: true)
                }
                Countdown(until: reservation.confirmBy, verb: "confirm")
                Text("Nothing is booked until you confirm.").plugText(.body).fontWeight(.medium)
            }
        }
        .plugCard()
    }

    private func selected(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if let reservation = item.reservation { booking(reservation, offer: item.offer, confirmed: false) }
            Button(model.isWorking ? "Confirming…" : "Confirm") { Task { await model.answer(item, .confirm) } }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .disabled(model.isWorking)
                .accessibilityIdentifier("inbox-confirm")
            Button("Can’t make it") { releasing = true }
                .buttonStyle(PlugButtonStyle(kind: .outline))
                .disabled(model.isWorking)
                .accessibilityIdentifier("inbox-release")
                .confirmationDialog("Release this booking?", isPresented: $releasing, titleVisibility: .visible) {
                    Button("I can’t make it", role: .destructive) { Task { await model.answer(item, .release) } }
                    Button("Keep it", role: .cancel) { }
                } message: {
                    Text("They can choose another offer, if one is left.")
                }
            if let offer = item.offer { sentOffer(offer, title: "Your offer", line: nil) }
        }
    }

    private func fieldError(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle")
            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct OfferNoteField: View {
    @Binding var note: String
    let error: String?
    let onChange: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            HStack {
                Text("Note (optional)").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Spacer()
                Text("\(note.count)/\(OfferDraft.noteLimit)").plugText(.label).monospacedDigit()
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .accessibilityLabel("\(OfferDraft.noteLimit - note.count) characters left")
            }
            TextField("", text: $note, axis: .vertical)
                .plugText(.body).lineLimit(2...4)
                .padding(PlugTokens.Space.s3)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                    .strokeBorder(error != nil && !focused ? PlugTokens.Color.alert600
                                  : focused ? PlugTokens.Color.brandGreen : PlugTokens.Color.ruleControl,
                                  lineWidth: focused ? PlugShape.focusRule : PlugShape.rule))
                .focused($focused)
                .onChange(of: note) { _, value in
                    if value.count > OfferDraft.noteLimit { note = String(value.prefix(OfferDraft.noteLimit)) }
                    onChange()
                }
                .accessibilityLabel("Note (optional)")
                .accessibilityIdentifier("offer-note")
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Confirmed-booking coordination thread shared by customer and provider booking cards.
/// Degrades gracefully when messages are unavailable (e.g. non-portal or 404).
struct BookingCoordinationCard: View {
    let requestId: String
    let service: RequestService
    let myRole: BookingMessage.SenderRole
    let isPortal: Bool

    @State private var messages: [BookingMessage] = []
    @State private var unavailable = false
    @State private var sharingAddress = false
    @State private var addressDraft = ""
    @State private var messageDraft = ""
    @State private var sending = false
    @State private var sendError: String?
    @State private var loadFailed = false
    @State private var pendingAttempt: (kind: BookingMessage.Kind, body: String, key: String)?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if isPortal && !unavailable {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                        Text("Coordination").plugText(.title3).foregroundStyle(PlugTokens.Color.ink900)
                        Spacer(minLength: 0)
                        if !loadFailed {
                            Button {
                                Task { await loadMessages() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: PlugTokens.TypeSize.body, weight: .medium))
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Refresh coordination messages")
                        }
                    }

                    if loadFailed {
                        PlugNotice(message: "We couldn’t load messages.", tone: .alert, actionTitle: "Try again") {
                            Task { await loadMessages() }
                        }
                    }
                    if !messages.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            PlugDivider()
                            ForEach(messages) { message in
                                messageRow(message)
                                PlugDivider()
                            }
                        }
                    } else {
                        Text("Share arrival updates, an address, or quick messages here.")
                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: PlugTokens.Space.s2) { arrivalButtons }
                        VStack(spacing: PlugTokens.Space.s2) { arrivalButtons }
                    }

                    DisclosureGroup("Share address", isExpanded: $sharingAddress) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                            PlugTextField(title: "Street address or meeting spot", text: $addressDraft)
                                .textContentType(.fullStreetAddress)
                            Button(sending ? "Sending…" : "Send address") {
                                let trimmed = addressDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty else { return }
                                Task {
                                    if await send(kind: .addressShare, body: trimmed) {
                                        addressDraft = ""
                                        sharingAddress = false
                                    }
                                }
                            }
                            .buttonStyle(PlugButtonStyle(kind: .secondary))
                            .disabled(sending || addressDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.top, PlugTokens.Space.s2)
                    }
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .tint(PlugTokens.Color.brandGreen)

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        PlugTextField(title: "Message", text: $messageDraft)
                        Button(sending ? "Sending…" : "Send message") {
                            let trimmed = messageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            Task {
                                if await send(kind: .text, body: trimmed) {
                                    messageDraft = ""
                                }
                            }
                        }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .disabled(sending || messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let sendError {
                        Text(sendError).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .plugCard()
                .accessibilityIdentifier("booking-coordination")
            }
        }
        .task(id: requestId) {
            guard isPortal else { return }
            await loadMessages()
        }
    }

    @ViewBuilder
    private var arrivalButtons: some View {
        Button("On my way") {
            Task { await send(kind: .arrivalStatus, body: "on_my_way") }
        }
        .buttonStyle(PlugButtonStyle(kind: .outline))
        .disabled(sending)
        Button("I’m here") {
            Task { await send(kind: .arrivalStatus, body: "arrived") }
        }
        .buttonStyle(PlugButtonStyle(kind: .outline))
        .disabled(sending)
    }

    private func messageRow(_ message: BookingMessage) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
            HStack(alignment: .firstTextBaseline) {
                Text(senderTitle(message.senderRole))
                    .plugText(.label)
                    .foregroundStyle(message.senderRole == myRole ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                Spacer(minLength: PlugTokens.Space.s2)
                Text(clock(message.createdAt))
                    .plugText(.caption)
                    .foregroundStyle(PlugTokens.Color.ink600)
            }
            switch message.kind {
            case .arrivalStatus:
                Label(arrivalText(message.body),
                      systemImage: message.body == "arrived" ? "mappin.circle.fill" : "figure.walk")
                    .plugText(.body).fontWeight(.medium)
                    .foregroundStyle(PlugTokens.Color.brandGreen)
            case .addressShare:
                Text("Shared address").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(verbatim: message.body).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = mapsURL(for: message.body) {
                    Button { openURL(url) } label: {
                        Label("Open in Maps", systemImage: "map")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                }
            case .text:
                Text(verbatim: message.body).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, PlugTokens.Space.s3)
    }

    private func senderTitle(_ role: BookingMessage.SenderRole) -> String {
        if role == myRole { return "You" }
        return role == .customer ? "Customer" : "Provider"
    }

    private func arrivalText(_ body: String) -> String {
        switch body {
        case "on_my_way": return "On my way"
        case "arrived": return "I’m here"
        default: return body
        }
    }

    private func mapsURL(for address: String) -> URL? {
        guard let encoded = address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              !encoded.isEmpty else { return nil }
        return URL(string: "https://maps.apple.com/?q=\(encoded)")
    }

    private func loadMessages() async {
        do {
            let received = try await service.bookingMessages(requestId)
            guard !Task.isCancelled else { return }
            messages = received
            unavailable = false
        } catch let api as APIError where api.code == "not_found" || api.code == "forbidden" {
            unavailable = true
        } catch {
            loadFailed = true
            return
        }
        loadFailed = false
    }

    @discardableResult
    private func send(kind: BookingMessage.Kind, body: String) async -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !trimmed.isEmpty, trimmed.unicodeScalars.count <= 500 else { return false }
        if pendingAttempt?.kind != kind || pendingAttempt?.body != trimmed {
            pendingAttempt = (kind, trimmed, UUID().uuidString)
        }
        guard let attempt = pendingAttempt else { return false }
        sending = true
        sendError = nil
        defer { sending = false }
        do {
            let created = try await service.sendBookingMessage(requestId, kind: attempt.kind, body: attempt.body, key: attempt.key)
            pendingAttempt = nil
            if !messages.contains(where: { $0.messageId == created.messageId }) {
                messages.append(created)
            }
            return true
        } catch let api as APIError where api.code == "validation_failed" || api.code == "conflict" {
            pendingAttempt = nil
            sendError = api.code == "conflict" ? "This booking can’t take messages right now."
                : "Check your message and try again."
            return false
        } catch {
            sendError = "Couldn’t send. Try again."
            return false
        }
    }
}

#if DEBUG
private struct ProviderRatingsView: View {
    let service: RequestService
    @State private var profile: ReputationV2?
    @State private var reviews: [ProviderReview] = []
    @State private var selected: ProviderReview?
    @State private var loading = false
    @State private var failed = false
    @State private var sent = false
    @State private var hasMore = false
    @State private var pageFailed = false

    var body: some View {
        ScrollView {
            // Eager on purpose: two cards and the reviews loaded so far. As a LazyVStack, scrolling
            // to the end of the page left the app never idle and UI tests timed out waiting for it.
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                if sent {
                    PlugNotice(title: "Dispute received", message: "This rating won’t count while we review it.")
                }
                if failed {
                    PlugNotice(message: "We couldn’t refresh your ratings.", tone: .alert,
                               actionTitle: "Try again", actionDisabled: loading) { Task { await refresh() } }
                } else if let profile {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                        if profile.verified {
                            Label("Verified provider", systemImage: "checkmark.seal.fill")
                                .plugText(.title3).foregroundStyle(PlugTokens.Color.brandGreen)
                        }
                        scoreRow("Overall", profile.overall)
                        ForEach(profile.skills.keys.sorted(), id: \.self) { key in
                            if let skill = profile.skills[key] {
                                PlugDivider()
                                scoreRow(key.replacingOccurrences(of: "_", with: " ").capitalized, skill)
                            }
                        }
                        Text("Your preview uses approved ratings. Ratings show after you complete a few jobs.")
                            .plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .plugCard()

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                        Text("Reviews").plugText(.title2).accessibilityAddTraits(.isHeader)
                        PlugDivider()
                        if reviews.isEmpty {
                            Text("No reviews yet.").plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                                .padding(.vertical, PlugTokens.Space.s2)
                        }
                        ForEach(reviews) { item in
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                                Text(item.submittedAt, style: .date)
                                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                if item.status == .published {
                                    Text("\(item.score) / 100")
                                        .plugText(.title3).monospacedDigit()
                                    if let review = item.review {
                                        Text(verbatim: review).plugText(.body)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    if item.canDispute {
                                        Button("Dispute rating") { selected = item }
                                            .disabled(loading)
                                            .buttonStyle(PlugButtonStyle(kind: .outline))
                                    } else {
                                        Text("Review complete")
                                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                        Text("Rating upheld")
                                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                    }
                                } else {
                                    Text(item.status == .held ? "Under review" : "Overturned")
                                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                    Text("Not counted")
                                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                }
                            }
                            .padding(.vertical, PlugTokens.Space.s3)
                            PlugDivider()
                        }
                    }
                    if hasMore {
                        Button(pageFailed ? "Retry older reviews" : "Load older reviews") {
                            Task { await loadMore() }
                        }
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                        .disabled(loading)
                        .accessibilityIdentifier("older-reviews")
                    }
                } else { PlugLoadingRows(label: "Loading ratings…") }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
            .padding(PlugTokens.Space.s6)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Ratings and reviews")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task { await refresh() }
        .refreshable { await refresh() }
        .sheet(item: $selected) { item in
            DisputeForm(service: service, item: item) {
                selected = nil
                sent = true
                profile = nil
                reviews = []
                Task { await refresh() }
            }
        }
    }

    private func scoreRow(_ label: String, _ score: ReputationV2.Score) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
            Text(label).plugText(.title3)
            Text(score.value.map { "\($0) / 100" } ?? (score.state == .new ? "New" : "Too new"))
                .plugText(.title2).monospacedDigit()
            Text("\(score.completedJobs) completed \(score.completedJobs == 1 ? "job" : "jobs")")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            async let snapshot = service.reputation()
            async let page = service.providerReviews()
            let (summary, items) = try await (snapshot, page)
            try Task.checkCancellation()
            profile = summary
            reviews = Array(items.prefix(RequestService.reviewPageSize))
            hasMore = items.count > RequestService.reviewPageSize
            pageFailed = false
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func loadMore() async {
        guard !loading, hasMore, let cursor = reviews.last?.id else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await service.providerReviews(after: cursor)
            try Task.checkCancellation()
            guard reviews.last?.id == cursor else { return }
            let existing = Set(reviews.map(\.id))
            guard !page.contains(where: { existing.contains($0.id) }) else {
                throw APIError.contractViolation(requestID: nil)
            }
            reviews.append(contentsOf: page.prefix(RequestService.reviewPageSize))
            hasMore = page.count > RequestService.reviewPageSize
            pageFailed = false
        } catch { if !Task.isCancelled { pageFailed = true } }
    }
}

private struct DisputeForm: View {
    let service: RequestService
    let item: ProviderReview
    let submitted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var key = UUID().uuidString
    @State private var busy = false
    @State private var failed = false
    private var reason: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    Text("What should we check?").plugText(.title2)
                    Text("You can dispute this rating once. A person will review the booking. Leave out contact details.")
                        .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("Reason for review", text: $text, axis: .vertical)
                        .plugText(.body)
                        .accessibilityIdentifier("dispute-reason")
                        .lineLimit(4...10)
                        .padding(PlugTokens.Space.s3)
                        .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                            .strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule))
                        .disabled(busy)
                        .onChange(of: text) { _, _ in key = UUID().uuidString }
                    Text("\(reason.unicodeScalars.count) / 500")
                        .plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                    if failed {
                        PlugNotice(message: "We couldn’t confirm your dispute. Retry or close and refresh your reviews.", tone: .alert)
                    }
                    Button(busy ? "Sending…" : "Submit dispute") { Task { await send() } }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .disabled(busy || reason.isEmpty || reason.unicodeScalars.count > 500)
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .padding(PlugTokens.Space.s6)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Dispute rating")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { Button("Cancel") { dismiss() }.disabled(busy) }
            .interactiveDismissDisabled(busy)
        }
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }

    private func send() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.dispute(item, reason: reason, key: key)
            submitted()
        } catch { failed = true }
    }
}
#endif
