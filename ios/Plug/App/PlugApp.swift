import SwiftUI
import GoogleSignIn
import UserNotifications

@main
struct PlugApp: App {
    @AppStorage("plug.appearance") private var appearance = PlugAppearance.system
    private let environment: AppEnvironment
    private let client: APIClient
    private let localAlerts = LocalMatchAlertCoordinator()
    private let notificationDelegate = LocalNotificationDelegate()
    @StateObject private var authentication: AuthenticationModel

    init() {
        let environment = AppEnvironment.configured
        let client = APIClient(environment: environment)
        let sessions = SessionStore(client: client)
        PlugApp.resetStoredSessionIfUITesting()
        self.environment = environment
        self.client = client
        if environment.requestsEnabled {
            localAlerts.registerBackgroundRefresh(client: client, sessions: sessions)
            UNUserNotificationCenter.current().delegate = notificationDelegate
        }
        _authentication = StateObject(wrappedValue: AuthenticationModel(client: client, sessions: sessions))
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: authentication, environment: environment, client: client,
                     localAlerts: localAlerts, notificationDelegate: notificationDelegate)
                .overlay { LaunchSplash() }
                .preferredColorScheme(appearance.scheme)
                .onOpenURL { GIDSignIn.sharedInstance.handle($0) }
        }
    }

    /// Lets the screenshot tests start from a signed-out app every time, instead of from
    /// whatever the previous run left in the Keychain. Debug-only and driven by a launch
    /// argument, so there is no path to it in a shipping build.
    private static func resetStoredSessionIfUITesting() {
        #if DEBUG
        guard CommandLine.arguments.contains("-plug-ui-test-reset") else { return }
        try? KeychainStore().delete(account: SessionStore.account)
        #endif
    }
}

/// The cold start: it begins where the static launch screen ends (the green and brass mark on cream)
/// and fades away quickly. It never takes a touch or VoiceOver focus, and it does not run for UI
/// tests or under Reduce Motion (the launch screen then simply gives way to the app).
private struct LaunchSplash: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showing = !ProcessInfo.processInfo.arguments.contains("-plug-ui-test-reset")
    @State private var faded = false
    /// The launch image's point size: plug-mark.svg has a 256-unit viewBox and no width.
    private static let markSize = PlugTokens.Layout.launchMark

    var body: some View {
        ZStack {
            if showing && !reduceMotion {
                PlugTokens.Color.paper
                PlugMark().frame(width: Self.markSize, height: Self.markSize)
            }
        }
        .opacity(faded ? 0 : 1)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            guard showing, !reduceMotion else { return }
            try? await Task.sleep(for: .seconds(PlugTokens.Motion.slow))
            withAnimation(.easeOut(duration: PlugTokens.Motion.reveal)) { faded = true }
            try? await Task.sleep(for: .seconds(PlugTokens.Motion.reveal))
            showing = false
        }
    }
}

/// Nothing in the app is reachable before the session question is answered. A signed-out
/// person sees the welcome screen; a signed-in one sees the product. Keeping that decision
/// in one place is what stops a screen from being reachable without a session later.
struct RootView: View {
    @State private var scoutLink: ScoutLink?
    @StateObject private var scoutLocation = RequestLocationModel()
    @State private var hasRestored = false
    @State private var provider: ProviderProfile?
    @State private var selectedTab = "Ask"
    @State private var openInboxMatchId: String?
    @Environment(\.scenePhase) private var scenePhase
    // Fixed like a system tab bar; its labels are capped and use the large-content viewer.
    private var tabGlyph: CGFloat { PlugTokens.Layout.tabIcon - 2 }
    @ObservedObject var model: AuthenticationModel
    let environment: AppEnvironment
    let client: APIClient
    let localAlerts: LocalMatchAlertCoordinator
    let notificationDelegate: LocalNotificationDelegate

