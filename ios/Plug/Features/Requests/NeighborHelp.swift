import SwiftUI
import UserNotifications

// Neighbor help steps 3, 4 and 6 (contract 0.14.0). Every entry point is behind
// AppEnvironment.neighborsEnabled. A neighbor reply is never an Offer, a truth label or a booking.

struct NeighborAsk: Decodable, Hashable, Identifiable {
    let askId: String
    let serviceName: String
    let category: String
    let distanceM: Int
    let expiresAt: Date
    let replied: Bool
    /// 0.15.0: set once the asker accepted this helper's reply; it opens the message thread.
    var replyId: String? = nil
    var accepted: Bool? = nil
    var id: String { askId }

    /// The thread to open, or nil while the reply is not accepted.
    var threadReplyId: String? { accepted == true ? replyId : nil }

    var isValid: Bool {
        NeighborHelp.matches(askId, "^nbr_[A-Za-z0-9-]{1,60}$") && (1...80).contains(serviceName.count)
            && NeighborHelp.validDistance(distanceM)
            && (replyId.map(NeighborHelp.validReplyId) ?? true)
    }
}

// MARK: Step 5, messages after accept (contract 0.15.0)

struct NeighborMessage: Decodable, Equatable, Identifiable {
    enum Role: String, Decodable { case asker, helper }
    let messageId: String
    let senderRole: Role
    let body: String
    let createdAt: Date
    var id: String { messageId }

    var isValid: Bool {
        NeighborHelp.matches(messageId, "^nmg_[A-Za-z0-9-]{1,60}$") && !body.isEmpty
            && body.unicodeScalars.count <= NeighborHelp.messageLimit
    }
}

struct NeighborMessageList: Decodable { let items: [NeighborMessage]; let closed: Bool }

/// What the thread screen holds. The poll cursor moves only on a GET: a sent message is appended
/// locally, and using its id as `after` would skip a message the other party sent just before it.
struct NeighborThread: Equatable {
    private(set) var messages: [NeighborMessage] = []
    private(set) var cursor: String?

    mutating func received(_ list: NeighborMessageList) {
        let known = Set(messages.map(\.messageId))
        messages += list.items.filter { !known.contains($0.messageId) }
        messages.sort { $0.createdAt < $1.createdAt }
        cursor = list.items.last?.messageId ?? cursor
    }

    mutating func sent(_ message: NeighborMessage) {
        if !messages.contains(where: { $0.messageId == message.messageId }) { messages.append(message) }
    }
}

struct NeighborMessageBody: Encodable, Equatable { let body: String }

struct NeighborAskList: Decodable { let items: [NeighborAsk] }

struct NeighborReply: Decodable, Hashable, Identifiable {
    let replyId: String
    let initials: String?
    let distanceM: Int
    let priceCents: Int?
    let currency: String
    let note: String?
    let repliedAt: Date
    let accepted: Bool
    var id: String { replyId }

    var isValid: Bool {
        NeighborHelp.matches(replyId, "^nrp_[A-Za-z0-9-]{1,60}$") && NeighborHelp.validDistance(distanceM)
            && currency == "USD" && (priceCents.map { (1...NeighborHelp.maxPriceCents).contains($0) } ?? true)
            && (initials.map { NeighborHelp.matches($0, "^[A-Z]{1,3}$") } ?? true)
            && (note?.count ?? 0) <= NeighborHelp.noteLimit
    }
}

struct NeighborReplyList: Decodable { let items: [NeighborReply] }

/// price_cents is required by the contract, so null (free) is written out, never left off.
struct NeighborReplyBody: Encodable, Equatable {
    let priceCents: Int?
    let note: String?

    private enum Key: String, CodingKey { case priceCents, note }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(priceCents, forKey: .priceCents)
        if let note, !note.isEmpty { try container.encode(note, forKey: .note) }
    }
}

