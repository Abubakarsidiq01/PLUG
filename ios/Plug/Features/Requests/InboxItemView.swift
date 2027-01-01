import SwiftUI

// MARK: - Shared pieces

extension InboxItem {
    var budgetText: String { budgetCents.map { "Budget \(money($0, currency))" } ?? "No budget set" }
    var neededText: String { neededBy.map { "Needed by \(clock($0))" } ?? "As soon as possible" }
    var statusTitle: String {
        switch status {
        case .open: return "New"
        case .offered: return "Offer sent"
        case .declined: return "Declined"
        case .expired: return "Missed"
        case .selected: return "Chosen"
        case .confirmed: return "Confirmed"
        case .notChosen: return "Not chosen"
        case .closed: return "Closed"
        }
    }
}

/// The clock alone today, the day too otherwise.
func clock(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
}

/// Day, date, local time, and short time zone so overnight deadlines and bookings are unambiguous.
private func fullMoment(_ date: Date) -> String {
    let day = date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    if let zone = TimeZone.current.abbreviation(for: date) {
        return "\(day) \(zone)"
    }
    return day
}

/// A small hairline tag; filled green only for the two states that need the provider.
private struct StatusTag: View {
    let item: InboxItem
    let notVerified: Bool
    var body: some View {
        let strong = [.open, .selected].contains(item.status)
        let shape = RoundedRectangle(cornerRadius: PlugTokens.Radius.badge, style: .continuous)
        Text(notVerified ? "Not verified" : item.statusTitle).plugText(.label)
            .foregroundStyle(strong ? PlugTokens.Color.paper : notVerified ? PlugTokens.Color.ink600 : PlugTokens.Color.ink900)
            .padding(.horizontal, PlugTokens.Space.s2).padding(.vertical, PlugTokens.Space.s1)
            .background(strong ? PlugTokens.Color.brandGreen : Color.clear, in: shape)
            .overlay { if !strong { shape.strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule) } }
            .fixedSize()
    }
}

/// The server's deadline, counted down each second; shows "Deadline passed" once time runs out.
/// VoiceOver hears the clock time once, not a number changing every second.
private struct Countdown: View {
    let until: Date
    let verb: String
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = until.timeIntervalSince(context.date)
            if left > 0 {
                Label("\(Duration.seconds(Int(left.rounded(.up))).formatted(.time(pattern: .minuteSecond))) left to \(verb)",
                      systemImage: "timer")
                    .plugText(.bodySmall).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .accessibilityLabel("\(verb.capitalized) by \(fullMoment(until))")
            } else {
                Label("Deadline passed", systemImage: "clock.badge.exclamationmark")
                    .plugText(.bodySmall).fontWeight(.semibold)
                    .foregroundStyle(PlugTokens.Color.alert600)
                    .accessibilityLabel("Deadline passed. \(verb.capitalized) was due by \(fullMoment(until))")
            }
        }
    }
}