    var body: some View {
        Group {
            switch model.state {
            case .signedIn(let session):
                signedIn(session)
                    .sheet(item: $scoutLink) { link in
                        NavigationStack {
                            if !session.account.isGuest {
                                ScoutView(service: RequestService(client: client, sessions: model.sessions,
                                                                  userId: session.account.userId),
                                          location: scoutLocation, requestedTask: link.id)
                                    .id(session.account.userId)
                                    .modifier(FlatToolbarButton(label: "Close", showsTitle: true) { scoutLink = nil })
                            } else {
                                PlugEmptyState(title: "Sign in to open this question.")
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .padding(PlugTokens.Space.s6)
                                    .background(PlugTokens.Color.paper)
                                    .modifier(FlatToolbarButton(label: "Close", showsTitle: true) { scoutLink = nil })
                            }
                        }
                    }
            default:
                WelcomeView(model: model, environment: environment)
                    // Reset while signed out, so every sign-in starts on Ask and nothing changes
                    // the tab after the person has started using the app.
                    .onAppear {
                        selectedTab = "Ask"
                        if hasRestored { openInboxMatchId = nil }
                    }
            }
        }
        .tint(PlugColor.brand)
        .onAppear {
            if environment.liveChecksEnabled {
                notificationDelegate.onOpenScout = { link in
                    selectedTab = "Ask"
                    scoutLink = link
                }
            }
            notificationDelegate.onOpenInbox = { selectedTab = "Inbox" }
            notificationDelegate.onOpenMatch = { matchId in
                openInboxMatchId = matchId
                selectedTab = "Inbox"
            }
        }
        .onChange(of: provider) { _, updated in
            guard environment.requestsEnabled, let updated, updated.accepting else { return }
            if case .signedIn(let session) = model.state,
               !ProcessInfo.processInfo.arguments.contains("-plug-ui-test-reset") {
                Task { await localAlerts.requestAuthorizationIfNeeded(for: session.account.userId) }
            }
            localAlerts.scheduleBackgroundRefresh()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, environment.requestsEnabled, provider != nil {
                localAlerts.scheduleBackgroundRefresh()
            }
        }
        .task {
            guard !hasRestored else { return }
            await model.restore()
            hasRestored = true
            if case .signedOut = model.state { openInboxMatchId = nil }
        }
    }

    private func signedIn(_ session: Session) -> some View {
        let requests = RequestService(client: client, sessions: model.sessions, userId: session.account.userId)
        // The system tab bar is hidden from inside each tab, where SwiftUI applies it; hidden on the
        // TabView itself it stayed in the layout and kept taking taps at the bottom of every page.
        // Each tab reserves the custom bar's height, so nothing scrolls out of reach beneath it.
        return RequestScope(service: requests) { requestModel in
            tabs(session, requests: requests, requestModel: requestModel)
        }.id(session.account.userId)
    }