enum NeighborHelp {
    /// Owner-approved copy (docs/design/neighbor-help-v1.md).
    static let safetyBanner = "PLUG doesn’t vet neighbors. Meet in public if you can, and nothing is booked until you both agree."
    static let noteLimit = 200
    static let maxPriceCents = 500_000
    static let contactMessage = "Phone numbers, links and handles aren’t allowed in a note."

    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    static func validDistance(_ metres: Int) -> Bool { (500...3500).contains(metres) && metres % 500 == 0 }

    /// Quick local check so the person is told before sending. The server stays the guard.
    static func noteError(_ note: String) -> String? {
        if note.count > noteLimit { return "Keep your note to \(noteLimit) characters." }
        let digits = note.filter(\.isNumber).count
        let link = note.range(of: #"https?:|www\.|\b[a-z0-9-]+\.(com|net|org|io|co|app|me|us|ly|link)\b"#,
                              options: [.regularExpression, .caseInsensitive]) != nil
        if digits >= 7 || link || note.contains(where: { $0 == "@" }) { return contactMessage }
        return nil
    }

    enum Price: Equatable {
        case free
        case cents(Int)
        case invalid(String)
    }

    /// Dollars as the helper typed them. Empty means free. The app never suggests or changes a price.
    static func price(_ text: String) -> Price {
        let typed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "")
        if typed.isEmpty { return .free }
        guard matches(typed, #"^\d{1,4}(\.\d{1,2})?$"#) else {
            return .invalid("Enter dollars like 20 or 20.50, or leave it empty for free.")
        }
        let parts = typed.split(separator: ".", omittingEmptySubsequences: false)
        let fraction = parts.count > 1 ? Int(parts[1].padding(toLength: 2, withPad: "0", startingAt: 0)) ?? 0 : 0
        let cents = (Int(parts[0]) ?? 0) * 100 + fraction
        if cents < 1 { return .invalid("Enter at least $0.01, or leave it empty for free.") }
        if cents > maxPriceCents { return .invalid("The most you can ask is $5,000.") }
        return .cents(cents)
    }

    static func priceText(_ reply: NeighborReply) -> String {
        reply.priceCents.map { money($0, reply.currency) } ?? "Free"
    }

    static func message(for error: APIError) -> String {
        switch (error.code, error.fieldCode) {
        case ("validation_failed", "contact_details"): contactMessage
        case ("validation_failed", "too_large"): "The most you can ask is $5,000."
        case ("validation_failed", _): "Check your price and note, then try again."
        case ("conflict", "already_replied"): "You already replied to this ask."
        case ("conflict", "already_accepted"): "You already accepted a neighbor reply."
        case ("conflict", "request_closed"): "This ask is closed."
        case ("not_found", _): "This ask is no longer available."
        case ("rate_limited", _): "Too many tries. Try again in a minute."
        case ("unauthenticated", _): "Sign in again to continue."
        case ("forbidden", _): "You can’t do that here."
        default: "Couldn’t complete that. Please try again."
        }
    }

    static func unavailable(_ error: APIError) -> Bool { error.code == "not_found" || error.code == "forbidden" }

    static func validReplyId(_ id: String) -> Bool { matches(id, "^nrp_[A-Za-z0-9-]{1,60}$") }

    // Messages copy (PM, docs/design/neighbor-help-v1.md, Messages).
    static let messageLimit = 500
    static let messageCounterFrom = 450
    static let messagesEmpty = "No messages yet. Say when and where you can meet."
    static let messageContact = "Phone numbers, links and handles aren’t allowed in messages."
    static let messageTooFast = "You’re sending too fast. Try again in a minute."
    static let messageTooLong = "Keep it to 500 characters."
    static let messageFailed = "Couldn’t send. Please try again."
    static let chatClosed = "This chat is closed."
    static let closeConfirm = "Close this chat? Neither of you can send more messages."
    static let messagePollSeconds = 10

    /// The contract refuses control characters, so line breaks and tabs become one space; NFKC matches how the server counts.
    static func oneLine(_ draft: String) -> String {
        draft.replacingOccurrences(of: "\r\n|[\n\r\t\u{0085}\u{2028}\u{2029}]", with: " ", options: .regularExpression)
            .precomposedStringWithCompatibilityMapping
    }

    /// The one-line trimmed body to send, or nil when it is empty or over the limit (code points, like the contract).
    static func sendable(_ draft: String) -> String? {
        let trimmed = oneLine(draft).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.unicodeScalars.count > messageLimit ? nil : trimmed
    }

    static func messageError(for error: APIError) -> String {
        switch (error.code, error.fieldCode) {
        case ("validation_failed", "contact_details"): messageContact
        case ("rate_limited", _): messageTooFast
        case ("conflict", "messages_closed"): chatClosed
        default: messageFailed
        }
    }

    /// Reads the thread every 10 s with `after` = the newest id the screen holds, until cancelled
    /// or the thread is not there (404, 403) or the session ended. A 429 waits Retry-After.
    @MainActor static func pollMessages(cursor: () -> String?,
                             fetch: (String?) async throws -> NeighborMessageList,
                             received: (NeighborMessageList) -> Void,
                             stopped: (APIError) -> Void,
                             sleep: (Int) async throws -> Void) async {
        while !Task.isCancelled {
            var wait = messagePollSeconds
            do {
                let list = try await fetch(cursor())
                guard !Task.isCancelled else { return }
                received(list)
            } catch let error as APIError {
                if unavailable(error) || error.code == "unauthenticated" { stopped(error); return }
                if error.code == "rate_limited" { wait = max(wait, error.retryAfterSeconds ?? 60) }
            } catch is CancellationError {
                return
            } catch {}
            do { try await sleep(wait) } catch { return }
        }
    }
}

