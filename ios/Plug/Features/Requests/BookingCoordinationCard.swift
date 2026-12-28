import SwiftUI

/// Confirmed-booking coordination thread shared by customer and provider booking cards.
/// Degrades gracefully when messages are unavailable (e.g. non-portal or 404).
struct BookingCoordinationCard: View {
    let requestId: String
    let service: RequestService
    let myRole: BookingMessage.SenderRole
    let isPortal: Bool

    @State private var messages: [BookingMessage] = []
    @State private var unavailable = false
    @State private var sharingAddress = false
    @State private var addressDraft = ""
    @State private var messageDraft = ""
    @State private var sending = false
    @State private var sendError: String?
    @State private var loadFailed = false
    @State private var pendingAttempt: (kind: BookingMessage.Kind, body: String, key: String)?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if isPortal && !unavailable {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                        Text("Coordination").plugText(.title3).foregroundStyle(PlugTokens.Color.ink900)
                        Spacer(minLength: 0)
                        if !loadFailed {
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

                    if loadFailed {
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
                    } else {
                        Text("Share arrival updates, an address, or quick messages here.")
                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: PlugTokens.Space.s2) { arrivalButtons }
                        VStack(spacing: PlugTokens.Space.s2) { arrivalButtons }
                    }

                    DisclosureGroup("Share address", isExpanded: $sharingAddress) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                            PlugTextField(title: "Street address or meeting spot", text: $addressDraft)
                                .textContentType(.fullStreetAddress)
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
                            .disabled(sending || addressDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.top, PlugTokens.Space.s2)
                    }
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .tint(PlugTokens.Color.brandGreen)

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        PlugTextField(title: "Message", text: $messageDraft)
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
                        .disabled(sending || messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let sendError {
                        Text(sendError).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .plugCard()
                .accessibilityIdentifier("booking-coordination")
            }
        }
        .task(id: requestId) {
            guard isPortal else { return }
            await loadMessages()
        }
    }

    @ViewBuilder
    private var arrivalButtons: some View {
        Button("On my way") {
            Task { await send(kind: .arrivalStatus, body: "on_my_way") }
        }
        .buttonStyle(PlugButtonStyle(kind: .outline))
        .disabled(sending)
        Button("I’m here") {
            Task { await send(kind: .arrivalStatus, body: "arrived") }
        }
        .buttonStyle(PlugButtonStyle(kind: .outline))
        .disabled(sending)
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
                if let url = mapsURL(for: message.body) {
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
        .padding(.vertical, PlugTokens.Space.s3)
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

    private func mapsURL(for address: String) -> URL? {
        guard let encoded = address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              !encoded.isEmpty else { return nil }
        return URL(string: "https://maps.apple.com/?q=\(encoded)")
    }

    private func loadMessages() async {
        do {
            let received = try await service.bookingMessages(requestId)
            guard !Task.isCancelled else { return }
            messages = received
            unavailable = false
        } catch let api as APIError where api.code == "not_found" || api.code == "forbidden" {
            unavailable = true
        } catch {
            loadFailed = true
            return
        }
        loadFailed = false
    }

    @discardableResult
    private func send(kind: BookingMessage.Kind, body: String) async -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !trimmed.isEmpty, trimmed.unicodeScalars.count <= 500 else { return false }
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