    private func tabs(_ session: Session, requests: RequestService, requestModel: RequestModel) -> some View {
        TabView(selection: $selectedTab) {
            Group {
                if environment.requestsEnabled {
                    AskView(model: requestModel, provider: provider?.userId == session.account.userId ? provider : nil,
                            service: requests, isGuest: session.account.isGuest) { provider = $0 }
                        .id(session.account.userId)
                } else {
                    foundationPage("Ask", detail: "Requests aren’t available right now.")
                }
            }
            .plugTab("Ask")
            if environment.liveChecksEnabled {
                KnowBeforeSheet(location: scoutLocation, liveService: requests) { question in
                    // The Ask screen sends it through its own ask(): location prompt and text errors included.
                    requestModel.text = question
                    requestModel.pendingSubmit = true
                    selectedTab = "Ask"
                }
                .id("now-" + session.account.userId)
                .plugTab("Now")
            }
            if environment.requestsEnabled, let provider {
                InboxView(service: requests, profile: provider, onChange: { self.provider = $0 },
                          isSelected: selectedTab == "Inbox",
                          onVisible: { items in localAlerts.markSeen(items, for: session.account.userId) },
                          openMatchId: $openInboxMatchId)
                    .id(session.account.userId)
                    .plugTab("Inbox")
            }
            ActivityView(model: requestModel, service: requests, enabled: environment.requestsEnabled,
                         visible: selectedTab == "Activity" && scenePhase == .active) { select("Ask") }
                .plugTab("Activity")
            ProfileView(model: model, session: session, environment: environment, client: client,
                        hasActiveAsk: requestModel.hasActiveAsk,
                        provider: provider?.userId == session.account.userId ? provider : nil,
                        onProviderChange: { provider = $0 })
                .plugTab("Profile")
        }
        // One bar over every tab, so the selected key can travel between items.
        .overlay(alignment: .bottom) { navigationBar.ignoresSafeArea(.keyboard, edges: .bottom) }
        .sensoryFeedback(.selection, trigger: selectedTab)
        .tint(PlugColor.brand)
        .task(id: scenePhase == .active && (selectedTab == "Ask" || selectedTab == "Activity")) {
            let active = scenePhase == .active && (selectedTab == "Ask" || selectedTab == "Activity")
            requestModel.setActive(active)
            if active && requestModel.hasAsk { await requestModel.refresh() }
        }
        .task(id: session.account.userId) {
            provider = nil
            guard environment.requestsEnabled else { return }
            let profile = try? await requests.providerProfile()
            guard !Task.isCancelled else { return }
            provider = profile
            if openInboxMatchId != nil, profile != nil { selectedTab = "Inbox" }
        }
    }

    private func select(_ tab: String) { selectedTab = tab }

    /// The active tab uses the filled symbol, brand color, and a crisp 2pt top indicator.
    private var navigationBar: some View {
        VStack(spacing: 0) {
            PlugDivider()
            HStack(spacing: 0) {
                navigationItem("Ask", symbol: "house")
                if environment.liveChecksEnabled { navigationItem("Now", symbol: "mappin.circle") }
                navigationItem("Activity", symbol: "list.bullet.rectangle")
                if environment.requestsEnabled, provider != nil {
                    navigationItem("Inbox", symbol: "tray")
                }
                navigationItem("Profile", symbol: "person")
            }
            .padding(.horizontal, PlugTokens.Space.s2)
        }
        .background(PlugTokens.Color.card.ignoresSafeArea(edges: .bottom))
    }

