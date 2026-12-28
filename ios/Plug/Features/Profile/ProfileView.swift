import SwiftUI
import UserNotifications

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
