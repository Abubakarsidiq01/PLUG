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
                                    .toolbar { Button("Done") { scoutLink = nil } }
                            } else {
                                Text("Sign in to your Scout account to open this question.")
                                    .padding().toolbar { Button("Done") { scoutLink = nil } }
                            }
                        }
                    }
            default:
                WelcomeView(model: model, environment: environment)
                    // Reset while signed out, so every sign-in starts on Ask and nothing changes
                    // the tab after the person has started using the app.
                    .onAppear { selectedTab = "Ask" }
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
            if phase == .background, environment.requestsEnabled, provider?.accepting == true {
                localAlerts.scheduleBackgroundRefresh()
            }
        }
        .task {
            guard !hasRestored else { return }
            hasRestored = true
            await model.restore()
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
                    AskView(model: requestModel, provider: provider?.userId == session.account.userId ? provider : nil, service: requests) { provider = $0 }
                        .id(session.account.userId)
                } else {
                    foundationPage("Ask", detail: "Request intake is not enabled in this environment.")
                }
            }
            .plugTab("Ask")
            if environment.liveChecksEnabled {
                NavigationStack {
                    LiveChecksView(service: requests, location: scoutLocation)
                }
                .id("now-" + session.account.userId)
                .plugTab("Now")
            }
            if environment.requestsEnabled, let provider {
                InboxView(service: requests, profile: provider, onChange: { self.provider = $0 },
                          isSelected: selectedTab == "Inbox",
                          onVisible: { items in localAlerts.markSeen(items, for: session.account.userId) })
                    .id(session.account.userId)
                    .plugTab("Inbox")
            }
            ActivityView(model: requestModel, enabled: environment.requestsEnabled) { select("Ask") }
                .plugTab("Activity")
            ProfileView(model: model, session: session, environment: environment)
                .plugTab("Profile")
        }
        // One bar over every tab, so the selected key can travel between items.
        .overlay(alignment: .bottom) { navigationBar.ignoresSafeArea(.keyboard, edges: .bottom) }
        .tint(PlugColor.brand)
        .task(id: scenePhase == .active && (selectedTab == "Ask" || selectedTab == "Activity")) {
            let active = scenePhase == .active && (selectedTab == "Ask" || selectedTab == "Activity")
            requestModel.setActive(active)
            if active && requestModel.hasAsk { await requestModel.refresh() }
        }
        .task(id: session.account.userId) {
            provider = nil
            guard environment.requestsEnabled else { return }
            provider = try? await requests.providerProfile()
        }
    }

    private func select(_ tab: String) { selectedTab = tab }

    /// The active tab uses the filled symbol and brand color.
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
            .padding(.top, PlugTokens.Space.s1)
        }
        .background(PlugTokens.Color.paper.ignoresSafeArea(edges: .bottom))
    }

    private func navigationItem(_ title: String, symbol: String) -> some View {
        let selected = selectedTab == title
        let label = title == "Ask" ? "Home" : title
        return Button { select(title) } label: {
            VStack(spacing: 3) {
                Image(systemName: selected ? symbol + ".fill" : symbol)
                    .font(.system(size: tabGlyph, weight: selected ? .medium : .regular)).frame(height: tabGlyph + PlugTokens.Space.s1)
                Text(label).font(.system(size: PlugTokens.TypeSize.caption, weight: .medium))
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
                Text(detail)
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(PlugSpacing.large)
            }
            .navigationTitle(title)
        }
    }
}

enum PlugNavigationBar {
    /// Bar height (48 pt items, hairline, top padding) plus a gap.
    static let reserved: CGFloat = PlugTokens.Layout.tabReserve
}

private extension View {
    /// One page of the bottom navigation: no system tab bar, and a bottom margin on every scroll
    /// view in the tab (pushed pages included) so its last control can always scroll clear of the
    /// bar. A safe-area inset applied here did not reach scroll views inside the tab's navigation
    /// stack on iOS 26.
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

    init(service: RequestService, @ViewBuilder content: @escaping (RequestModel) -> Content) {
        _model = StateObject(wrappedValue: RequestModel(service: service))
        self.content = content
    }

    var body: some View { content(model) }
}

private struct ActivityView: View {
    @ObservedObject var model: RequestModel
    let enabled: Bool
    let goToAsk: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    PageTitle(title: "Your requests")
                    if !enabled {
                        caption("Requests are unavailable in this environment.")
                    } else if model.hasAsk {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                SymbolTile(name: model.placeQuestion.map { PlaceKind.resolve($0.placeName ?? $0.text).rawValue }
                                           ?? "briefcase.fill")
                                Text(model.statusTitle).font(.headline).foregroundStyle(PlugTokens.Color.brandGreen)
                            }
                            Text(model.askedText).plugText(.title2)
                            PlugDivider()
                            if let place = model.placeQuestion {
                                Label("\(place.progress.answered) replies from \(place.progress.notified) invited", systemImage: "bubble.left.and.bubble.right")
                            } else if let request = model.request {
                                Label("\(request.progress.replied) replies · \(model.offers.count) offers", systemImage: "tray.fill")
                            }
                            if model.isCached { caption("Showing the last update. Pull down to refresh.") }
                            if let error = model.errorMessage { Text(error).foregroundStyle(PlugTokens.Color.alert600) }
                            Button("View request") { model.openAnswer = true; goToAsk() }
                                .buttonStyle(FlowActionStyle(primary: true))
                        }.plugCard()
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            SymbolTile(name: "tray", size: 58)
                            Text("No current request").plugText(.title)
                            caption("Ask about a place or find a service. Track replies and offers here during this session.")
                            Button("Start a request", action: goToAsk).buttonStyle(FlowActionStyle(primary: true))
                        }.plugCard()
                    }
                    if enabled && !model.recent.isEmpty {
                        Text("Earlier this session").plugText(.title2)
                        ForEach(model.recent) { item in
                            HStack {
                                SymbolTile(name: item.symbol, size: 42)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).font(.headline)
                                    Text(item.status).font(.subheadline)
                                    Text(item.at, style: .time).font(.caption).foregroundStyle(PlugTokens.Color.ink600)
                                }
                                Spacer()
                                Button {
                                    withAnimation(reduceMotion ? nil : .snappy) { model.removeSummary(item.id) }
                                } label: {
                                    Image(systemName: "xmark").frame(width: 44, height: 44)
                                }.accessibilityLabel("Hide \(item.title) from this session")
                            }
                            .transition(.plugRemoval(reduceMotion: reduceMotion))
                        }
                    }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
            }
            .refreshable { if model.hasAsk { await model.refresh() } }
            .background(PlugTokens.Color.paper)
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