/// The thread between the asker and the helper of an accepted reply. Polls only while on screen.
struct NeighborThreadView: View {
    let service: RequestService
    let replyId: String
    let myRole: NeighborMessage.Role
    let title: String
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var thread = NeighborThread()
    @State private var loaded = false
    @State private var closed = false
    @State private var unavailable = false
    @State private var draft = ""
    @State private var pending: (body: String, key: String)?
    @State private var sending = false
    @State private var failure = ""
    @State private var confirmingClose = false
    @State private var closing = false
    @FocusState private var focused: Bool

    private var count: Int { NeighborHelp.oneLine(draft).trimmingCharacters(in: .whitespaces).unicodeScalars.count }
    private var live: Bool { phase == .active && !unavailable && !closed }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                NeighborSafetyBanner()
                if unavailable {
                    PlugNotice(message: "This chat isn’t available.").accessibilityIdentifier("neighbor-thread-unavailable")
                } else if !loaded {
                    ProgressView().accessibilityLabel("Loading messages")
                } else if thread.messages.isEmpty {
                    Text(NeighborHelp.messagesEmpty).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("neighbor-messages-empty")
                }
                if !unavailable { ForEach(thread.messages) { bubble($0) } }
                if closed {
                    PlugNotice(message: NeighborHelp.chatClosed).accessibilityIdentifier("neighbor-thread-closed")
                } else if loaded && !unavailable {
                    Button(closing ? "Closing…" : "Close chat") { confirmingClose = true }
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                        .disabled(closing)
                        .accessibilityHint("Ends this chat for both of you.")
                        .accessibilityIdentifier("neighbor-message-close")
                }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .background(PlugTokens.Color.paper)
        // The field and Send stay in view while the thread scrolls.
        .safeAreaInset(edge: .bottom) {
            if loaded && !closed && !unavailable {
                composer
                    .padding(.horizontal, PlugTokens.Space.s6)
                    .padding(.vertical, PlugTokens.Space.s4)
                    .frame(maxWidth: .infinity)
                    .background(PlugTokens.Color.paper)
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        // Return adds a line, and at the largest text size the keyboard and composer hide the whole chat.
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focused = false } } }
        .confirmationDialog(NeighborHelp.closeConfirm, isPresented: $confirmingClose, titleVisibility: .visible) {
            Button("Close chat", role: .destructive) { close() }
            Button("Keep chatting", role: .cancel) {}
        }
        .onChange(of: draft) { _, _ in failure = "" }
        .task(id: live) {
            guard live else { return }
            await NeighborHelp.pollMessages(cursor: { thread.cursor },
                                            fetch: { try await service.neighborMessages(replyId, after: $0) },
                                            received: merge,
                                            stopped: { _ in unavailable = true },
                                            sleep: { try await Task.sleep(for: .seconds($0)) })
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            let tooLong = count > NeighborHelp.messageLimit
            Text("Message").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            TextField("", text: $draft, axis: .vertical)
                .plugText(.body).lineLimit(2...4)
                .padding(PlugTokens.Space.s4)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                    .strokeBorder(tooLong && !focused ? PlugTokens.Color.alert600
                                  : focused ? PlugTokens.Color.brandGreen : PlugTokens.Color.ruleControl,
                                  lineWidth: focused ? PlugShape.focusRule : PlugShape.rule))
                .focused($focused)
                .accessibilityLabel("Message")
                .accessibilityIdentifier("neighbor-message-field")
            if tooLong {
                Label(NeighborHelp.messageTooLong, systemImage: "exclamationmark.triangle")
                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if count >= NeighborHelp.messageCounterFrom && !tooLong {
                Text("\(count) of \(NeighborHelp.messageLimit)").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                    .accessibilityIdentifier("neighbor-message-counter")
            }
            if !failure.isEmpty {
                Text(failure).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("neighbor-message-error")
            }
            Button(sending ? "Sending…" : "Send") { send() }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .disabled(sending || NeighborHelp.sendable(draft) == nil)
                .accessibilityHint("Sends your message.")
                .accessibilityIdentifier("neighbor-message-send")
        }
    }

    private func bubble(_ message: NeighborMessage) -> some View {
        let mine = message.senderRole == myRole
        return HStack {
            if mine { Spacer(minLength: typeSize.isAccessibilitySize ? 0 : PlugTokens.Space.s12) }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(verbatim: message.body).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
                Text(moment(message.createdAt)).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
            }
            .padding(PlugTokens.Space.s4)
            .background(mine ? PlugTokens.Color.sunk : PlugTokens.Color.card,
                        in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                .strokeBorder(PlugTokens.Color.rule200, lineWidth: PlugShape.rule))
            if !mine { Spacer(minLength: typeSize.isAccessibilitySize ? 0 : PlugTokens.Space.s12) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(mine ? "You" : "Neighbor"): \(message.body), \(moment(message.createdAt))")
        .accessibilityIdentifier("neighbor-message")
    }

    private func merge(_ list: NeighborMessageList) {
        thread.received(list)
        closed = closed || list.closed
        loaded = true
    }

    private func send() {
        guard !sending, let body = NeighborHelp.sendable(draft) else { return }
        // Same unsent text keeps its key, so a retry cannot post it twice.
        if pending?.body != body { pending = (body, UUID().uuidString) }
        guard let attempt = pending else { return }
        sending = true
        failure = ""
        Task {
            defer { sending = false }
            do {
                let sent = try await service.sendNeighborMessage(replyId, body: attempt.body, key: attempt.key)
                pending = nil
                draft = ""
                thread.sent(sent)
            } catch let error as APIError {
                if error.code == "not_found" || error.code == "forbidden" { unavailable = true; return }
                if error.fieldCode == "messages_closed" { closed = true }
                if error.code == "validation_failed" || error.code == "conflict" { pending = nil }
                failure = NeighborHelp.messageError(for: error)
            } catch {
                failure = NeighborHelp.messageFailed
            }
        }
    }

    private func close() {
        guard !closing else { return }
        closing = true
        Task {
            defer { closing = false }
            do {
                try await service.closeNeighborMessages(replyId)
                closed = true
            } catch let error as APIError {
                if NeighborHelp.unavailable(error) { unavailable = true } else { failure = NeighborHelp.messageFailed }
            } catch { failure = NeighborHelp.messageFailed }
        }
    }
}

