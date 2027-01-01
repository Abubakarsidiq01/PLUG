import SwiftUI
import UserNotifications

/// What the account is, and the way out of it. A guest is told plainly what a guest is and
/// offered the upgrade, because a limit nobody can see is a limit that feels like a bug.
struct ProfileView: View {
    @State private var showingSettings = false
    @State private var scrolled = false
    @State private var confirmingGuestSwitch = false
    @State private var confirmingGuestSignOut = false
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
                    if environment.requestsEnabled {
                        OfferServiceCard(
                            service: RequestService(client: client, sessions: model.sessions, userId: session.account.userId),
                            provider: provider,
                            isGuest: session.account.isGuest,
                            actionIdentifier: "profile-provider-action",
                            onProviderChange: onProviderChange
                        )
                    }
                    AppearanceControl()
                    VStack(spacing: 0) {
                        PlugDivider()
                        Button { showingSettings = true } label: {
                            HStack(spacing: PlugTokens.Space.s4) {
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
                            .padding(.vertical, PlugTokens.Space.s4)
                            .frame(minHeight: PlugTokens.minTouchTarget)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) { PlugDivider() }
                        }
                        .buttonStyle(PlugPressStyle())
                        .sheet(isPresented: $showingSettings) {
                            AccountSettings(userId: session.account.userId, matches: environment.requestsEnabled,
                                            // The same switch mutes neighbor asks, which need no provider profile.
                                            alerts: provider != nil || (environment.neighborsEnabled && !session.account.isGuest),
                                            member: !session.account.isGuest,
                                            service: RequestService(client: client, sessions: model.sessions,
                                                                    userId: session.account.userId),
                                            authModel: model)
                                .id(session.account.userId)
                        }
                        #if DEBUG
                        if ProcessInfo.processInfo.environment["PLUG_DEVELOPER_TOOLS"] == "YES" {
                        NavigationLink { HealthView(client: client) } label: {
                            HStack(spacing: PlugTokens.Space.s4) {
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
                            .padding(.vertical, PlugTokens.Space.s4)
                            .frame(minHeight: PlugTokens.minTouchTarget)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) { PlugDivider() }
                        }
                        .buttonStyle(PlugPressStyle())
                        }
                        #endif
                    }
                    Button("Sign out", role: .destructive) {
                        if session.account.isGuest { confirmingGuestSignOut = true }
                        else { Task { await model.signOut() } }
                    }
                        .buttonStyle(FlowActionStyle(destructive: true))
                        .alert("Sign out this session?", isPresented: $confirmingGuestSignOut) {
                            Button("Sign out", role: .destructive) { Task { await model.signOut() } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("What you ask as a guest is saved on our servers. We erase it within 40 days after you sign out or stop using PLUG. If you still have an open request or upcoming booking, the 40 days start when it ends. We keep it longer only if a safety report or legal request needs it.")
                        }
                        .padding(.top, PlugTokens.Space.s4)
                        .accessibilityHint("Signs you out on this phone right away. If you’re offline, PLUG’s servers end the session the next time you open the app with a connection.")
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
                .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY < -PlugTokens.Space.s2 } action: { scrolled = $0 }
            }
            .background { PlugAmbient() }
            .plugStatusStrip(hero: true, scrolled: scrolled)
            .toolbar(.hidden, for: .navigationBar)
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
    @State private var needsRecentSignIn = false
    let matches: Bool
    let alerts: Bool

    let member: Bool
    let service: RequestService
    let authModel: AuthenticationModel

    init(userId: String, matches: Bool, alerts: Bool, member: Bool, service: RequestService, authModel: AuthenticationModel) {
        self.member = member
        self.service = service
        self.authModel = authModel
        _muted = AppStorage(wrappedValue: false, LocalMatchAlertCoordinator.muteKey(for: userId))
        self.matches = matches
        self.alerts = alerts
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if matches && alerts {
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
                    if matches && alerts {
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
                        Text("Deletes your account and signs you out now. Your history is hidden and locked for 30 days, in case of a safety report or a valid legal request. Then we erase it. A few records stay longer, as the Privacy Policy explains.")
                            .plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                        if let deleteError {
                            Text(deleteError)
                                .plugText(.bodySmall)
                                .foregroundStyle(PlugTokens.Color.alert600)
                                .fixedSize(horizontal: false, vertical: true)
                            if needsRecentSignIn {
                                Button("Sign in again") {
                                    Task {
                                        await authModel.signOut()
                                        dismiss()
                                    }
                                }
                                .disabled(deleting)
                                .accessibilityIdentifier("delete-sign-in-again")
                            }
                        }
                        Button(deleting ? "Deleting account…" : "Delete account", role: .destructive) {
                            confirmingDelete = true
                        }
                        .disabled(deleting)
                        .accessibilityIdentifier("delete-account")
                    } else {
                        Text("What you ask as a guest is saved on our servers. We erase it within 40 days after you sign out or stop using PLUG. If you still have an open request or upcoming booking, the 40 days start when it ends. We keep it longer only if a safety report or legal request needs it.")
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
            .modifier(FlatToolbarButton(label: "Done", showsTitle: true, placement: .confirmationAction, disabled: deleting) { dismiss() })
            .interactiveDismissDisabled(deleting)
            .sheet(item: $document) { LegalDocumentView(document: $0) }
            .alert("Delete your account?", isPresented: $confirmingDelete) {
                Button("Delete account", role: .destructive) {
                    Task {
                        deleting = true
                        deleteError = nil
                        needsRecentSignIn = false
                        do {
                            try await authModel.deleteAccount()
                            dismiss()
                        } catch {
                            deleting = false
                            needsRecentSignIn = (error as? APIError)?.fieldCode == "recent_sign_in_required"
                            let text = (error as? APIError)?.message ?? "Couldn’t delete your account. Please try again."
                            deleteError = text
                            // After VoiceOver has read the page behind the closed alert.
                            try? await Task.sleep(for: .seconds(1))
                            AccessibilityNotification.Announcement(text).post()
                        }
                    }
                }
                Button("Keep account", role: .cancel) {}
            } message: {
                Text("Open requests and bookings will be canceled, and the other person will see that. We lock your history for 30 days, then erase it. A few records stay longer. You can’t get your account back.")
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
        catch {
            AuthenticationModel.report(error)
            failure = "Couldn’t load sessions. Check your connection or sign in again."
        }
    }
}