    private func navigationItem(_ title: String, symbol: String) -> some View {
        let selected = selectedTab == title
        // The tab tag and the navigation-now identifier stay "Now"; people read "Places".
        let label = title == "Ask" ? "Home" : title == "Now" ? "Places" : title
        return Button { select(title) } label: {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(selected ? PlugTokens.Color.brandGreen : Color.clear)
                    .frame(height: 2)
                    .padding(.horizontal, PlugTokens.Space.s3)
                VStack(spacing: 3) {
                    Image(systemName: selected ? symbol + ".fill" : symbol)
                        .font(.system(size: tabGlyph, weight: selected ? .medium : .regular))
                        .frame(height: tabGlyph + PlugTokens.Space.s1)
                    Text(label)
                        .font(.system(size: PlugTokens.TypeSize.caption, weight: selected ? .semibold : .medium))
                }
                .padding(.top, PlugTokens.Space.s1 + 2)
                .padding(.bottom, PlugTokens.Space.s1)
            }
            .frame(maxWidth: .infinity, minHeight: PlugShape.buttonHeight - 4)
            // ink.400 is under 4.5:1 on cream, so unselected labels use ink.600.
            .foregroundStyle(selected ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
        .accessibilityLabel(label)
        .accessibilityIdentifier("navigation-" + title.lowercased())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func foundationPage(_ title: String, detail: String) -> some View {
        NavigationStack {
            ScrollView {
                PlugEmptyState(title: title, message: detail)
                    .padding(PlugSpacing.large)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle(title)
        }
    }
}

enum PlugNavigationBar {
    /// Bar height (48 pt items, hairline, top padding) plus a gap. The token alone left the last
    /// control of a long page under the taller bar, so it carries one more step of space.
    static let reserved: CGFloat = PlugTokens.Layout.tabReserve + PlugTokens.Space.s6
}

private extension View {
    /// One page of the bottom navigation: no system tab bar, and a bottom margin on every scroll
    /// view in the tab (pushed pages included) so its last control can always scroll clear of the
    /// bar. A safe-area inset on the TabView does not reach scroll views inside the tab's
    /// navigation stack on iOS 26 (checked: scroll views stay full height under the bar).
    func plugTab(_ name: String) -> some View {
        toolbar(.hidden, for: .tabBar)
            .contentMargins(.bottom, PlugNavigationBar.reserved, for: .scrollContent)
            .contentMargins(.bottom, PlugNavigationBar.reserved, for: .scrollIndicators)
            .tag(name)
    }
}

/// A serif page title.
struct PageTitle: View {
    let title: String
    var body: some View {
        Text(title).plugText(.hero).accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One in-memory request per signed-in account, shared by Home and Activity.
private struct RequestScope<Content: View>: View {
    @StateObject private var model: RequestModel
    let content: (RequestModel) -> Content

    init(service: RequestService, booking: CustomerBooking? = nil, @ViewBuilder content: @escaping (RequestModel) -> Content) {
        _model = StateObject(wrappedValue: RequestModel(service: service, booking: booking))
        self.content = content
    }

    var body: some View { content(model) }
}

private struct ActivityView: View {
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
                    if enabled && scope == .active && !signedOut && !model.recent.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                                Text("Earlier this session").plugText(.title2).accessibilityAddTraits(.isHeader)
                                caption("Closed items from this session only.")
                            }
                            .padding(.bottom, PlugTokens.Space.s3)
                            PlugDivider()
                            ForEach(model.recent) { item in
                                HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                                    SymbolTile(name: item.symbol, size: 40)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).plugText(.title3)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(item.status).plugText(.bodySmall)
                                            .foregroundStyle(PlugTokens.Color.ink600)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(item.at, style: .time).plugText(.caption)
                                            .foregroundStyle(PlugTokens.Color.ink600)
                                    }
                                    Spacer(minLength: PlugTokens.Space.s2)
                                    Button {
                                        withAnimation(reduceMotion ? nil : .snappy) { model.removeSummary(item.id) }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                                            .foregroundStyle(PlugTokens.Color.ink600)
                                            .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Hide \(item.title) from this session")
                                }
                                .padding(.vertical, PlugTokens.Space.s3)
                                .transition(.plugRemoval(reduceMotion: reduceMotion))
                                PlugDivider()
                            }
                        }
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

/// What the account is, and the way out of it. A guest is told plainly what a guest is and
/// offered the upgrade, because a limit nobody can see is a limit that feels like a bug.
struct ProfileView: View {
    @State private var showingSettings = false
    @State private var showingProvider = false
    @State private var confirmingGuestSwitch = false
    @StateObject private var providerLocation = RequestLocationModel()
    @ObservedObject var model: AuthenticationModel
    let session: Session
    let environment: AppEnvironment
    let client: APIClient
    var hasActiveAsk: Bool = false
    var provider: ProviderProfile? = nil
    var onProviderChange: (ProviderProfile) -> Void = { _ in }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    PageTitle(title: "Profile")
                    HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                        PlugMark(ink: PlugTokens.Color.paper)
                            .padding(PlugTokens.Space.s3)
                            .frame(width: PlugTokens.Layout.portraitMedium, height: PlugTokens.Layout.portraitMedium)
                            .background(PlugTokens.Color.brandGreen, in: Circle())
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                            Text("Your corner of PLUG")
                                .plugText(.title).foregroundStyle(PlugTokens.Color.ink900)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(session.account.isGuest ? "Exploring as a guest" : "Signed in")
                                .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        }
                    }
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        Text("Account").plugText(.title2).padding(.bottom, PlugTokens.Space.s1)
                        PlugDivider()
                        detailRow("Signed in with", description(of: session.account.type))
                        PlugDivider()
                    }
                    AppearanceControl()
                    if environment.requestsEnabled {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                            HStack(spacing: PlugTokens.Space.s3) {
                                SymbolTile(name: "briefcase.fill", size: 48)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(provider == nil ? "Offer a service" : "Your services")
                                        .plugText(.title3)
                                        .foregroundStyle(PlugTokens.Color.ink900)
                                    Text(provider == nil
                                         ? "Share your skills, hours, and service area."
                                         : "Update your skills, hours, and availability.")
                                        .plugText(.bodySmall)
                                        .foregroundStyle(PlugTokens.Color.ink600)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Button(provider == nil ? "Get started" : "Manage your services") {
                                showingProvider = true
                            }
                            .buttonStyle(FlowActionStyle(primary: false))
                            .accessibilityIdentifier("profile-provider-action")
                        }
                        .plugCard()
                    }
                    if session.account.isGuest {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                            Text("Make yourself at home")
                                .plugText(.title)
                            Text("Save your requests. Sign in so you don’t lose them.")
                                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Guest activity is not merged into an existing account.")
                                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Create account or sign in") {
                                if hasActiveAsk {
                                    confirmingGuestSwitch = true
                                } else {
                                    model.startOver()
                                }
                            }
                            .buttonStyle(FlowActionStyle(primary: true))
                            .alert("Switch accounts?", isPresented: $confirmingGuestSwitch) {
                                Button("Continue") { model.startOver() }
                                Button("Stay in guest account", role: .cancel) {}
                            } message: {
                                Text("Signing into an existing account switches identities without merging your guest request or booking history.")
                            }
                        }
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .plugCard(PlugTokens.Color.sunk)
                    }
                    VStack(spacing: 0) {
                        PlugDivider()
                        detailRow("Terms accepted", formattedConsentDate(session.consent.acceptedVersion))
                        PlugDivider()
                        Button { showingSettings = true } label: {
                            HStack(spacing: PlugTokens.Space.s3) {
                                Image(systemName: "gearshape")
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .frame(width: PlugTokens.Layout.icon)
                                    .accessibilityHidden(true)
                                Text("Settings and help")
                                    .plugText(.body)
                                    .foregroundStyle(PlugTokens.Color.ink900)
                                Spacer(minLength: PlugTokens.Space.s2)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, PlugTokens.Space.s3)
                            .frame(minHeight: PlugTokens.minTouchTarget)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) { PlugDivider() }
                        }
                        .buttonStyle(PlugPressStyle())
                        .sheet(isPresented: $showingSettings) {
                            AccountSettings(userId: session.account.userId, matches: environment.requestsEnabled,
                                            member: !session.account.isGuest,
                                            service: RequestService(client: client, sessions: model.sessions,
                                                                    userId: session.account.userId),
                                            authModel: model)
                                .id(session.account.userId)
                        }
                        #if DEBUG
                        NavigationLink { HealthView(client: client) } label: {
                            HStack(spacing: PlugTokens.Space.s3) {
                                Image(systemName: "wrench.and.screwdriver.fill")
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .frame(width: PlugTokens.Layout.icon)
                                    .accessibilityHidden(true)
                                Text("Developer tools")
                                    .plugText(.body)
                                    .foregroundStyle(PlugTokens.Color.ink900)
                                Spacer(minLength: PlugTokens.Space.s2)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, PlugTokens.Space.s3)
                            .frame(minHeight: PlugTokens.minTouchTarget)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) { PlugDivider() }
                        }
                        .buttonStyle(PlugPressStyle())
                        #endif
                    }
                    Button("Sign out", role: .destructive) { Task { await model.signOut() } }
                        .buttonStyle(FlowActionStyle(destructive: true))
                        .padding(.top, PlugTokens.Space.s4)
                        .accessibilityHint("Ends this session on PLUG’s servers as well as on this device")
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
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
            .sheet(isPresented: $showingProvider) {
                ProviderOnboardingView(
                    service: RequestService(client: client, sessions: model.sessions, userId: session.account.userId),
                    location: providerLocation,
                    current: provider,
                    isGuest: session.account.isGuest
                ) { updated in
                    showingProvider = false
                    onProviderChange(updated)
                }
            }
        }
    }

    private func formattedConsentDate(_ raw: String?) -> String {
        guard let raw else { return "Not yet" }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone.current
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: raw) else { return raw }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    /// A label and its value, side by side while that fits and stacked when it does not, so
    /// the value is never clipped at the largest Dynamic Type size.
    private func detailRow(_ label: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            // Both sides keep their full width here, so a row that does not fit stacks instead of
            // truncating.
            HStack(alignment: .firstTextBaseline) {
                Text(label).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: PlugTokens.Space.s2)
                Text(value).plugText(.body).fontWeight(.medium).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: PlugSpacing.small / 2) {
                Text(label).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                Text(value).plugText(.title3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
        .padding(.vertical, PlugTokens.Space.s2)
    }

    private func description(of type: Account.AccountType) -> String {
        switch type {
        case .apple: return "Apple"
        case .google: return "Google"
        case .phone: return "Phone number"
        case .guest: return "Guest"
        }
    }
}