struct NeighborSafetyBanner: View {
    var body: some View {
        PlugNotice(message: NeighborHelp.safetyBanner).accessibilityIdentifier("neighbor-safety")
    }
}

// MARK: Step 3, helper inbox

struct NeighborAsksView: View {
    let service: RequestService
    @Environment(\.scenePhase) private var phase
    @State private var asks: [NeighborAsk] = []
    @State private var loading = true
    @State private var unavailable = false
    @State private var failure = ""
    @State private var replied: Set<String> = []
    @State private var selected: NeighborAsk?
    @State private var thread: NeighborAsk?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                Text("Asks near you").plugText(.display).accessibilityAddTraits(.isHeader)
                NeighborSafetyBanner()
                if !failure.isEmpty {
                    PlugNotice(message: failure, tone: .alert, actionTitle: "Try again") { Task { await load() } }
                        .accessibilityIdentifier("neighbor-asks-error")
                }
                if loading && asks.isEmpty && failure.isEmpty {
                    ProgressView().accessibilityLabel("Loading neighbor asks")
                } else if unavailable {
                    PlugNotice(message: "Neighbor help isn’t available right now.").accessibilityIdentifier("neighbor-asks-unavailable")
                } else if asks.isEmpty && failure.isEmpty {
                    PlugEmptyState(title: "No asks near you right now", message: "New asks appear here.")
                        .accessibilityIdentifier("neighbor-asks-empty")
                } else if !asks.isEmpty {
                    PlugSection {
                        PlugDivider()
                        ForEach(asks) { ask in
                            row(ask)
                            PlugDivider()
                        }
                    }
                }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Asks near you").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selected) { ask in
            NeighborReplyView(service: service, ask: ask) { replied.insert($0) }
        }
        .navigationDestination(item: $thread) { ask in
            if let replyId = ask.threadReplyId {
                NeighborThreadView(service: service, replyId: replyId, myRole: .helper, title: ask.serviceName)
            }
        }
        .refreshable { await load() }
        .task(id: phase == .active) {
            guard phase == .active else { return }
            await load()
        }
    }

    @ViewBuilder private func row(_ ask: NeighborAsk) -> some View {
        let done = ask.replied || replied.contains(ask.askId)
        if ask.threadReplyId != nil {
            PlugRow(title: ask.serviceName,
                    subtitle: "Within \(distance(ask.distanceM)), until \(moment(ask.expiresAt))",
                    showsChevron: true,
                    action: { thread = ask },
                    leading: { EmptyView() },
                    trailing: { Text("Accepted").plugText(.label).foregroundStyle(PlugTokens.Color.ink900) })
                .accessibilityHint("Opens your messages with this neighbor.")
                .accessibilityIdentifier("neighbor-thread-open")
        } else {
        PlugRow(title: ask.serviceName,
                subtitle: "Within \(distance(ask.distanceM)), until \(moment(ask.expiresAt))",
                showsChevron: !done,
                action: done ? nil : { selected = ask },
                leading: { EmptyView() },
                trailing: { if done { Text("Replied").plugText(.label).foregroundStyle(PlugTokens.Color.ink600) } })
            .accessibilityIdentifier("neighbor-ask-row")
        }
    }

    private func load() async {
        do {
            let fresh = try await service.neighborAsks()
            guard !Task.isCancelled else { return }
            asks = fresh
            failure = ""
            unavailable = false
            NeighborAskAlerts.shared.markSeen(fresh, for: service.userId)
        } catch let error as APIError {
            if NeighborHelp.unavailable(error) { unavailable = true; asks = [] }
            else { failure = NeighborHelp.message(for: error) }
        } catch is CancellationError {
        } catch { failure = "Couldn’t connect. Please try again." }
        loading = false
    }
}

