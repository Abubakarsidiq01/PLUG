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
        KeychainStore().clearAfterReinstall()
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
        try? KeychainStore().delete(account: SessionStore.endedAccount)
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
    @State private var neighborPollEpoch = 0
    @State private var hasRestored = false
    @State private var provider: ProviderProfile?
    @State private var selectedTab = "Ask"
    @State private var openInboxMatchId: String?
    @State private var inboxWanted = false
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
                LocationScope { scoutLocation in
                    signedIn(session, scoutLocation: scoutLocation)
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
                }
                .id(session.account.userId)
            default:
                WelcomeView(model: model, environment: environment)
                    // Reset while signed out, so every sign-in starts on Ask and nothing changes
                    // the tab after the person has started using the app.
                    .onAppear {
                        selectedTab = "Ask"
                        if hasRestored { openInboxMatchId = nil; inboxWanted = false }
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
            notificationDelegate.onOpenInbox = { openInbox() }
            if environment.neighborsEnabled {
                notificationDelegate.onOpenNeighbors = { selectedTab = environment.liveChecksEnabled ? "Places" : "Ask" }
            }
            notificationDelegate.onOpenMatch = { matchId in
                openInboxMatchId = matchId
                openInbox()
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
            if phase == .active { Task { await model.sessions.revokeEndedSessions() } }
            if phase == .background, environment.requestsEnabled, provider != nil {
                localAlerts.scheduleBackgroundRefresh()
            }
        }
        .task {
            guard !hasRestored else { return }
            await model.restore()
            hasRestored = true
            if case .signedOut = model.state { openInboxMatchId = nil }
            await model.sessions.revokeEndedSessions()
        }
    }

    private func signedIn(_ session: Session, scoutLocation: RequestLocationModel) -> some View {
        let requests = RequestService(client: client, sessions: model.sessions, userId: session.account.userId)
        // The system tab bar is hidden from inside each tab, where SwiftUI applies it; hidden on the
        // TabView itself it stayed in the layout and kept taking taps at the bottom of every page.
        // Each tab reserves the custom bar's height, so nothing scrolls out of reach beneath it.
        return RequestScope(service: requests) { requestModel in
            tabs(session, requests: requests, requestModel: requestModel, scoutLocation: scoutLocation)
        }.id(session.account.userId)
    }

    private func tabs(_ session: Session, requests: RequestService, requestModel: RequestModel,
                      scoutLocation: RequestLocationModel) -> some View {
        TabView(selection: $selectedTab) {
            Group {
                if environment.requestsEnabled {
                    AskView(model: requestModel, provider: provider?.userId == session.account.userId ? provider : nil,
                            service: requests, isGuest: session.account.isGuest,
                            onSeeAllPlaces: { openPlaces(near: $0, scoutLocation: scoutLocation) }) { provider = $0 }
                        .id(session.account.userId)
                } else {
                    foundationPage("Ask", detail: "Requests aren’t available right now.")
                }
            }
            .plugTab("Ask")
            if environment.liveChecksEnabled {
                KnowBeforeSheet(location: scoutLocation, liveService: requests, hold: requestModel.placesHold) { question in
                    // The Ask screen sends it through its own ask(): location prompt and text errors included.
                    guard requestModel.sendFromPlaces(question) else { return false }
                    selectedTab = "Ask"
                    return true
                }
                .environment(\.bottomBarReserve, PlugNavigationBar.reserved)
                .id("now-" + session.account.userId)
                .plugTab("Places")
            }
            if environment.requestsEnabled, let provider {
                InboxView(service: requests, profile: provider, onChange: { self.provider = $0 },
                          isSelected: selectedTab == "Inbox",
                          onVisible: { items in localAlerts.markSeen(items, for: session.account.userId) },
                          openMatchId: $openInboxMatchId)
                    .id(session.account.userId)
                    .plugTab("Inbox")
            }
            ActivityView(model: requestModel, service: requests, isGuest: session.account.isGuest,
                         enabled: environment.requestsEnabled,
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
        .task(id: pollingPage) {
            requestModel.setActive(pollingPage != nil)
            // Places only says whether something is running, so a finished ask waits for Home.
            guard let page = pollingPage, page == "Places" ? requestModel.hasActiveAsk : requestModel.hasAsk else { return }
            // Its own task: a quick tab change must not cancel the read and show a connection error.
            Task { await requestModel.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NeighborAskAlerts.preferenceChanged)) { _ in neighborPollEpoch += 1 }
        .task(id: "\(environment.neighborsEnabled && scenePhase == .active && !session.account.isGuest)-\(neighborPollEpoch)") {
            guard environment.neighborsEnabled, scenePhase == .active, !session.account.isGuest else { return }
            await NeighborAskAlerts.shared.run(service: requests)
        }
        // Read again each time the app comes forward: a failed read keeps what is known, and never
        // means "no profile".
        .task(id: "\(session.account.userId)-\(scenePhase == .active)") {
            if provider?.userId != session.account.userId { provider = nil }
            guard environment.requestsEnabled, scenePhase == .active else { return }
            let profile: ProviderProfile?
            do { profile = try await requests.providerProfile() } catch { return }
            guard !Task.isCancelled else { return }
            provider = profile
            if profile != nil, inboxWanted || openInboxMatchId != nil {
                inboxWanted = false
                selectedTab = "Inbox"
            } else if profile == nil, selectedTab == "Inbox" {
                selectedTab = "Ask"
            }
        }
    }

    private func select(_ tab: String) { selectedTab = tab }

    /// The Inbox tab exists only once the provider profile has loaded; until then the tap waits for it.
    private func openInbox() {
        if provider == nil { inboxWanted = true } else { selectedTab = "Inbox" }
    }

    /// Which visible page keeps the ask up to date; nil in the background and on other tabs.
    private var pollingPage: String? {
        guard scenePhase == .active else { return nil }
        switch selectedTab {
        case "Ask", "Activity": return "Ask"
        case "Places": return "Places"
        default: return nil
        }
    }

    /// Opens Places on the area Home shows: a chosen address is copied; for a device area, Places
    /// takes its own fix unless it already has a fresh one. This link never raises a location prompt.
    private func openPlaces(near area: RequestLocationModel, scoutLocation: RequestLocationModel) {
        if let chosen = area.location {
            if area.fixedAt == nil, let label = area.label {
                scoutLocation.setResolvedLocation(label: label, latitude: chosen.latitude, longitude: chosen.longitude,
                                                  areaName: area.areaName)
            } else if !scoutLocation.followsDeviceLocation || scoutLocation.location == nil || scoutLocation.isStale() {
                scoutLocation.useDeviceLocation(prompting: false)
            }
        }
        select("Places")
    }

    /// The active tab uses the filled symbol, brand color, and a crisp 2pt top indicator.
    private var navigationBar: some View {
        VStack(spacing: 0) {
            PlugDivider()
            HStack(spacing: 0) {
                navigationItem("Ask", symbol: "house")
                if environment.liveChecksEnabled { navigationItem("Places", symbol: "mappin.circle") }
                navigationItem("Activity", symbol: "list.bullet.rectangle")
                if environment.requestsEnabled, provider != nil {
                    navigationItem("Inbox", symbol: "tray")
                }
                navigationItem("Profile", symbol: "person")
            }
            .padding(.horizontal, PlugTokens.Space.s2)
        }
        .background(PlugGlassFill(shape: Rectangle(), bar: true).ignoresSafeArea(edges: .bottom))
    }

    private func navigationItem(_ title: String, symbol: String) -> some View {
        let selected = selectedTab == title
        let label = title == "Ask" ? "Home" : title
        return Button { select(title) } label: {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(selected ? PlugTokens.Color.brandGreen : Color.clear)
                    .frame(height: PlugShape.focusRule)
                    .padding(.horizontal, PlugTokens.Space.s3)
                VStack(spacing: PlugTokens.Space.s1) {
                    Image(systemName: selected ? symbol + ".fill" : symbol)
                        .font(.system(size: tabGlyph, weight: selected ? .medium : .regular))
                        .frame(height: tabGlyph + PlugTokens.Space.s1)
                    Text(label)
                        .plugText(.bodySmall)
                        .fontWeight(selected ? .semibold : .medium)
                        // Five tabs share the width once a provider has an Inbox.
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(PlugTokens.Color.ink900)
                }
                .padding(.top, PlugTokens.Space.s2)
                .padding(.bottom, PlugTokens.Space.s1)
            }
            .frame(maxWidth: .infinity, minHeight: PlugTokens.Space.s12)
            // Words on glass are always ink.900; the green symbol and line mark the selected tab.
            .foregroundStyle(selected ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink900)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
        .accessibilityLabel(label)
        .accessibilityIdentifier(title == "Places" ? "navigation-now" : "navigation-" + title.lowercased())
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

private struct BottomBarReserveKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

extension EnvironmentValues {
    /// Space a control pinned to the bottom leaves for the navigation bar: the scroll margins in
    /// plugTab do not move pinned controls. Zero in sheets, which cover the bar. Set per page, not
    /// in plugTab, because a sheet inherits the environment of the tab that opens it.
    var bottomBarReserve: CGFloat {
        get { self[BottomBarReserveKey.self] }
        set { self[BottomBarReserveKey.self] = newValue }
    }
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

/// The Places and Scout search area. It lives only while one account is signed in, so the next
/// person never sees the last one's address or area.
private struct LocationScope<Content: View>: View {
    @StateObject private var location = RequestLocationModel()
    @ViewBuilder let content: (RequestLocationModel) -> Content

    var body: some View { content(location) }
}

/// One in-memory request per signed-in account, shared by Home and Activity.
struct RequestScope<Content: View>: View {
    @StateObject private var model: RequestModel
    let content: (RequestModel) -> Content

    init(service: RequestService, booking: CustomerBooking? = nil, ask: AskSummary? = nil,
         @ViewBuilder content: @escaping (RequestModel) -> Content) {
        _model = StateObject(wrappedValue: RequestModel(service: service, booking: booking, ask: ask))
        self.content = content
    }

    var body: some View { content(model) }
}
