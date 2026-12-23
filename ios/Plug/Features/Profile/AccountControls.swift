import SwiftUI

struct AccountControls: View {
    let service: RequestService
    @State private var provider = false

    var body: some View {
        Section("Account preferences") {
            NavigationLink("Notification choices") {
                SettingsEditor(title: "Notification choices", load: { try await service.notifications() },
                               save: { try await service.notifications($0, key: $1) }) { choices in
                    Toggle("Request updates", isOn: choices.requestUpdates)
                    Toggle("Provider matches", isOn: choices.providerMatches)
                    Toggle("Scout tasks", isOn: choices.scoutTasks)
                    Text("These choices apply to your account. Remote alerts are not available in this pilot. Local alerts have a separate mute switch.")
                }
            }
            NavigationLink("Blocks on this iPhone") {
                LocalBlocks(service: service)
            }
            if provider {
                NavigationLink("Profile visibility") {
                    SettingsEditor(title: "Profile visibility", load: { try await service.privacy() },
                                   save: { try await service.privacy($0, key: $1) }) { privacy in
                        Toggle("Show my provider profile", isOn: privacy.profileVisible)
                        Text("Hiding your profile stops new matches and closes unanswered invitations. Existing bookings remain active.")
                    }
                }
            }
        }
        .task { provider = (try? await service.providerProfile()) != nil }
    }
}

private struct SettingsEditor<Value: Equatable, Fields: View>: View {
    let title: String
    let load: () async throws -> Value
    let save: (Value, String) async throws -> Value
    @ViewBuilder let fields: (Binding<Value>) -> Fields
    @State private var original: Value?
    @State private var draft: Value?
    @State private var attempt: (Value, String)?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Form {
            if let binding = Binding($draft) {
                fields(binding).disabled(busy)
                Button("Save changes") { Task { await submit(binding.wrappedValue) } }
                    .disabled(busy || draft == original)
            }
            if busy { ProgressView("Checking settings…") }
            if let message {
                Text(message)
                if draft == nil { Button("Reload settings") { Task { await refresh() } } }
            }
        }
        .navigationTitle(title)
        .task { await refresh() }
    }

    private func refresh() async {
        busy = true
        defer { busy = false }
        do {
            original = try await load()
            draft = original
            message = nil
        } catch { message = "Couldn’t load settings." }
    }

    private func submit(_ value: Value) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let key = attempt?.0 == value ? attempt?.1 ?? UUID().uuidString : UUID().uuidString
        attempt = (value, key)
        do {
            original = try await save(value, key)
            draft = original
            attempt = nil
            message = "Changes saved."
        } catch let error as APIError where error.code == "conflict" {
            draft = nil
            attempt = nil
            message = "These settings changed elsewhere. Reload before editing."
        } catch { message = "Couldn’t confirm the change. Try saving again." }
    }
}

struct SafetyLink: View {
    let service: RequestService
    let reference: String
    var subtle = false
    @State private var showing = false

    var body: some View {
        Group {
            if subtle {
                Button("Report or block") { showing = true }
                    .buttonStyle(.plain)
                    .plugText(.caption)
                    .fontWeight(.medium)
                    .underline(true, color: PlugTokens.Color.ink600.opacity(0.45))
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .frame(minHeight: PlugTokens.minTouchTarget, alignment: .leading)
                    .contentShape(Rectangle())
            } else {
                Button("Report or block") { showing = true }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
            }
        }
        .sheet(isPresented: $showing) {
            InteractionSafety(service: service, reference: reference)
        }
    }
}

// A blocked invitation leaves Inbox. Keep only its opaque reference and date so the
// member can revisit the server decision on this device without storing profile data.
private struct BlockHistory {
    let user: String
    private let store = KeychainStore()
    private var key: String { "interaction-blocks." + user }

    func entries() throws -> [String: Date] {
        guard let data = try store.read(account: key) else { return [:] }
        return try JSONDecoder().decode([String: Date].self, from: data)
    }

    func record(_ ref: String, blocked: Bool) throws {
        var records = try entries()
        if blocked == (records[ref] != nil) { return }
        records[ref] = blocked ? Date() : nil
        if records.isEmpty { try store.delete(account: key) }
        else { try store.save(JSONEncoder().encode(records), account: key) }
    }
}