struct NeighborReplyView: View {
    let service: RequestService
    let ask: NeighborAsk
    let onSent: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var price = ""
    @State private var note = ""
    @State private var key = UUID().uuidString
    @State private var working = false
    @State private var failure = ""
    @State private var serverNoteError: String?

    private var priceInput: NeighborHelp.Price { NeighborHelp.price(price) }
    private var priceError: String? { if case .invalid(let message) = priceInput { message } else { nil } }
    private var noteError: String? { serverNoteError ?? NeighborHelp.noteError(note) }
    private var canSend: Bool { !working && priceError == nil && NeighborHelp.noteError(note) == nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                Text(ask.serviceName).plugText(.display).accessibilityAddTraits(.isHeader)
                Text("Within \(distance(ask.distanceM)), until \(moment(ask.expiresAt))")
                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                NeighborSafetyBanner()
                PlugTextField(title: "Your price in dollars, empty for free", text: $price, error: priceError)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier("neighbor-reply-price")
                PlugTextField(title: "Short note, optional", text: $note, error: noteError)
                    .accessibilityIdentifier("neighbor-reply-note")
                if !failure.isEmpty { PlugNotice(message: failure, tone: .alert).accessibilityIdentifier("neighbor-reply-error") }
                if working { ProgressView().accessibilityLabel("Sending") }
                Button("Send reply") { send() }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .disabled(!canSend)
                    .accessibilityIdentifier("neighbor-reply-send")
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Reply").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                .accessibilityIdentifier("neighbor-reply-keyboard-done")
            }
        }
        // A changed body is a new request, so it gets a new key.
        .onChange(of: price) { _, _ in key = UUID().uuidString; failure = "" }
        .onChange(of: note) { _, _ in key = UUID().uuidString; failure = ""; serverNoteError = nil }
    }

    private func send() {
        let cents: Int?
        switch priceInput {
        case .free: cents = nil
        case .cents(let value): cents = value
        case .invalid: return
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        working = true
        failure = ""
        Task {
            defer { working = false }
            do {
                _ = try await service.replyToNeighborAsk(ask.askId, NeighborReplyBody(priceCents: cents, note: trimmed), key: key)
                onSent(ask.askId)
                dismiss()
            } catch let error as APIError {
                if error.fieldCode == "contact_details" { serverNoteError = NeighborHelp.contactMessage }
                else { failure = NeighborHelp.message(for: error) }
                if error.fieldCode == "already_replied" { onSent(ask.askId) }
            } catch { failure = "Couldn’t connect. Please try again." }
        }
    }
}