struct InboxRow: View {
    let item: InboxItem
    let notVerified: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                let titleLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: PlugTokens.Space.s2))
                titleLayout {
                    // Untrusted display text: a plain String, never markup.
                    Text(verbatim: item.serviceName).plugText(.title3)
                        .fixedSize(horizontal: false, vertical: true)
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    StatusTag(item: item, notVerified: notVerified)
                }
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text(item.budgetText)
                    Text(item.neededText)
                    Text("\(distance(item.distanceM)) away")
                }
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
                if item.status == .open { Countdown(until: item.respondBy, verb: "reply") }
                if item.status == .selected, let reservation = item.reservation {
                    Countdown(until: reservation.deadline(startsAt: item.offer?.availableAt), verb: "confirm")
                }
            }
            .multilineTextAlignment(.leading)
            Image(systemName: "chevron.right").font(.system(size: PlugTokens.TypeSize.label, weight: .medium))
                .foregroundStyle(PlugTokens.Color.brandGreen).accessibilityHidden(true)
        }
        .foregroundStyle(PlugTokens.Color.ink900)
        .padding(.vertical, PlugTokens.Space.s4)
        .frame(minHeight: PlugTokens.minTouchTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - One matched request

struct InboxItemView: View {
    @ObservedObject var model: InboxModel
    let matchId: String
    @State private var draft = OfferDraft(start: Date())
    @State private var showErrors = false
    @State private var prepared = false
    @State private var declining = false
    @State private var releasing = false
    @State private var toast: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                if let item = model.item(matchId) {
                    header(item)
                    if let error = model.errorMessage {
                        PlugNotice(message: error, tone: .alert, actionTitle: "Try again", actionDisabled: model.isWorking) {
                            Task { await model.load() }
                        }
                    }
                    if model.endedBookings.contains(item.matchId) {
                        PlugNotice(message: Reservation.endedLine).accessibilityIdentifier("booking-ended")
                    }
                    state(item)
                    if let client = model.service as? RequestService {
                        SafetyControl(service: client, reference: item.matchId)
                    }
                } else if model.availability == .unknown || model.isWorking {
                    PlugLoadingRows()
                } else {
                    PlugNotice(title: "Not in your inbox", message: "This request is no longer in your inbox. Go back and refresh.")
                }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(PlugTokens.Color.paper)
        .navigationTitle("Request")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
            }
        }
        .refreshable { await model.load() }
        .plugToast($toast)
        .tint(PlugTokens.Color.ink900)
        .onAppear(perform: prepare)
        // An alert can open this page before the inbox has loaded; prepare() sets the time only once.
        .onChange(of: model.items) { _, _ in prepare() }
    }

    private func prepare() {
        guard !prepared, let item = model.item(matchId) else { return }
        prepared = true
        // Half an hour out on a five-minute mark, never past what the server accepts.
        let now = Date()
        let soon = now.addingTimeInterval(30 * 60)
        let rounded = Date(timeIntervalSinceReferenceDate: (soon.timeIntervalSinceReferenceDate / 300).rounded(.up) * 300)
        draft.start = max(OfferDraft.earliestStart(now: now), min(rounded, OfferDraft.latestStart(neededBy: item.neededBy, now: now)))
    }

    private func header(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            let tagLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2))
                : AnyLayout(HStackLayout())
            tagLayout { Overline("A request near you"); if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }; StatusTag(item: item, notVerified: model.isNotVerified(item)) }
            Text(verbatim: item.serviceName).plugText([.offered, .selected, .confirmed].contains(item.status) ? .title : .hero)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if item.status == .open { Countdown(until: item.respondBy, verb: "reply") }
            VStack(spacing: 0) {
                PlugDivider()
                valueRow("Budget", item.budgetCents.map { money($0, item.currency) } ?? "No budget set")
                valueRow("When", item.neededBy.map { "By \(clock($0))" } ?? "As soon as possible")
                valueRow("Distance", "\(distance(item.distanceM)) from your base")
                valueRow("Sent to you", clock(item.notifiedAt), last: true)
            }
            if !model.isNotVerified(item) {
                caption(item.status == .confirmed
                    ? "Confirmed booking. Keep coordination details inside your booking agreement."
                    : "You see what they need, not who they are or where they are.")
            }
        }
    }

    @ViewBuilder private func state(_ item: InboxItem) -> some View {
        switch item.status {
        case .open: composer(item); declineSection(item)
        case .offered:
            if let offer = item.offer { sentOffer(offer, title: nil,
                line: "If they choose it, you confirm it here.") }
        case .declined:
            PlugNotice(title: "You declined", message: "Declining is free. It never counts against you.")
        case .expired:
            PlugNotice(
                title: "Missed",
                message: "The time to reply ran out before you answered.",
                detail: "Reply deadline: \(fullMoment(item.respondBy))"
            )
        case .selected: selected(item)
        case .confirmed:
            if let reservation = item.reservation { booking(reservation, offer: item.offer, confirmed: true, notVerified: model.isNotVerified(item), requestId: item.requestId) }
            if let live = model.service as? RequestService {
                BookingCoordinationCard(requestId: item.requestId, service: live, myRole: .provider, isPortal: true,
                                        readOnly: model.isNotVerified(item))
            }
            if let offer = item.offer { sentOffer(offer, title: "Your offer", line: nil, showExpiry: false) }
        case .notChosen:
            PlugNotice(
                title: "Not chosen",
                message: notChosenLine(item),
                detail: notChosenDetail(item)
            )
            if let offer = item.offer { sentOffer(offer, title: "Your offer", line: nil) }
        case .closed:
            PlugNotice(title: "Closed", message: item.reservation?.status == .canceled
                       ? "They canceled the request. Nothing is booked."
                       : "The request was canceled or ended before it was settled. This doesn’t count against you.")
        }
    }

    private func notChosenLine(_ item: InboxItem) -> String {
        switch item.reservation?.status {
        case .released: return "You said you couldn’t make it. Nothing is booked."
        case .timedOut: return "The time to confirm ran out. Nothing is booked."
        default: return "They chose another offer, or your offer ended."
        }
    }

    private func notChosenDetail(_ item: InboxItem) -> String? {
        guard let reservation = item.reservation, reservation.status == .timedOut else { return nil }
        return "Confirm deadline: \(fullMoment(reservation.confirmBy))"
    }

    // MARK: Composer

    private func composer(_ item: InboxItem) -> some View {
        let now = Date()
        let earliest = OfferDraft.earliestStart(now: now)
        let latest = OfferDraft.latestStart(neededBy: item.neededBy, now: now)
        let errors = showErrors ? draft.errors(for: item, now: now).merging(model.fieldErrors) { local, _ in local }
            : model.fieldErrors
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            Text("Send an offer").plugText(.title)
            PlugTextField(title: "Your price in dollars", text: $draft.price, error: errors[.price])
                .keyboardType(.decimalPad)
                .onChange(of: draft.price) { _, _ in model.clearFieldError(.price) }
                .accessibilityIdentifier("offer-price")
            if latest > earliest {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    DisclosureGroup {
                        DatePicker("Start time", selection: $draft.start, in: earliest...latest,
                                   displayedComponents: [.date, .hourAndMinute])
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .onChange(of: draft.start) { _, _ in model.clearFieldError(.start) }
                            .accessibilityIdentifier("offer-start-picker")
                    } label: {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                            Text("Start time").plugText(.label)
                            Text(draft.start.formatted(date: .abbreviated, time: .shortened))
                                .plugText(.body).fontWeight(.semibold)
                        }
                        .foregroundStyle(PlugTokens.Color.ink950)
                        .frame(minHeight: PlugTokens.minTouchTarget, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .tint(PlugTokens.Color.brandGreen)
                    .accessibilityIdentifier("offer-start")
                    if let error = errors[.start] { fieldError(error) }
                }
            } else {
                fieldError(latest > now ? OfferDraft.windowError : "Their time has passed, so a start time can’t be offered.")
            }
            noteField(errors[.note])
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let ranOut = item.respondBy <= context.date
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    if ranOut { PlugNotice(title: "Time to reply ran out", message: "This request no longer takes offers.") }
                    Button(model.isWorking ? "Sending…" : "Send offer") {
                        showErrors = true
                        guard draft.errors(for: item, now: Date()).isEmpty, let body = draft.body() else { return }
                        Task { if await model.send(item, body: body) { toast = "Offer sent" } }
                    }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .disabled(model.isWorking || latest <= earliest || ranOut)
                    .accessibilityIdentifier("offer-send")
                }
            }
            caption("Leave out phone numbers, emails, and links. Contact happens after booking.")
        }
        .plugCard()
    }

    private func noteField(_ error: String?) -> some View {
        OfferNoteField(note: $draft.note, error: error) {
            model.clearFieldError(.note)
        }
    }

    private func declineSection(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            PlugDivider().padding(.bottom, PlugTokens.Space.s4)
            Button("Decline this request") { declining = true }
                .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                .disabled(model.isWorking)
                .accessibilityIdentifier("inbox-decline")
            caption("Declining never counts against you.")
        }
        .confirmationDialog("Decline this request?", isPresented: $declining, titleVisibility: .visible) {
            ForEach(DeclineReason.allCases) { reason in
                Button(reason.title) { Task { await model.decline(item, reason: reason) } }
            }
            Button("Decline without a reason") { Task { await model.decline(item, reason: nil) } }
            Button("Keep it", role: .cancel) { }
        } message: {
            Text("A reason is optional. It is never shown to the person who asked.")
        }
    }

    // MARK: Offer and booking

    private func sentOffer(_ offer: ServiceOffer, title: String?, line: String?, showExpiry: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            if let title { Text(title).plugText(.title3) }
            // The price is the one thing only while the offer waits; elsewhere the title above it is.
            Text(money(offer.priceCents, offer.currency)).plugText(title == nil ? .hero : .title).monospacedDigit()
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.35)
            VStack(spacing: 0) {
                PlugDivider()
                valueRow("Start", showExpiry ? clock(offer.availableAt) : fullMoment(offer.availableAt),
                         last: !showExpiry && offer.note == nil)
                if showExpiry {
                    valueRow("Offer ends", clock(offer.expiresAt), last: offer.note == nil)
                }
            }
            if let note = offer.note {
                Text(verbatim: note).plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
            if let line { caption(line) }
        }
        .plugCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox-offer-sent")
    }

    private func booking(_ reservation: Reservation, offer: ServiceOffer?, confirmed: Bool, notVerified: Bool = false, requestId: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if notVerified {
                Text("Not verified").plugText(.hero).foregroundStyle(PlugTokens.Color.ink600)
            } else if confirmed {
                Label { Text("You confirmed") } icon: { DrawnCheck(size: 22, circled: true) }
                    .plugText(.title3).foregroundStyle(PlugTokens.Color.brandGreen)
                Text("Booked").plugText(.hero)
            } else {
                Overline("They chose your offer")
                Text("Can you make it?").plugText(.hero)
            }
            if let offer, !confirmed {
                valueRow("Agreed price", money(offer.priceCents, offer.currency), last: true)
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text("Booking reference").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(reservation.bookingRef).plugDisplay(PlugTokens.TypeSize.title1, weight: 500).monospaced().kerning(4)
                    .accessibilityLabel(reservation.bookingRef.map(String.init).joined(separator: " "))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("booking-ref")
            if confirmed {
                VStack(spacing: 0) {
                    PlugDivider()
                    if let offer {
                        valueRow("Agreed price", money(offer.priceCents, offer.currency))
                        valueRow("Start", fullMoment(offer.availableAt))
                    }
                    if let confirmedAt = reservation.confirmedAt {
                        valueRow("Confirmed at", fullMoment(confirmedAt))
                    }
                    if !notVerified { valueRow("Location", "Coordinate below", last: true) }
                }
                if let live = model.service as? RequestService, let offer, let requestId {
                    BookingOutcomeCard(requestId: requestId, service: live, availableAt: offer.availableAt) { model.note($0, for: requestId) }
                }
                caption("Both of you can quote this reference.")
            } else {
                VStack(spacing: 0) {
                    PlugDivider()
                    valueRow("Confirm by", fullMoment(reservation.deadline(startsAt: offer?.availableAt)), last: true)
                }
                Countdown(until: reservation.deadline(startsAt: offer?.availableAt), verb: "confirm")
                Text("Nothing is booked until you confirm.").plugText(.body).fontWeight(.medium)
            }
        }
        .plugCard()
    }

    private func selected(_ item: InboxItem) -> some View {
        PlaceAnswerClock(deadline: item.reservation?.deadline(startsAt: item.offer?.availableAt)) { now in
        let ranOut = item.reservation.map { $0.deadline(startsAt: item.offer?.availableAt) <= now } ?? false
        // The server still takes a release after the start, until confirm_by.
        let releaseClosed = item.reservation.map { $0.confirmBy <= now } ?? false
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if let reservation = item.reservation { booking(reservation, offer: item.offer, confirmed: false) }
            Button(model.isWorking ? "Confirming…" : "Confirm") { Task { await model.answer(item, .confirm) } }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .disabled(model.isWorking || ranOut)
                .accessibilityIdentifier("inbox-confirm")
            Button("Can’t make it") { releasing = true }
                .buttonStyle(PlugButtonStyle(kind: .outline))
                .disabled(model.isWorking || releaseClosed)
                .accessibilityIdentifier("inbox-release")
                .confirmationDialog("Release this booking?", isPresented: $releasing, titleVisibility: .visible) {
                    Button("I can’t make it", role: .destructive) { Task { await model.answer(item, .release) } }
                    Button("Keep it", role: .cancel) { }
                } message: {
                    Text("They can choose another offer, if one is left.")
                }
            if let offer = item.offer { sentOffer(offer, title: "Your offer", line: nil) }
        }
        }
    }

    private func fieldError(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle")
            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct OfferNoteField: View {
    @Binding var note: String
    let error: String?
    let onChange: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            HStack {
                Text("Note (optional)").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Spacer()
                Text("\(note.count)/\(OfferDraft.noteLimit)").plugText(.label).monospacedDigit()
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .accessibilityLabel("\(OfferDraft.noteLimit - note.count) characters left")
            }
            TextField("", text: $note, axis: .vertical)
                .plugText(.body).lineLimit(2...4)
                .padding(PlugTokens.Space.s4)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                    .strokeBorder(error != nil && !focused ? PlugTokens.Color.alert600
                                  : focused ? PlugTokens.Color.brandGreen : PlugTokens.Color.ruleControl,
                                  lineWidth: focused ? PlugShape.focusRule : PlugShape.rule))
                .focused($focused)
                .onChange(of: note) { _, value in
                    if value.count > OfferDraft.noteLimit { note = String(value.prefix(OfferDraft.noteLimit)) }
                    onChange()
                }
                .accessibilityLabel("Note (optional)")
                .accessibilityIdentifier("offer-note")
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
