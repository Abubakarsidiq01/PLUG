import SwiftUI

struct ActivityView: View {
    @ObservedObject var model: RequestModel
    let service: RequestService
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
    let goToAsk: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    PageTitle(title: "Your requests")
                    if !enabled {
                        PlugNotice(message: "Requests aren’t available right now.")
                    } else {
                        Picker("Booking history", selection: Binding(get: { scope }, set: { next in
                            guard next != scope else { return }
                            generation = UUID()
                            bookings = nil
                            nextCursor = nil
                            pageFailed = false
                            loading = false
                            loadFailed = false
                            scope = next
                        })) {
                            Text("Active").tag(BookingScope.active)
                            Text("Past").tag(BookingScope.past)
                            Text("Canceled").tag(BookingScope.canceled)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Booking history")
                        bookingList
                    }
                    if enabled && scope == .active && !signedOut && model.hasAsk {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                            HStack(spacing: PlugTokens.Space.s3) {
                                SymbolTile(name: model.placeQuestion.map { PlaceKind.resolve($0.placeName ?? $0.text).rawValue }
                                           ?? "briefcase.fill", size: 44)
                                Text(model.statusTitle)
                                    .plugText(.title3)
                                    .foregroundStyle(PlugTokens.Color.brandGreen)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(model.askedText)
                                .plugText(.title2)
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
                    } else if enabled && scope == .active && bookings?.isEmpty == true && !loadFailed {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                            SymbolTile(name: "tray", size: 52)
                            Text("No current request").plugText(.title)
                            caption("Ask about a place or find a service nearby. Replies and upcoming bookings will appear here.")
                            Button("Start a request", action: goToAsk)
                                .buttonStyle(FlowActionStyle(primary: true))
                                .padding(.top, PlugTokens.Space.s1)
                        }.plugCard()
                    }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
            }
            .refreshable {
                if model.hasAsk { await model.refresh() }
                await loadBookings()
            }
            .task(id: visible && enabled && (scope != .active || selected == nil) ? scope : nil) {
                if visible && enabled && (scope != .active || selected == nil) { await loadBookings() }
            }
            .sheet(item: $selected) { booking in
                if scope != .active {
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
            .background(PlugTokens.Color.paper)
            .overlay(alignment: .top) {
                GeometryReader { proxy in
                    PlugTokens.Color.paper
                        .frame(height: proxy.safeAreaInsets.top)
                        .offset(y: -proxy.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var canStartAnother: Bool {
        guard !loading, !loadFailed, let current = model.request else { return false }
        return bookings?.contains { $0.id == current.requestId && $0.request.reservation == current.reservation } == true
    }

    @ViewBuilder private var bookingList: some View {
        let other = (bookings ?? []).filter { scope != .active || $0.id != model.request?.requestId }
        if signedOut {
            PlugNotice(
                title: "Session ended",
                message: "Sign in again to see your bookings.",
                tone: .alert
            )
        } else if loadFailed {
            PlugNotice(
                message: (bookings ?? []).isEmpty ? "We couldn’t check your bookings right now." : "These bookings may be out of date.",
                tone: .alert,
                actionTitle: "Check bookings again",
                actionDisabled: loading
            ) {
                Task { await loadBookings() }
            }
        } else if bookings == nil {
            ProgressView("Checking bookings…")
                .plugText(.bodySmall)
                .foregroundStyle(PlugTokens.Color.ink600)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, PlugTokens.Space.s2)
        }
        if scope != .active {
            if bookings?.isEmpty == true && !loadFailed {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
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

    private func statusLabel(_ booking: CustomerBooking) -> Label<Text, Image> {
        switch booking.request.status {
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
            }
            .scrollContentBackground(.hidden)
            .background(PlugTokens.Color.paper)
            .navigationTitle("Booking details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { Button("Done") { selected = nil } }
        }
        .tint(PlugTokens.Color.ink900)
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }

    private func bookingRow(_ booking: CustomerBooking) -> some View {
        Button { selected = booking } label: {
            HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    statusLabel(booking)
                        .plugText(.label).fontWeight(.semibold)
                        .foregroundStyle(PlugTokens.Color.brandGreen)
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
