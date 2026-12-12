import SwiftUI
import GoogleSignIn
import UserNotifications

@main
struct PlugApp: App {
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
                .buttonStyle(PlugPressStyle())
                .overlay { LaunchSplash() }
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
            default:
                WelcomeView(model: model, environment: environment)
                    // Reset while signed out, so every sign-in starts on Ask and nothing changes
                    // the tab after the person has started using the app.
                    .onAppear { selectedTab = "Ask" }
            }
        }
        .tint(PlugColor.brand)
        // Every colour is a fixed palette value; the app is drawn light whatever the system says.
        .preferredColorScheme(.light)
        .onAppear {
            notificationDelegate.onOpenInbox = { selectedTab = "Inbox" }
        }
        .onChange(of: provider) { _, updated in
            guard environment.requestsEnabled, let updated, updated.accepting else { return }
            if !ProcessInfo.processInfo.arguments.contains("-plug-ui-test-reset") {
                Task { await localAlerts.requestAuthorizationIfNeeded() }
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
        return AccountRequests(service: requests) { requestModel in
            tabs(session, requests: requests, requestModel: requestModel)
        }
        .id(session.account.userId)
    }

    private func tabs(_ session: Session, requests: RequestService, requestModel: RequestModel) -> some View {
        TabView(selection: $selectedTab) {
            Group {
                if environment.requestsEnabled {
                    AskView(service: requests, model: requestModel) { provider = $0 }
                        .id(session.account.userId)
                } else {
                    foundationPage("Ask", detail: "Nearby requests are unavailable in this build.")
                }
            }
            .plugTab("Ask")
            if environment.requestsEnabled, let provider {
                InboxView(service: requests, profile: provider, onChange: { self.provider = $0 },
                          onLoaded: { inbox in localAlerts.markSeen(inbox.items, for: session.account.userId) })
                    .id(session.account.userId)
                    .plugTab("Inbox")
            }
            if environment.requestsEnabled {
                ActivityView(model: requestModel) { select("Ask") }
                    .plugTab("Activity")
            }
            ProfileView(model: model, session: session, environment: environment)
                .plugTab("Profile")
        }
        // One bar over every tab, so the selected key can travel between items.
        .overlay(alignment: .bottom) { navigationBar.ignoresSafeArea(.keyboard, edges: .bottom) }
        .tint(PlugColor.brand)
        .task(id: session.account.userId) {
            provider = nil
            guard environment.requestsEnabled else { return }
            provider = try? await requests.providerProfile()
        }
    }

    private func select(_ tab: String) { selectedTab = tab }

    /// The only bottom navigation: a cream bar with a top hairline across the full width, like
    /// the system tab bar. The selected tab is forest green under a short brass line; the others
    /// are the muted brown.
    private var navigationBar: some View {
        VStack(spacing: 0) {
            PlugDivider()
            HStack(spacing: 0) {
                navigationItem("Ask", symbol: "magnifyingglass")
                if environment.requestsEnabled { navigationItem("Activity", symbol: "list.bullet") }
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
        return Button { select(title) } label: {
            VStack(spacing: 3) {
                Image(systemName: selected ? symbol + (symbol == "magnifyingglass" || symbol == "list.bullet" ? "" : ".fill") : symbol)
                    .font(.system(size: tabGlyph, weight: selected ? .medium : .regular)).frame(height: tabGlyph + PlugTokens.Space.s1)
                Text(title).font(.system(size: PlugTokens.TypeSize.caption - 1, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: PlugShape.buttonHeight - 4)
            // ink.400 is under 4.5:1 on cream, so unselected labels use ink.600.
            .foregroundStyle(selected ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
            .overlay(alignment: .top) {
                PlugTokens.Color.brandBrass.frame(width: PlugTokens.Space.s6, height: 2)
                    .offset(y: -PlugTokens.Space.s1)
                    .opacity(selected ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: symbol) }
        .accessibilityLabel(title)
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

/// Share one in-memory snapshot across tabs. Changing accounts destroys the model.
private struct AccountRequests<Content: View>: View {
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
    let goToAsk: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var askAction: some View {
        Button("Go to Ask", systemImage: "arrow.right", action: goToAsk)
            .buttonStyle(PlugButtonStyle(kind: .primary))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PageTitle(title: "Activity")
                    if typeSize.isAccessibilitySize { askAction }
                    if model.hasAsk {
                        Text(model.request?.text ?? model.placeQuestion?.text ?? model.text)
                            .plugText(.title).fixedSize(horizontal: false, vertical: true)
                        if let error = model.errorMessage {
                            PlugNotice(message: error, tone: .alert)
                        }
                        if let updated = model.refreshedAt {
                            Label("Updated \(updated.formatted(date: .abbreviated, time: .shortened))",
                                  systemImage: "clock.arrow.circlepath").plugText(.bodySmall)
                        }
                        if let request = model.request {
                            summary(request)
                        } else if let place = model.placeQuestion {
                            switch place.status {
                            case .asking:
                                valueRow("People notified", String(place.progress.notified))
                                PlugDeadlineTag(until: place.expiresAt)
                            case .answered:
                                Label("Answer received", systemImage: "bubble.left")
                            case .unknown:
                                TruthBadge(label: .unknown)
                            }
                        } else {
                            Label("A detail is needed", systemImage: "questionmark.circle")
                        }
                    } else {
                        Label("No current ask", systemImage: "bubble.left").plugText(.title2)
                        Text("Ask about a place or find a service nearby.").plugText(.body)
                    }
                    if !typeSize.isAccessibilitySize { askAction }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.vertical, 16)
            }
            .background(PlugTokens.Color.paper)
            .toolbar(.hidden, for: .navigationBar)
            .task { if model.hasAsk { await model.refresh() } }
            .refreshable { if model.hasAsk { await model.refresh() } }
        }
    }

    @ViewBuilder private func summary(_ request: ServiceRequest) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch request.status {
            case .userSelected, .confirmed:
                if let booking = request.reservation {
                    if booking.status == .confirmed {
                        Label("Confirmed by the provider", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(PlugTokens.Color.brandGreen)
                        valueRow("Booking reference", booking.bookingRef)
                    } else {
                        Label("Waiting for confirmation", systemImage: "clock")
                        valueRow("Confirm by", booking.confirmBy.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let offer = model.offers.first(where: { $0.offerId == booking.offerId }) {
                        valueRow("Price", money(offer.priceCents, offer.currency))
                        valueRow("Starts", offer.availableAt.formatted(date: .abbreviated, time: .shortened), last: true)
                    }
                }
            case .draft: Label("A detail is needed", systemImage: "questionmark.circle")
            case .completed: Label("Completed", systemImage: "checkmark.circle")
            case .expired: Label("Expired", systemImage: "clock")
            case .canceled: Label("Canceled", systemImage: "xmark.circle")
            case .blocked: Label("Request unavailable", systemImage: "exclamationmark.circle")
            case .submitted, .routed, .awaitingResponses, .ranked:
                valueRow("Contacted", String(request.progress.contacted))
                valueRow("Replies", String(request.progress.replied))
                valueRow("Offers", String(request.progress.offersReady), last: true)
                PlugDeadlineTag(until: request.expiresAt)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-summary")
    }
}

/// What the account is, and the way out of it. A guest is told plainly what a guest is and
/// offered the upgrade, because a limit nobody can see is a limit that feels like a bug.
struct ProfileView: View {
    @State private var signingOut = false
    @ObservedObject var model: AuthenticationModel
    let session: Session
    let environment: AppEnvironment

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    PageTitle(title: "Profile")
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
                            Text("Keep your guest requests")
                                .plugText(.title)
                            Text("A new account keeps these requests. Signing in to an existing account leaves them behind.")
                                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Create account or sign in", systemImage: "person.badge.plus") { model.startOver() }
                                .buttonStyle(FlowActionStyle(primary: true))
                        }
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .plugCard(PlugTokens.Color.sunk)
                    }
                    Button(role: .destructive) {
                        guard !signingOut else { return }
                        signingOut = true
                        Task {
                            await model.signOut()
                            signingOut = false
                        }
                    } label: {
                        ActionLabel("Sign out", icon: "rectangle.portrait.and.arrow.right",
                                    busy: signingOut, progress: "Signing out…")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .destructive, fullWidth: false))
                    .disabled(signingOut)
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