private struct LocalBlocks: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let service: RequestService
    @State private var entries: [String: Date] = [:]
    @State private var failed = false
    private struct Selection: Identifiable { let id: String }
    @State private var selected: Selection?

    var body: some View {
        List {
            Section {
                if failed { Text("Couldn’t load saved references. Try again after unlocking this iPhone.") }
                else if entries.isEmpty { Text("No blocks saved on this iPhone.") }
                ForEach(entries.keys.sorted { (entries[$0] ?? .distantPast) > (entries[$1] ?? .distantPast) }, id: \.self) { ref in
                    Button {
                        selected = Selection(id: ref)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(ref.hasPrefix("off_") ? "Provider" : "Requester")
                            if let date = entries[ref] { Text(date.formatted()) }
                            Text("Reference ending in " + String(ref.suffix(6))).font(.caption)
                        }
                    }
                }
            } footer: {
                Text("This list covers blocks saved on this iPhone. Open an entry to check its current status.")
            }
        }
        .navigationTitle("Blocks on this iPhone")
        .onAppear(perform: reload)
        .sheet(item: $selected, onDismiss: reload) { selection in
            InteractionSafety(service: service, reference: selection.id)
        }
    }

    private func reload() {
        do {
            let fresh = try BlockHistory(user: service.userId).entries()
            withAnimation(!reduceMotion && fresh.count < entries.count ? .snappy(duration: 0.28) : nil) {
                entries = fresh
            }
            failed = false
        } catch { failed = true }
    }
}

private struct InteractionSafety: View {
    let service: RequestService
    let reference: String
    @Environment(\.dismiss) private var dismiss
    @State private var block: InteractionBlock?
    @State private var category = "unsafe"
    @State private var detail = ""
    @State private var receipt: SafetyReceipt?
    @State private var message: String?
    @State private var confirm = false
    @State private var busy = false
    @State private var reportKey = UUID().uuidString
    @State private var blockKey = UUID().uuidString

    var body: some View {
        NavigationStack {
            Form {
                Section("Report this interaction") {
                    if let receipt {
                        Text("Report received")
                        Text(receipt.caseId).textSelection(.enabled)
                    } else {
                        Picker("Reason", selection: $category) {
                            ForEach(["unsafe", "harassment", "fraud", "privacy", "other"], id: \.self) {
                                Text($0.capitalized).tag($0)
                            }
                        }
                        TextField("Details (optional)", text: $detail, axis: .vertical)
                        Text("\(detail.unicodeScalars.count) of 500 characters")
                        Button("Send report") { Task { await report() } }
                            .disabled(detail.unicodeScalars.count > 500)
                    }
                }
                Section {
                    if let block {
                        Button(block.blocked ? "Unblock" : "Block", role: .destructive) { confirm = true }
                    } else {
                        Button("Check block status") { Task { await refresh() } }
                    }
                } footer: {
                    Text("Blocking stops future matches and pending invitations. Confirmed bookings remain active. Reporting is separate.")
                }
                if let message { Text(message) }
                if busy { ProgressView() }
            }
            .disabled(busy)
            .navigationTitle("Report or block")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(busy) }
            .interactiveDismissDisabled(busy)
            .task { await refresh() }
            .onChange(of: detail) { reportKey = UUID().uuidString }
            .onChange(of: category) { reportKey = UUID().uuidString }
            .alert("Change future matches?", isPresented: $confirm) {
                if let block {
                    Button(block.blocked ? "Unblock this person" : "Block this person", role: .destructive) {
                        Task { await change(block) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func refresh() async {
        busy = true
        defer { busy = false }
        do {
            block = try await service.block(reference)
            saveReference()
        } catch { message = "Couldn’t check block status. You can still send a report." }
    }

    private func saveReference() {
        guard let block else { return }
        do {
            try BlockHistory(user: service.userId).record(reference, blocked: block.blocked)
            message = nil
        } catch {
            message = "The server status is shown, but the block list on this iPhone couldn’t be updated."
        }
    }

    private func change(_ current: InteractionBlock) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let update = InteractionBlock(blocked: !current.blocked, revision: current.revision)
            block = try await service.block(reference, change: update, key: blockKey)
            blockKey = UUID().uuidString
            saveReference()
            if message == nil { message = update.blocked ? "Blocked." : "Unblocked. Previous invitations stay closed." }
        } catch {
            block = nil
            blockKey = UUID().uuidString
            message = "Check the current block status before trying again."
        }
    }

    private func report() async {
        guard !busy, receipt == nil else { return }
        busy = true
        defer { busy = false }
        do {
            let text = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            receipt = try await service.report(reference, category: category, detail: text.isEmpty ? nil : text, key: reportKey)
            detail = ""
            message = nil
        } catch { message = "Couldn’t confirm the report. Retry without changing the details." }
    }
}
