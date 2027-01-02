import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// Generates a portable `.ics` calendar file so confirmed bookings can be added without a permission prompt.
struct CalendarEventFile: Transferable {
    let reservation: Reservation
    let offer: ServiceOffer
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .calendarEvent) { event in
            Data(event.icsString.utf8)
        }
        .suggestedFileName("plug-booking.ics")
    }

    var icsString: String {
        let now = Self.icsDate(Date())
        let start = Self.icsDate(offer.availableAt)
        let summary = Self.escape("\(offer.serviceName) — \(name)")
        let description = Self.escape("Booking reference: \(reservation.bookingRef)\nPrice: \(money(offer.priceCents, offer.currency))")
        var lines = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//PLUG//Bookings//EN",
            "BEGIN:VEVENT",
            "UID:\(reservation.reservationId)@plug.app",
            "DTSTAMP:\(now)",
            "DTSTART:\(start)",
            "SUMMARY:\(summary)",
            "DESCRIPTION:\(description)"
        ]
        // Without the provider's own estimate the event has no end, never an invented one.
        if let minutes = offer.estimatedDurationM {
            lines.append("DTEND:\(Self.icsDate(offer.availableAt.addingTimeInterval(TimeInterval(minutes * 60))))")
        }
        if let address = offer.place?.address {
            lines.append("LOCATION:\(Self.escape(address))")
        }
        lines.append("END:VEVENT")
        lines.append("END:VCALENDAR")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func icsDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    static func mapsURL(for query: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#;")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://maps.apple.com/?q=\(encoded)")
    }

    private static func escape(_ value: String) -> String {
        let normalized = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
        return String(normalized.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\t" })
    }
}

/// Verified completion prompt shared by customer and provider confirmed booking cards.
/// Hides cleanly when a legacy booking is not enrolled (`404`).
struct BookingOutcomeCard: View {
    let requestId: String
    let service: RequestService
    let availableAt: Date
    var onOutcome: (BookingOutcome) -> Void = { _ in }
    @State private var outcome: BookingOutcome?
    @State private var busy = false
    @State private var error: String?
    @State private var loadFailed = false
    @State private var attempt = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        // A stack stays in the layout while empty, so the loading task still runs.
        VStack(alignment: .leading, spacing: 0) {
            if loadFailed, outcome == nil {
                PlugNotice(message: "Unable to connect. Try again when you are online.", tone: .alert, actionTitle: "Try again") {
                    attempt += 1
                }
                .accessibilityIdentifier("booking-outcome-error")
            }
            if let outcome, outcome.state != .scheduled {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    Text(heading(outcome)).plugText(.title3).foregroundStyle(PlugTokens.Color.ink900)
                    Text(summary(outcome)).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                    if let error {
                        Text(error).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                    }
                    if outcome.state != .completed && (outcome.response == nil || outcome.response == .working) {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: PlugTokens.Space.s2) {
                            ForEach(BookingOutcome.Choice.allCases) { choice in
                                Button(choice.title) { Task { await send(choice) } }
                                    .buttonStyle(PlugButtonStyle(kind: choice == .completed ? .primary : .outline))
                                    .disabled(busy)
                                    .accessibilityIdentifier("outcome-\(choice.rawValue)")
                            }
                        }
                    }
                }
                .padding(.top, PlugTokens.Space.s2)
                .accessibilityIdentifier("booking-outcome")
            }
        }
        .task(id: "\(requestId)-\(availableAt.timeIntervalSince1970)-\(phase == .active)-\(attempt)") {
            guard phase == .active else { return }
            let wait = availableAt.timeIntervalSinceNow
            if wait > 0 { do { try await Task.sleep(for: .seconds(wait)) } catch { return } }
            await load()
        }
    }

    private func load() async {
        do {
            let latest = try await service.outcome(requestId)
            // An answer being sent is newer than this read.
            guard !Task.isCancelled, !busy else { return }
            outcome = latest
            if let latest { onOutcome(latest) }
            loadFailed = false
        } catch {
            if !Task.isCancelled { loadFailed = true }
        }
    }

    private func heading(_ outcome: BookingOutcome) -> String {
        switch outcome.state {
        case .completed: return "Verified complete"
        case .disputed: return "Issue reported"
        case .working: return outcome.response == .completed ? "Waiting for the other side" : "Still in progress"
        case .awaiting: return "Did this appointment happen?"
        case .scheduled: return "Scheduled"
        }
    }

    private func summary(_ outcome: BookingOutcome) -> String {
        switch outcome.state {
        case .completed: return "Completion is verified and counted in provider history."
        case .disputed: return "Marked for review. It won't be counted as completed automatically."
        case .working:
            return outcome.response == .completed
                ? "Your confirmation is saved. Waiting for the other participant to confirm."
                : "Update this once the appointment finishes."
        case .awaiting:
            return outcome.bothRequired
                ? "Both participants confirm completion before it counts toward provider reputation."
                : "Confirm how it went before it counts toward provider reputation."
        case .scheduled: return ""
        }
    }

    private func send(_ choice: BookingOutcome.Choice) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let saved = try await service.submitOutcome(requestId, response: choice)
            outcome = saved
            onOutcome(saved)
        } catch {
            self.error = "Couldn't save your response. Refresh and try again."
        }
    }
}
