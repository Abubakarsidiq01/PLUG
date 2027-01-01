import SwiftUI

/// One scope of the caller's earlier asks. Memory only, like RequestModel: nothing is written to the device.
@MainActor
final class RecentAsks: ObservableObject {
    @Published private(set) var items: [AskSummary]?
    @Published private(set) var nextCursor: String?
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    @Published private(set) var pageFailed = false
    @Published private(set) var signedOut = false
    private var generation = UUID()

    var isEmpty: Bool { items?.isEmpty == true && !failed }

    /// Drops the list and any read in flight.
    func reset() {
        generation = UUID()
        items = nil
        nextCursor = nil
        loading = false
        failed = false
        pageFailed = false
        signedOut = false
    }

    func load(_ service: RequestService, scope: BookingScope, append: Bool = false) async {
        if append && (loading || nextCursor == nil) { return }
        let cursor = append ? nextCursor : nil
        let token = UUID()
        generation = token
        pageFailed = false
        loading = true
        defer { if generation == token { loading = false } }
        do {
            let page = try await service.asks(scope: scope, after: cursor)
            guard generation == token, !Task.isCancelled else { return }
            items = (append ? items ?? [] : []) + page.items
            nextCursor = page.nextCursor
            failed = false
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            let code = (error as? APIError)?.code
            if code == "unauthenticated" {
                reset()
                signedOut = true
            } else if append && code != "validation_failed" {
                pageFailed = true
            } else {
                failed = true
            }
        }
    }
}

extension CustomerBooking {
    /// These can still be read, answered or rated. An expired or canceled booking is a plain receipt.
    var opensInDetail: Bool { [.userSelected, .confirmed, .completed].contains(request.status) }
}

extension RequestModel {
    /// A finished ask without a booking. One that expired on its question has its own button.
    var canAskAgain: Bool {
        !askExpired && (request?.nextAction == .showNoResult || request?.status == .canceled || placeQuestion.map { $0.status != .asking } == true)
    }
}

