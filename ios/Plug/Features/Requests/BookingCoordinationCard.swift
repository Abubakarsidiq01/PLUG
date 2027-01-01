import SwiftUI

/// Confirmed-booking coordination thread shared by customer and provider booking cards.
struct BookingCoordinationCard: View {
    let requestId: String
    let service: RequestService
    let myRole: BookingMessage.SenderRole
    let isPortal: Bool
    /// A completed booking keeps its messages; the server takes no new ones.
    var readOnly = false

    @State private var messages: [BookingMessage] = []
    @State private var unavailable = false
    @State private var sharingAddress = false
    @State private var addressDraft = ""
    @State private var messageDraft = ""
    @State private var sending = false
    @State private var sendError: String?
    @State private var loadFailed = false
    @State private var pendingAttempt: (kind: BookingMessage.Kind, body: String, key: String)?
    @State private var loaded = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    static let limit = 500

    var body: some View {
        // A stack stays in the layout while empty, so the loading task still runs.
        VStack(alignment: .leading, spacing: 0) {
            if isPortal, !readOnly || !messages.isEmpty || loadFailed {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    // Stacked at large text, so the title never breaks inside the word.
                    let title = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2))
                        : AnyLayout(HStackLayout(alignment: .center, spacing: PlugTokens.Space.s2))
                    title {
                        Text("Coordination").plugText(.title3).foregroundStyle(PlugTokens.Color.ink900)
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                        if loaded, !loadFailed, !unavailable {
                            Button {
                                Task { await loadMessages() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: PlugTokens.TypeSize.body, weight: .medium))
                                    .foregroundStyle(PlugTokens.Color.ink600)
                                    .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Refresh coordination messages")
                        }
                    }

                    if unavailable {
                        PlugNotice(message: "This booking can’t take messages right now.", actionTitle: "Try again") {
                            Task { await loadMessages() }
                        }
                    } else if loadFailed {
                        PlugNotice(message: "We couldn’t load messages.", tone: .alert, actionTitle: "Try again") {
                            Task { await loadMessages() }
                        }
                    }
                    if !messages.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            PlugDivider()
                            ForEach(messages) { message in
                                messageRow(message)
                                PlugDivider()
                            }
                        }
                    } else if !loaded, !loadFailed, !unavailable {
                        ProgressView("Loading…").plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                    } else if loaded, !unavailable {
                        Text("Share arrival updates, an address, or quick messages here.")
                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if loaded, !unavailable, !readOnly {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: PlugTokens.Space.s2) { arrivalButtons }
                        VStack(spacing: PlugTokens.Space.s2) { arrivalButtons }
                    }

                    DisclosureGroup("Share address", isExpanded: $sharingAddress) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                            PlugTextField(title: "Street address or meeting spot", text: $addressDraft)
                                .textContentType(.fullStreetAddress)
                            counter(addressDraft)
                            Button(sending ? "Sending…" : "Send address") {
                                let trimmed = addressDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty else { return }
                                Task {
                                    if await send(kind: .addressShare, body: trimmed) {
                                        addressDraft = ""
                                        sharingAddress = false
                                    }
                                }
                            }
                            .buttonStyle(PlugButtonStyle(kind: .secondary))
                            .disabled(sending || !Self.canSend(addressDraft))
                        }
                        .padding(.top, PlugTokens.Space.s2)
                    }
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .tint(PlugTokens.Color.brandGreen)

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        PlugTextField(title: "Message", text: $messageDraft)
                        counter(messageDraft)
                        Button(sending ? "Sending…" : "Send message") {
                            let trimmed = messageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            Task {
                                if await send(kind: .text, body: trimmed) {
                                    messageDraft = ""
                                }
                            }
                        }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .disabled(sending || !Self.canSend(messageDraft))
                    }

                    if let sendError {
                        Text(sendError).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    }
                }
                .plugCard()
                .accessibilityIdentifier("booking-coordination")
            }
        }
        .task(id: "\(requestId)-\(phase == .active)") {
            guard isPortal, phase == .active else { return }
            while !Task.isCancelled {
                let wait = await loadMessages()
                if readOnly, loaded { return }
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
        }
    }

    static func canSend(_ draft: String) -> Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.unicodeScalars.count <= limit
    }

    private func counter(_ draft: String) -> some View {
        let count = draft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
        return Text("\(count)/\(Self.limit)").plugText(.label).monospacedDigit()
            .foregroundStyle(count > Self.limit ? PlugTokens.Color.alert600 : PlugTokens.Color.ink600)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel(count > Self.limit ? "\(count) of \(Self.limit)" : "\(Self.limit - count) characters left")
    }

    private func sent(_ status: String) -> Bool {
        messages.contains { $0.senderRole == myRole && $0.kind == .arrivalStatus && $0.body == status }
    }

    @ViewBuilder
    private var arrivalButtons: some View {
        Button("On my way") {
            Task { await send(kind: .arrivalStatus, body: "on_my_way") }
        }
        .buttonStyle(PlugButtonStyle(kind: .outline))
        .disabled(sending || sent("on_my_way"))
        Button("I’m here") {
            Task { await send(kind: .arrivalStatus, body: "arrived") }
        }
        .buttonStyle(PlugButtonStyle(kind: .outline))
        .disabled(sending || sent("arrived"))
    }

    private func messageRow(_ message: BookingMessage) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
            HStack(alignment: .firstTextBaseline) {
                Text(senderTitle(message.senderRole))
                    .plugText(.label)
                    .foregroundStyle(message.senderRole == myRole ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                Spacer(minLength: PlugTokens.Space.s2)
                Text(clock(message.createdAt))
                    .plugText(.caption)
                    .foregroundStyle(PlugTokens.Color.ink600)
            }
            switch message.kind {
            case .arrivalStatus:
                Label(arrivalText(message.body),
                      systemImage: message.body == "arrived" ? "mappin.circle.fill" : "figure.walk")
                    .plugText(.body).fontWeight(.medium)
                    .foregroundStyle(PlugTokens.Color.brandGreen)
            case .addressShare:
                Text("Shared address").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(verbatim: message.body).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = CalendarEventFile.mapsURL(for: message.body) {
                    Button { openURL(url) } label: {
                        Label("Open in Maps", systemImage: "map")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                }
            case .text:
                Text(verbatim: message.body).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, PlugTokens.Space.s4)
    }

    private func senderTitle(_ role: BookingMessage.SenderRole) -> String {
        if role == myRole { return "You" }
        return role == .customer ? "Customer" : "Provider"
    }

    private func arrivalText(_ body: String) -> String {
        switch body {
        case "on_my_way": return "On my way"
        case "arrived": return "I’m here"
        default: return body
        }
    }

    /// Returns the seconds to wait before the next read.
    @discardableResult
    private func loadMessages() async -> Int {
        do {
            let received = try await service.bookingMessages(requestId)
            guard !Task.isCancelled else { return 15 }
            // A read that started before a send finished must not drop the message just sent.
            messages = received + messages.filter { old in
                old.createdAt > (received.last?.createdAt ?? .distantPast) && !received.contains { $0.messageId == old.messageId }
            }
            unavailable = false
            loadFailed = false
            loaded = true
        } catch let api as APIError where api.code == "not_found" || api.code == "forbidden" {
            guard !Task.isCancelled else { return 15 }
            unavailable = true
            loadFailed = false
        } catch {
            guard !Task.isCancelled else { return 15 }
            loadFailed = true
            if let api = error as? APIError, api.code == "rate_limited" { return max(60, api.retryAfterSeconds ?? 0) }
        }
        return 15
    }

    @discardableResult
    private func send(kind: BookingMessage.Kind, body: String) async -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !trimmed.isEmpty, trimmed.unicodeScalars.count <= Self.limit else { return false }
        if pendingAttempt?.kind != kind || pendingAttempt?.body != trimmed {
            pendingAttempt = (kind, trimmed, UUID().uuidString)
        }
        guard let attempt = pendingAttempt else { return false }
        sending = true
        sendError = nil
        defer { sending = false }
        do {
            let created = try await service.sendBookingMessage(requestId, kind: attempt.kind, body: attempt.body, key: attempt.key)
            pendingAttempt = nil
            if !messages.contains(where: { $0.messageId == created.messageId }) {
                messages.append(created)
            }
            return true
        } catch let api as APIError where api.code == "validation_failed" || api.code == "conflict" {
            pendingAttempt = nil
            sendError = api.code == "conflict" ? "This booking can’t take messages right now."
                : "Check your message and try again."
            return false
        } catch {
            sendError = "Couldn’t send. Try again."
            return false
        }
    }
}