/// What the account is, and the way out of it. A guest is told plainly what a guest is and
/// offered the upgrade, because a limit nobody can see is a limit that feels like a bug.
struct ProfileView: View {
    @State private var showingSettings = false
    @ObservedObject var model: AuthenticationModel
    let session: Session
    let environment: AppEnvironment

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    PageTitle(title: "Profile")
                    AppearanceControl()
                    HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                        PlugMark(ink: PlugTokens.Color.paper)
                            .padding(PlugTokens.Space.s4 + 2)
                            .frame(width: PlugTokens.Layout.portrait, height: PlugTokens.Layout.portrait)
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
                        detailRow("Terms accepted", session.consent.acceptedVersion ?? "Not yet")
                        PlugDivider()
                    }
                    if session.account.isGuest {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                            Text("Make yourself at home")
                                .plugText(.title)
                            Text("Create an account to keep your guest requests. Signing in to an existing account switches "
                                 + "accounts; guest activity is not merged into that account.")
                                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Create account or sign in") { model.startOver() }
                                .buttonStyle(FlowActionStyle(primary: true))
                        }
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .plugCard(PlugTokens.Color.sunk)
                    }
                    Button("Settings and help") { showingSettings = true }
                        .buttonStyle(FlowActionStyle(primary: false))
                        .sheet(isPresented: $showingSettings) {
                            AccountSettings(userId: session.account.userId, matches: environment.requestsEnabled,
                                member: !session.account.isGuest, service: RequestService(client: APIClient(environment: environment),
                                    sessions: model.sessions, userId: session.account.userId))
                                .id(session.account.userId)
                        }
                    #if DEBUG
                    NavigationLink { HealthView(client: APIClient(environment: environment)) } label: {
                        HStack {
                            Label("Developer tools", systemImage: "wrench.and.screwdriver.fill")
                            Spacer(minLength: PlugTokens.Space.s2)
                            Image(systemName: "chevron.right").fontWeight(.medium)
                        }.plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                        .padding(.vertical, PlugTokens.Space.s3)
                        .overlay(alignment: .bottom) { PlugDivider() }
                    }.buttonStyle(PlugPressStyle())
                    #endif
                    Button("Sign out", role: .destructive) { Task { await model.signOut() } }
                        .buttonStyle(FlowActionStyle(destructive: true))
                        .accessibilityHint("Ends this session on PLUG's servers as well as on this device")
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
            }
            .background(PlugTokens.Color.paper)
            .toolbar(.hidden, for: .navigationBar)
        }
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
    let matches: Bool

    let member: Bool
    let service: RequestService

    init(userId: String, matches: Bool, member: Bool, service: RequestService) {
        self.member = member
        self.service = service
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
                } header: {
                    Text("Notifications")
                } footer: {
                    if matches {
                        Text("Mute affects local match alerts for this account on this iPhone. You can still review requests in Inbox.")
                    }
                }
                if matches && RequestService.safetyEnabled {
                    AccountControls(service: service)
                }
                if member {
                    Section("Security") {
                        NavigationLink("Active sessions") { ActiveSessionsView(service: service) }
                    }
                }
                Section("Privacy and support") {
                    Button("Privacy Policy") { document = .privacy }
                    Button("Terms of Service") { document = .terms }
                    Button("Help with PLUG") { document = .help }
                }
                Section("Account and data removal") {
                    Text("During private testing, contact the person who invited you to request deletion. Signing out keeps your account and server records.")
                }
            }
            .navigationTitle("Settings and help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $document) { LegalDocumentView(document: $0) }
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
        .tint(PlugTokens.Color.ink900)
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
            } else if let failure {
                Text(failure)
                Button("Check again") { Task { await refresh() } }
            } else if rows.isEmpty {
                Text("No active sessions found.")
            } else {
                ForEach(rows) { row in
                    Section {
                        Text(row.current ? "This session" : "Other session").font(.headline)
                        LabeledContent("Signed in", value: row.createdAt.formatted())
                        LabeledContent("Last used", value: row.lastUsedAt.formatted())
                        LabeledContent("Expires", value: row.expiresAt.formatted())
                        if !row.current {
                            Button("Sign out this session", role: .destructive) { pending = row }
                        }
                    }
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Active sessions")
        .task { await refresh() }
        .refreshable { await refresh() }
        .alert("Sign out this session?", isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), presenting: pending) { row in
            Button("Sign out", role: .destructive) { Task { await refresh(revoking: row) } }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("The session started on \(row.createdAt.formatted()) will lose access. You’ll stay signed in here.")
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