struct ActivityView: View {
    @ObservedObject var model: RequestModel
    let service: RequestService
    let isGuest: Bool
    let enabled: Bool
    let visible: Bool
    @State private var scope: BookingScope = .active
    @State private var bookings: [CustomerBooking]?
    @State private var nextCursor: String?
    @State private var pageFailed = false
    @State private var selected: CustomerBooking?
    @State private var loading = false
    @State private var loadFailed = false
    @State private var signedOut = false
    @State private var generation = UUID()
    @StateObject private var recent = RecentAsks()
    @State private var selectedAsk: AskSummary?
    @State private var scrolled = false
    let goToAsk: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    if showsCurrent {
                        Text("Your requests").plugText(.title).accessibilityAddTraits(.isHeader)
                    } else {
                        PageTitle(title: "Your requests")
                    }
                    if !enabled {
                        PlugNotice(message: "Requests aren’t available right now.")
                    } else {
                        scopeSwitch
                    }
                    if showsCurrent {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                            HStack(spacing: PlugTokens.Space.s4) {
                                SymbolTile(name: model.placeQuestion.map { PlaceKind.resolve($0.placeName ?? $0.text).rawValue }
                                           ?? "briefcase.fill", size: 44)
                                Text(model.statusTitle)
                                    .plugText(.title3)
                                    .foregroundStyle(PlugTokens.Color.brandGreen)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(model.askedText)
                                .plugText(.hero)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                                .accessibilityAddTraits(.isHeader)
                                .fixedSize(horizontal: false, vertical: true)
                            PlugDivider()
                            if let place = model.placeQuestion {
                                Label("\(place.progress.answered) \(place.progress.answered == 1 ? "reply" : "replies") from \(place.progress.notified) invited", systemImage: "bubble.left.and.bubble.right")
                                    .plugText(.bodySmall)
                                    .monospacedDigit()
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if let request = model.request {
                                Label("\(request.progress.replied) \(request.progress.replied == 1 ? "reply" : "replies") · \(model.offers.count) \(model.offers.count == 1 ? "offer" : "offers")", systemImage: "tray.fill")
                                    .plugText(.bodySmall)
                                    .monospacedDigit()
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if model.isCached {
                                caption("Showing your last update. Pull down to refresh.")
                            }
                            if let error = model.errorMessage {
                                Text(error)
                                    .plugText(.bodySmall)
                                    .foregroundStyle(PlugTokens.Color.alert600)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Button("View request") { model.openAnswer = true; goToAsk() }
                                .buttonStyle(FlowActionStyle(primary: true))
                            if canStartAnother {
                                Button("Start another request") {
                                    model.leaveBookingForNewRequest()
                                    if !model.hasAsk { goToAsk() }
                                }
                                .buttonStyle(FlowActionStyle(primary: false))
                                .disabled(model.isWorking)
                                caption("Your booking stays here in Activity.")
                            }
                        }.plugCard()
                    }
                    if enabled { bookingList }
                    if !showsCurrent && enabled && scope == .active && bookings?.isEmpty == true && !loadFailed && recent.isEmpty {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                            SymbolTile(name: "tray", size: 52)
                            Text("No current request").plugText(.title)
                            caption("Ask about a place or find a service nearby. Replies and upcoming bookings will appear here.")
                            Button("Start a request", action: goToAsk)
                                .buttonStyle(FlowActionStyle(primary: true))
                                .padding(.top, PlugTokens.Space.s1)
                        }.plugCard()
                    }
                    if enabled && !signedOut { recentAsks }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
                .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY < -PlugTokens.Space.s2 } action: { scrolled = $0 }
            }
            .refreshable {
                if model.hasAsk { await model.refresh() }
                await reload()
            }
            .task(id: canLoad ? scope : nil) {
                if canLoad { await reload() }
            }
            .sheet(item: $selectedAsk) { ask in
                RequestScope(service: service, ask: ask) { detail in
                    AskView(model: detail, provider: nil, service: service, showingBooking: true, isGuest: isGuest,
                            onAskAgain: askAgain) { _ in }
                        .safeAreaInset(edge: .bottom) {
                            if detail.canAskAgain {
                                Button("Ask again") {
                                    let words = detail.askedText
                                    selectedAsk = nil
                                    askAgain(words)
                                }
                                .buttonStyle(FlowActionStyle(primary: true))
                                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s2)
                                .background(PlugTokens.Color.paper)
                                .accessibilityIdentifier("activity-ask-again")
                            }
                        }
                        .task(id: visible) {
                            detail.setActive(visible)
                            if visible { await detail.refresh() }
                        }
                        .onDisappear { detail.setActive(false) }
                }
                .id(ask.id)
            }
            .sheet(item: $selected) { booking in
                if !booking.opensInDetail {
                    bookingReceipt(booking)
                } else {
                RequestScope(service: service, booking: booking) { detail in
                    AskView(model: detail, provider: nil, service: service, showingBooking: true) { _ in }
                        .task(id: visible) {
                            detail.setActive(visible)
                            if visible { await detail.refresh() }
                        }
                        .onDisappear { detail.setActive(false) }
                }
                .id(booking.id)
                }
            }
            .background { PlugAmbient() }
            .plugStatusStrip(hero: true, scrolled: scrolled)
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// Drawn like the Appearance control on Profile: a sand track with a solid green choice.
    private var scopeSwitch: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
        return layout {
            ForEach(BookingScope.allCases, id: \.self) { option in
                let active = scope == option
                Button { select(option) } label: {
                    Text(option.rawValue.capitalized)
                        .plugText(.label)
                        .foregroundStyle(active ? PlugTokens.Color.paper : PlugTokens.Color.ink900)
                        .frame(maxWidth: .infinity, minHeight: PlugTokens.minTouchTarget)
                        .background(active ? PlugTokens.Color.brandGreen : .clear, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlugPressStyle())
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(PlugTokens.Space.s1)
        .background(PlugTokens.Color.sunk, in: RoundedRectangle(cornerRadius: PlugShape.control + PlugTokens.Space.s1, style: .continuous))
        .sensoryFeedback(.selection, trigger: scope)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Request history")
    }

    private func select(_ next: BookingScope) {
        guard next != scope else { return }
        generation = UUID()
        bookings = nil
        nextCursor = nil
        pageFailed = false
        loading = false
        loadFailed = false
        recent.reset()
        scope = next
    }

    /// Home shows its ask box once nothing finished is held there. A running ask or an unsent draft stays.
    private func askAgain(_ words: String) {
        model.askAgain(words)
        goToAsk()
    }

    /// Closing a sheet that can change its record reads both lists again.
    private var canLoad: Bool { visible && enabled && selectedAsk == nil && selected?.opensInDetail != true }

    /// The running ask leads the page, so its words take the one large size.
    private var showsCurrent: Bool { enabled && scope == .active && !signedOut && model.hasAsk }

    private var canStartAnother: Bool {
        guard !loading, !loadFailed, let current = model.request else { return false }
        return bookings?.contains { $0.id == current.requestId && $0.request.reservation == current.reservation } == true
    }

    @ViewBuilder private var bookingList: some View {
        let other = (bookings ?? []).filter { scope != .active || $0.id != model.request?.requestId }
        if signedOut {
            PlugNotice(
                title: "Session ended",
                message: "Sign in again to see your bookings and asks.",
                tone: .alert
            )
        } else if loadFailed {
            PlugNotice(
                message: (bookings ?? []).isEmpty ? "We couldn’t check your bookings right now." : "These bookings may be out of date.",
                tone: .alert,
                actionTitle: "Check bookings again",
                actionDisabled: loading
            ) {
                Task { await reload() }
            }
        } else if bookings == nil {
            ProgressView("Checking bookings…")
                .plugText(.bodySmall)
                .foregroundStyle(PlugTokens.Color.ink600)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, PlugTokens.Space.s2)
        }
        if scope != .active {
            if bookings?.isEmpty == true && !loadFailed && recent.isEmpty {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    SymbolTile(name: scope == .past ? "clock.arrow.circlepath" : "xmark.circle", size: 52)
                    Text(scope == .past ? "No past bookings yet" : "No canceled bookings")
                        .plugText(.title)
                    caption(scope == .past
                            ? "Completed and expired bookings will show up here."
                            : "Any request you cancel will stay listed here for reference.")
                }
                .plugCard()
            }
            ForEach(other) { booking in bookingRow(booking) }
        } else if !other.isEmpty {
            let confirmed = other.filter { $0.request.status == .confirmed }
            let pending = other.filter { $0.request.status != .confirmed }
            if !confirmed.isEmpty && !pending.isEmpty {
                Text("Upcoming").plugText(.title2).accessibilityAddTraits(.isHeader)
                ForEach(confirmed) { booking in bookingRow(booking) }
                Text("Waiting for confirmation").plugText(.title2).accessibilityAddTraits(.isHeader)
                ForEach(pending) { booking in bookingRow(booking) }
            } else {
                Text(confirmed.isEmpty ? "Waiting for confirmation" : "Upcoming").plugText(.title2).accessibilityAddTraits(.isHeader)
                ForEach(other) { booking in bookingRow(booking) }
            }
        }
        if nextCursor != nil && !loadFailed && !signedOut {
            if pageFailed {
                Text("We couldn’t load more bookings. Your earlier results are still here.")
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(loading ? "Loading…" : (pageFailed ? "Try loading more again" : "Load more bookings")) {
                Task { await loadBookings(append: true) }
            }
            .buttonStyle(PlugButtonStyle(kind: .outline))
            .accessibilityIdentifier("bookings-load-more")
            .disabled(loading)
        }
    }

    /// Searches that did not become a booking. The current ask keeps its own card above.
    @ViewBuilder private var recentAsks: some View {
        let rows = (recent.items ?? []).filter { scope != .active || $0.askId != model.askId }
        if recent.failed {
            PlugNotice(
                message: rows.isEmpty ? "We couldn’t check your recent asks right now." : "These asks may be out of date.",
                tone: .alert,
                actionTitle: "Check recent asks again",
                actionDisabled: recent.loading
            ) {
                Task { await loadAsks() }
            }
        } else if recent.items == nil && (bookings != nil || loadFailed) {
            ProgressView("Checking recent asks…")
                .plugText(.bodySmall)
                .foregroundStyle(PlugTokens.Color.ink600)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, PlugTokens.Space.s2)
        }
        if !rows.isEmpty {
            Text("Recent asks").plugText(.title2).accessibilityAddTraits(.isHeader)
            ForEach(rows) { ask in askRow(ask) }
        }
        if recent.nextCursor != nil && !recent.failed {
            if recent.pageFailed {
                Text("We couldn’t load more asks. Your earlier results are still here.")
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(recent.loading ? "Loading…" : (recent.pageFailed ? "Try loading more again" : "Load more asks")) {
                Task { await loadAsks(append: true) }
            }
            .buttonStyle(PlugButtonStyle(kind: .outline))
            .accessibilityIdentifier("asks-load-more")
            .disabled(recent.loading)
        }
    }

    private func askRow(_ ask: AskSummary) -> some View {
        Button { selectedAsk = ask } label: {
            HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    Text(ask.state.title)
                        .plugText(.label).fontWeight(.semibold)
                        .foregroundStyle(PlugTokens.Color.brandGreen)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(ask.text)
                        .plugText(.title3)
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Asked \(ask.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: PlugTokens.Space.s2)
                Image(systemName: "chevron.right")
                    .font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .plugCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .accessibilityHint("View ask")
        .accessibilityIdentifier("activity-ask")
    }

    private func statusLabel(_ booking: CustomerBooking) -> Label<Text, Image> {
        switch booking.request.status {
        case .confirmed where booking.isNotVerified(in: scope): return Label("Not verified", systemImage: "clock")
        case .confirmed: return Label("Confirmed", systemImage: "checkmark.circle")
        case .completed: return Label("Completed", systemImage: "checkmark.circle")
        case .expired: return Label("Expired without confirmation", systemImage: "clock")
        case .canceled: return Label("Canceled", systemImage: "xmark.circle")
        default: return Label("Waiting for confirmation", systemImage: "clock")
        }
    }

    private func bookingReceipt(_ booking: CustomerBooking) -> some View {
        NavigationStack {
            List {
                Section {
                    statusLabel(booking)
                        .plugText(.bodySmall).fontWeight(.semibold)
                        .foregroundStyle(booking.request.status == .completed || booking.request.status == .confirmed
                                         ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                    Text(booking.offer.businessName).plugText(.title3).foregroundStyle(PlugTokens.Color.ink900)
                    Text(booking.offer.serviceName).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                }
                .listRowBackground(PlugTokens.Color.card)
                .listRowSeparatorTint(PlugTokens.Color.rule200)
                Section("Original offer") {
                    LabeledContent("Price", value: booking.offer.price)
                    LabeledContent("Scheduled", value: booking.offer.availableAt.formatted(date: .abbreviated, time: .shortened))
                    if let ref = booking.request.reservation?.bookingRef {
                        LabeledContent("Booking reference") {
                            Text(ref).monospaced()
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Booking reference")
                        .accessibilityValue(ref)
                        .accessibilityIdentifier("history-reference")
                    }
                }
                .listRowBackground(PlugTokens.Color.card)
                .listRowSeparatorTint(PlugTokens.Color.rule200)
                Button("Ask again") {
                    selected = nil
                    askAgain(booking.request.text)
                }
                .buttonStyle(FlowActionStyle(primary: true))
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("activity-ask-again")
            }
            .scrollContentBackground(.hidden)
            .background(PlugTokens.Color.paper)
            .navigationTitle("Booking details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Done", showsTitle: true) { selected = nil })
        }
        .tint(PlugTokens.Color.ink900)
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }

    private func bookingRow(_ booking: CustomerBooking) -> some View {
        Button { selected = booking } label: {
            HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    statusLabel(booking)
                        .plugText(.label).fontWeight(.semibold)
                        .foregroundStyle(booking.request.status == .canceled || booking.request.status == .expired || booking.isNotVerified(in: scope)
                                         ? PlugTokens.Color.ink600 : PlugTokens.Color.brandGreen)
                    Text(booking.offer.businessName)
                        .plugText(.title2)
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(booking.offer.serviceName + " · " + booking.offer.price)
                        .plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(booking.offer.availableAt.formatted(date: .abbreviated, time: .shortened))
                        .plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.ink600)
                }
                Spacer(minLength: PlugTokens.Space.s2)
                Image(systemName: "chevron.right")
                    .font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .plugCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .accessibilityHint("View booking")
        .accessibilityIdentifier("activity-booking")
    }

    private func reload() async {
        async let asks: Void = loadAsks()
        await loadBookings()
        await asks
        // Either read can be the one that learns the session ended; neither list may outlive it.
        if signedOut { recent.reset() }
    }

    private func loadAsks(append: Bool = false) async {
        guard enabled && visible else { return }
        await recent.load(service, scope: scope, append: append)
        guard recent.signedOut else { return }
        generation = UUID()
        loading = false
        bookings = nil
        nextCursor = nil
        selected = nil
        selectedAsk = nil
        signedOut = true
    }

    private func loadBookings(append: Bool = false) async {
        guard enabled && visible else { return }
        if append && (loading || nextCursor == nil) { return }
        let cursor = append ? nextCursor : nil
        pageFailed = false
        let token = UUID()
        generation = token
        loading = true
        defer { if generation == token { loading = false } }
        do {
            let result = try await service.bookings(scope: scope, after: cursor)
            guard generation == token, !Task.isCancelled else { return }
            if append {
                // New selections can replace older reservations between page reads.
                // Keep the more recent item when a request appears again.
                let current = bookings ?? []
                let known = Set(current.map(\.id))
                bookings = current + result.items.filter { !known.contains($0.id) }
            } else {
                bookings = result.items
            }
            nextCursor = result.nextCursor
            loadFailed = false
            signedOut = false
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            if (error as? APIError)?.code == "unauthenticated" {
                bookings = nil
                nextCursor = nil
                selected = nil
                signedOut = true
            } else if append && (error as? APIError)?.code != "validation_failed" {
                pageFailed = true
                return
            }
            loadFailed = true
        }
    }
}