private struct AccountSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @AppStorage private var muted: Bool
    @State private var document: LegalDocument?
    @State private var permission = "Checking…"
    @State private var confirmingDelete = false
    @State private var deleting = false
    @State private var deleteError: String?
    let matches: Bool

    let member: Bool
    let service: RequestService
    let authModel: AuthenticationModel

    init(userId: String, matches: Bool, member: Bool, service: RequestService, authModel: AuthenticationModel) {
        self.member = member
        self.service = service
        self.authModel = authModel
        _muted = AppStorage(wrappedValue: false, LocalMatchAlertCoordinator.muteKey(for: userId))
        self.matches = matches
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if matches {
                        Toggle("Mute nearby request alerts", isOn: $muted)
                            .accessibilityIdentifier("mute-matches")
                    }
                    LabeledContent("iOS notifications", value: permission)
                    Button("Open iPhone settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                } header: {
                    Text("Notifications")
                } footer: {
                    if matches {
                        Text("Muting turns off local match alerts for this account on this iPhone. You can still check Inbox anytime.")
                            .foregroundStyle(PlugTokens.Color.ink600)
                    }
                }
                .listRowBackground(PlugTokens.Color.card)
                .listRowSeparatorTint(PlugTokens.Color.rule200)
                if matches && RequestService.safetyEnabled {
                    AccountControls(service: service)
                        .listRowBackground(PlugTokens.Color.card)
                        .listRowSeparatorTint(PlugTokens.Color.rule200)
                }
                if member {
                    Section("Security") {
                        NavigationLink("Active sessions") { ActiveSessionsView(service: service) }
                    }
                    .listRowBackground(PlugTokens.Color.card)
                    .listRowSeparatorTint(PlugTokens.Color.rule200)
                }
                Section("Privacy and support") {
                    Button("Privacy Policy") { document = .privacy }
                        .foregroundStyle(PlugTokens.Color.ink900)
                    Button("Terms of Service") { document = .terms }
                        .foregroundStyle(PlugTokens.Color.ink900)
                    Button("Help with PLUG") { document = .help }
                        .foregroundStyle(PlugTokens.Color.ink900)
                }
                .listRowBackground(PlugTokens.Color.card)
                .listRowSeparatorTint(PlugTokens.Color.rule200)
                Section("Account and data removal") {
                    if member {
                        Text("Permanently deletes your PLUG account and personal records from our servers. This can’t be undone.")
                            .plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                        if let deleteError {
                            Text(deleteError)
                                .plugText(.bodySmall)
                                .foregroundStyle(PlugTokens.Color.alert600)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button(deleting ? "Deleting account…" : "Delete account", role: .destructive) {
                            confirmingDelete = true
                        }
                        .disabled(deleting)
                        .accessibilityIdentifier("delete-account")
                    } else {
                        Text("Guest sessions stay only on this device. Signing out removes it from this iPhone.")
                            .plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .listRowBackground(PlugTokens.Color.card)
                .listRowSeparatorTint(PlugTokens.Color.rule200)
            }
            .scrollContentBackground(.hidden)
            .background(PlugTokens.Color.paper)
            .navigationTitle("Settings and help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(deleting) } }
            .interactiveDismissDisabled(deleting)
            .sheet(item: $document) { LegalDocumentView(document: $0) }
            .alert("Delete account permanently?", isPresented: $confirmingDelete) {
                Button("Delete account", role: .destructive) {
                    Task {
                        deleting = true
                        deleteError = nil
                        do {
                            try await authModel.deleteAccount()
                            dismiss()
                        } catch {
                            deleting = false
                            deleteError = (error as? APIError)?.message ?? "Couldn’t delete your account. Please try again."
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your account, profile, and personal history will be permanently deleted and you’ll be signed out.")
            }
            .task(id: phase) {
                guard phase == .active else { return }
                switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
                case .authorized: permission = "Allowed"
                case .denied: permission = "Off"
                case .notDetermined: permission = "Not requested"
                case .provisional: permission = "Quiet delivery"
                case .ephemeral: permission = "Temporary"
                @unknown default: permission = "Unknown"
                }
            }
        }
        .tint(PlugTokens.Color.brandGreen)
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }
}

private struct ActiveSessionsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let service: RequestService
    @State private var rows: [AccountSession] = []
    @State private var pending: AccountSession?
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        List {
            if busy && rows.isEmpty {
                ProgressView("Checking sessions…")
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .listRowBackground(PlugTokens.Color.card)
            } else if let failure {
                Section {
                    Text(failure)
                        .plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.alert600)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Check again") { Task { await refresh() } }
                        .foregroundStyle(PlugTokens.Color.brandGreen)
                }
                .listRowBackground(PlugTokens.Color.card)
                .listRowSeparatorTint(PlugTokens.Color.rule200)
            } else if rows.isEmpty {
                Text("No active sessions found.")
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .listRowBackground(PlugTokens.Color.card)
            } else {
                ForEach(rows) { row in
                    Section {
                        Text(row.current ? "This session" : "Other session")
                            .plugText(.title3)
                            .foregroundStyle(row.current ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink900)
                        LabeledContent("Signed in", value: row.createdAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Last used", value: row.lastUsedAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Expires", value: row.expiresAt.formatted(date: .abbreviated, time: .shortened))
                        if !row.current {
                            Button("Sign out this session", role: .destructive) { pending = row }
                                .frame(minHeight: PlugTokens.minTouchTarget - 8, alignment: .leading)
                        }
                    }
                    .listRowBackground(PlugTokens.Color.card)
                    .listRowSeparatorTint(PlugTokens.Color.rule200)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(PlugTokens.Color.paper)
        .disabled(busy)
        .navigationTitle("Active sessions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task { await refresh() }
        .refreshable { await refresh() }
        .alert("Sign out this session?", isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), presenting: pending) { row in
            Button("Sign out", role: .destructive) { Task { await refresh(revoking: row) } }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("The session started on \(row.createdAt.formatted(date: .abbreviated, time: .shortened)) will lose access. You’ll stay signed in here.")
        }
    }

    private func refresh(revoking row: AccountSession? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        if let row {
            do { try await service.revokeOtherSession(row) }
            catch {
                failure = "Couldn’t confirm sign-out. Check the session list before trying again."
                return
            }
        }
        do {
            let fresh = try await service.activeSessions()
            withAnimation(!reduceMotion && fresh.count < rows.count ? .snappy(duration: 0.28) : nil) {
                rows = fresh
            }
        }
        catch { failure = "Couldn’t load sessions. Check your connection or sign in again." }
    }
}