// MARK: Step 4, asker side

/// Neighbor replies, listed apart from provider offers. Hidden when the server has no fan-out for the request.
struct NeighborRepliesSection: View {
    let service: RequestService
    let requestId: String
    @Environment(\.scenePhase) private var phase
    @State private var replies: [NeighborReply] = []
    @State private var loaded = false
    // Hidden until the first load succeeds, so requests without a fan-out never flash the section.
    @State private var hidden = true
    @State private var notice = ""
    @State private var accepting: String?
    @State private var keys: [String: String] = [:]
    @State private var thread: NeighborReply?

    private var accepted: Bool { replies.contains(where: \.accepted) }

    var body: some View {
        // The outer stack stays in the layout while hidden, so the polling task still runs.
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if !hidden {
                Text("Neighbors").plugText(.title2).accessibilityAddTraits(.isHeader)
                NeighborSafetyBanner()
                if !notice.isEmpty { PlugNotice(message: notice, tone: .alert).accessibilityIdentifier("neighbor-replies-notice") }
                if !loaded && notice.isEmpty {
                    ProgressView().accessibilityLabel("Checking neighbor replies")
                } else if replies.isEmpty && notice.isEmpty {
                    Text("No neighbor replies yet.").plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .accessibilityIdentifier("neighbor-replies-empty")
                } else if !replies.isEmpty {
                    PlugSection {
                        PlugDivider()
                        ForEach(replies) { reply in
                            row(reply)
                            PlugDivider()
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .navigationDestination(item: $thread) { reply in
            NeighborThreadView(service: service, replyId: reply.replyId, myRole: .asker, title: "Message")
        }
        .task(id: phase == .active) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                guard let wait = await load() else { return }
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
        }
    }

    private func row(_ reply: NeighborReply) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            Text(NeighborHelp.priceText(reply)).plugText(.title3)
            Text("Within \(distance(reply.distanceM)), replied \(moment(reply.repliedAt))")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
            if let note = reply.note, !note.isEmpty { Text(note).plugText(.body) }
            if reply.accepted {
                // Initials arrive only once the reply is accepted.
                Text(reply.initials.map { "Accepted, \($0)" } ?? "Accepted").plugText(.label)
                    .accessibilityIdentifier("neighbor-accepted")
                Button("Message") { thread = reply }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .accessibilityHint("Opens your messages with this neighbor.")
                    .accessibilityIdentifier("neighbor-thread-open")
            } else if !accepted {
                Button("Accept") { accept(reply) }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
                    .disabled(accepting != nil)
                    .accessibilityLabel("Accept \(NeighborHelp.priceText(reply)), within \(distance(reply.distanceM))")
                    .accessibilityHint("Accepts this neighbor. Nothing is booked.")
                    .accessibilityIdentifier("neighbor-accept")
            }
        }
        .padding(.vertical, PlugTokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("neighbor-reply-row")
    }

    /// Seconds until the next check, or nil to stop (the server has no neighbor replies for this request).
    private func load() async -> Int? {
        do {
            let fresh = try await service.neighborReplies(requestId)
            guard !Task.isCancelled else { return 20 }
            replies = fresh
            loaded = true
            hidden = false
            if accepting == nil { notice = "" }
            return 20
        } catch let error as APIError {
            if NeighborHelp.unavailable(error) { hidden = true; return nil }
            loaded = true
            if accepting == nil { notice = NeighborHelp.message(for: error) }
            return error.code == "rate_limited" ? max(60, error.retryAfterSeconds ?? 0) : 20
        } catch {
            loaded = true
            if accepting == nil { notice = "Couldn’t connect. Please try again." }
            return 20
        }
    }

    private func accept(_ reply: NeighborReply) {
        guard accepting == nil else { return }
        accepting = reply.replyId
        notice = ""
        let key = keys[reply.replyId] ?? UUID().uuidString
        keys[reply.replyId] = key
        Task {
            defer { accepting = nil }
            do {
                let saved = try await service.acceptNeighborReply(requestId, replyId: reply.replyId, key: key)
                replies = replies.map { $0.replyId == saved.replyId ? saved : $0 }
            } catch let error as APIError {
                notice = NeighborHelp.message(for: error)
                _ = await load()
            } catch { notice = "Couldn’t connect. Please try again." }
        }
    }
}

// MARK: Step 6, local alerts by polling

/// While the app is open and neighbor help is on, polls GET /v1/neighbors/me/asks and posts a local
/// notification for each new ask. No push, no background work. The local Mute toggle applies.
@MainActor
final class NeighborAskAlerts {
    static let shared = NeighborAskAlerts()
    nonisolated static let categoryIdentifier = "neighbor_ask"
    static let interval: TimeInterval = 60
    static let maxInterval: TimeInterval = 600
    private static let maxSeenStored = 200

    private let poster: LocalNotificationPosting
    private let store: LocalAlertStateStoring
    private let now: () -> Date

    init(poster: LocalNotificationPosting = UserNotificationPoster(),
         store: LocalAlertStateStoring = UserDefaultsAlertStateStore(),
         now: @escaping () -> Date = Date.init) {
        self.poster = poster
        self.store = store
        self.now = now
    }

    /// Normal pace, doubling after a 429 (never below Retry-After), capped at ten minutes.
    static func nextDelay(after current: TimeInterval, limited: Bool, retryAfter: Int?) -> TimeInterval {
        guard limited else { return interval }
        return min(maxInterval, max(current * 2, TimeInterval(retryAfter ?? 0), interval))
    }

    static func fresh(_ asks: [NeighborAsk], seen: Set<String>, now: Date) -> [NeighborAsk] {
        asks.filter { !$0.replied && $0.expiresAt > now && !seen.contains($0.askId) }
    }

    static func payload(for ask: NeighborAsk) -> LocalNotificationPayload {
        // The lock screen shows no service name or distance.
        LocalNotificationPayload(title: "Neighbor ask nearby",
                                 body: "A neighbor needs help. Tap to see and reply.",
                                 categoryIdentifier: categoryIdentifier, soundName: "", userInfo: [:])
    }

    private func remember(_ ids: [String], for userId: String) {
        var seen = store.seenMatchIds(for: userId)
        let known = Set(seen)
        seen.append(contentsOf: ids.filter { !known.contains($0) })
        store.saveSeenMatchIds(Array(seen.suffix(Self.maxSeenStored)), for: userId)
    }

    /// Asks already on screen need no alert later.
    func markSeen(_ asks: [NeighborAsk], for userId: String) { remember(asks.map(\.askId), for: userId) }

    @discardableResult
    func process(_ asks: [NeighborAsk], for userId: String) async -> Int {
        let fresh = Self.fresh(asks, seen: Set(store.seenMatchIds(for: userId)), now: now())
        guard !fresh.isEmpty else { return 0 }
        guard !UserDefaults.standard.bool(forKey: LocalMatchAlertCoordinator.muteKey(for: userId)) else {
            remember(fresh.map(\.askId), for: userId)  // muted asks are not replayed on unmute
            return 0
        }
        let status = await poster.authorizationStatus()
        guard status == .authorized || status == .provisional || status == .ephemeral else { return 0 }
        poster.registerCategory(Self.categoryIdentifier)
        var delivered: [String] = []
        for ask in fresh {
            do {
                try await poster.add(identifier: "neighbor-\(ask.askId)", payload: Self.payload(for: ask))
                delivered.append(ask.askId)
            } catch { continue }
        }
        remember(delivered, for: userId)
        return delivered.count
    }

    /// Posted with the saved help_requests value (Bool) after an opt-in or opt-out succeeds.
    nonisolated static let preferenceChanged = Notification.Name("plug.neighbor.preferenceChanged")

    func run(service: RequestService) async {
        await run(userId: service.userId, preference: { try await service.getNeighborPreference().helpRequests },
                  asks: { try await service.neighborAsks() }, firstSeen: {
            if !ProcessInfo.processInfo.arguments.contains("-plug-ui-test-reset") {
                await LocalMatchAlertCoordinator.shared.requestAuthorizationIfNeeded(for: $0)
            }
        })
    }

    /// Runs until cancelled, the preference reads off, or the server says neighbor help is not there.
    /// The app restarts it on opt-in (preferenceChanged), so opt-out stops polling at once.
    func run(userId: String, preference: () async throws -> Bool, asks: () async throws -> [NeighborAsk],
             firstSeen: (String) async -> Void = { _ in }) async {
        var delay = Self.interval
        var on = false
        while !Task.isCancelled {
            var limited = false
            var retryAfter: Int?
            do {
                let wasOn = on
                on = try await preference()
                guard on else { return }
                if !wasOn { await firstSeen(userId) }
                let fresh = try await asks()
                guard !Task.isCancelled else { return }
                await process(fresh, for: userId)
            } catch let error as APIError {
                if NeighborHelp.unavailable(error) || error.code == "unauthenticated" { return }
                limited = error.code == "rate_limited"
                retryAfter = error.retryAfterSeconds
            } catch {}
            delay = Self.nextDelay(after: delay, limited: limited, retryAfter: retryAfter)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }
}
