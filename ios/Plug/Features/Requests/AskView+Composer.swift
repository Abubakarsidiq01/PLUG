import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

extension AskView {
    /// Keep the action and location disclosure together when composing an ask.
    var composer: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
        let large = typeSize.isAccessibilitySize
        // At accessibility sizes the words take the full width and the controls sit below them.
        let field = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .center, spacing: PlugTokens.Space.s1))
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            field {
                if !large {
                    Image(systemName: "magnifyingglass")
                        .font(.body.weight(.medium))
                        .foregroundStyle(textFocused ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                        .padding(.trailing, PlugTokens.Space.s1)
                        .accessibilityHidden(true)
                }
                ZStack(alignment: .topLeading) {
                    // This placeholder wraps at large sizes and meets the contrast floor.
                    if model.text.isEmpty {
                        Text("Describe what you need").plugText(.body)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    TextField("", text: $model.text, axis: .vertical)
                        .plugText(.body)
                        .lineLimit(1...5).focused($textFocused)
                        .tint(PlugTokens.Color.brandGreen)
                }
                .padding(.vertical, PlugTokens.Space.s4)
                .frame(maxWidth: .infinity, minHeight: PlugShape.buttonHeight, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { if !model.isWorking { textFocused = true } }
                .accessibilityLabel("What do you need?")
                .accessibilityIdentifier("request-text")
                .disabled(model.isWorking)
                // A rejected draft stays editable until the customer clears it.
                if !model.text.isEmpty && !model.isWorking {
                    Button { voice.stop(); model.text = ""; textFocused = true } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .frame(minWidth: PlugTokens.minTouchTarget, minHeight: PlugTokens.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Clear")
                    .accessibilityIdentifier("request-clear")
                }
                voiceButton
            }
            .padding(.leading, PlugTokens.Space.s4)
            .padding(.trailing, PlugTokens.Space.s2)
            .background(PlugTokens.Color.card, in: shape)
            .opacity(sending ? 0.55 : 1)
            .scaleEffect(sending && !reduceMotion ? 0.98 : 1, anchor: .bottom)
            .animation(.plugSheet(reduceMotion: reduceMotion), value: sending)
            .overlay(shape.strokeBorder(textFocused ? PlugTokens.Color.brandGreen : PlugTokens.Color.ruleControl,
                                        lineWidth: textFocused ? PlugShape.focusRule : PlugShape.rule))
            .animation(reduceMotion ? nil : .easeOut(duration: PlugTokens.Motion.fast), value: textFocused)
            Group {
                if !model.text.isEmpty && !sending && model.text.count <= KnowBefore.maxPlace {
                    let query = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !query.isEmpty {
                        let matches = LiveSelection.matches(query, in: directory)
                        if !matches.isEmpty {
                            let panel = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(matches.prefix(3).enumerated()), id: \.element.id) { index, match in
                                    let item = match.place
                                    if index > 0 { PlugDivider().padding(.horizontal, PlugTokens.Space.s2) }
                                    Button {
                                        voice.stop()
                                        textFocused = false
                                        liveSelection = match
                                    } label: {
                                        HStack(spacing: PlugTokens.Space.s2) {
                                            SymbolTile(name: PlaceKind.resolve(item.name).rawValue, size: 40)
                                            Text(match.topic.map { item.name + ", " + $0.label } ?? item.name)
                                                .plugText(.body).fontWeight(.medium)
                                                .foregroundStyle(PlugTokens.Color.ink900)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.footnote.weight(.medium))
                                                .foregroundStyle(PlugTokens.Color.brandGreen)
                                                .accessibilityHidden(true)
                                        }
                                        .padding(.horizontal, PlugTokens.Space.s2)
                                        .padding(.vertical, PlugTokens.Space.s2)
                                        .frame(minHeight: PlugTokens.minTouchTarget)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("suggestion-" + item.placeId)
                                }
                            }
                            .background(PlugTokens.Color.card, in: panel)
                            .overlay(panel.strokeBorder(PlugTokens.Color.rule200, lineWidth: PlugShape.rule))
                        }
                    }
                }
                Button { ask() } label: {
                    // The words give way to a small progress while the ask goes out.
                    ZStack {
                        Text("Ask people nearby").opacity(sending ? 0 : 1)
                        if sending {
                            HStack(spacing: PlugTokens.Space.s2) {
                                ProgressView().tint(PlugTokens.Color.paper).controlSize(.small)
                                Text("Sending")
                            }
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 6)))
                        }
                    }
                    .animation(.plugSheet(reduceMotion: reduceMotion), value: sending)
                }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .accessibilityIdentifier("ask-submit")
                    .accessibilityLabel(sending ? "Sending" : "Ask people nearby")
                    .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || !model.canRetry || ((model.isWorking || location.isWorking) && !sending))
                    .allowsHitTesting(!sending)
                    .sensoryFeedback(.impact(weight: .medium), trigger: sending) { _, now in now }
                // With nothing typed, the Near you section states a location error instead.
                if let note = voice.message {
                    caption(note)
                    if voice.needsPermission { settingsButton }
                }
                if showsComposerNotes {
                    if showValidation, let error = model.textError { fieldError(error) }
                    locationNote
                } else if location.isWorking && !showsPlaces { ProgressView() }
            }
        }
    }

    /// The composer shows its own location note, errors included.
    var composing: Bool { !model.text.isEmpty || textFocused || sending }

    var showsComposerNotes: Bool { composing || (location.errorMessage != nil && !showsPlaces) }

    /// The examples and places while nothing is being asked.
    var discovery: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            if !stillAsking {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    caption("Try").accessibilityAddTraits(.isHeader)
                    // (title, symbol, its example asks, test identifier).
                    let categories = [("Haircuts", "scissors", Example.hairBeauty, "ask-example-barber"),
                                      ("Repairs", "wrench.and.screwdriver.fill", Example.homeHelp, "ask-example-home"),
                                      ("Cleaning", "sparkles", ["House cleaning on Saturday morning", "Clean my apartment today"], "ask-example-cleaning"),
                                      ("Tech", "laptopcomputer", Example.tech, "ask-example-tech")]
                    // Not lazy: a lazy grid drops tiles out of view, and the tests find them by id.
                    if typeSize.isAccessibilitySize {
                        VStack(spacing: 0) {
                            ForEach(categories, id: \.3) { category in
                                PlugDivider()
                                PlugRow(title: category.0, showsChevron: true, action: { openExamples(category) }) {
                                    SymbolTile(name: category.1, size: 48)
                                }
                                .disabled(model.isWorking)
                                .accessibilityHint(Self.examplesHint)
                                .accessibilityIdentifier(category.3)
                            }
                            PlugDivider()
                        }
                    } else {
                        HStack(alignment: .top, spacing: PlugTokens.Space.s2) {
                            ForEach(categories, id: \.3) { categoryTile($0) }
                        }
                    }
                }
                if showsPlaces {
                    HomeNearby(location: location, areaLabel: areaLabel,
                               errorShownAbove: composing && location.location == nil,
                               onSeeAll: { onSeeAllPlaces(location) }) { place in
                        guard !model.isWorking else { return }
                        voice.stop()
                        sheet = .nearby(place)
                    }
                }
                OfferServiceCard(service: service, provider: provider, isGuest: isGuest,
                                 actionIdentifier: "home-provider-action",
                                 onOpen: { voice.stop(); textFocused = false },
                                 onProviderChange: onProviderChange)
                    // An ask going out would remove this card and close its sheet.
                    .disabled(sending)
            }
        }
        .foregroundStyle(PlugTokens.Color.ink900)
    }

    /// True when the Places tab exists, so See all has somewhere to go.
    var showsPlaces: Bool { (service as? RequestService)?.client.environment.liveChecksEnabled == true }

    static let examplesHint = "Opens example asks. Nothing is sent until you ask."

    /// Each shortcut opens a sheet for review before sending.
    func openExamples(_ category: (String, String, [String], String)) {
        guard !model.isWorking else { return }
        tileTaps += 1
        voice.stop()
        sheet = .examples(title: category.0, asks: category.2)
    }

    func categoryTile(_ category: (String, String, [String], String)) -> some View {
        let open = { openExamples(category) }
        // The label sits outside the button and repeats its name, so the accessibility audit
        // reads the text against the cream, not against the art above it.
        return VStack(spacing: PlugTokens.Space.s2) {
            Button(action: open) {
                SymbolTile(name: category.1, size: 56)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlugPressStyle(scale: 0.97))
            .sensoryFeedback(.impact(weight: .light), trigger: tileTaps)
            .disabled(model.isWorking)
            .accessibilityLabel(category.0)
            .accessibilityIdentifier(category.3)
            .accessibilityHint(Self.examplesHint)
            Text(category.0).plugText(.bodySmall).fontWeight(.medium)
                .foregroundStyle(PlugTokens.Color.ink900)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .onTapGesture(perform: open)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    /// A sheet's ask goes out once the sheet has gone, through the same path as the home field:
    /// the same checks, the same approximate-location request and notice.
    func sendPendingAsk() {
        guard let text = pendingAsk else { return }
        pendingAsk = nil
        voice.stop()
        // After an explicit send, keep the attempted text through location fallback
        // and uncertain responses so a retry cannot post an unrelated older draft.
        model.text = text
        ask()
    }

    func submit(_ draft: String, near location: RequestLocation) {
        Task { @MainActor in
            guard model.text == draft else { return }
            await model.submit(location: location)
        }
    }

    var stillAsking: Bool { model.hasActiveAsk }
    /// The ask is on its way: submitting, or waiting for the location it needs first.
    var sending: Bool { (model.isWorking && !model.hasAsk) || locatingDraft != nil }

    /// Shown after swiping back from a request that is still asking people.
    var resumeCard: some View {
        VStack(spacing: 0) {
            PlugDivider()
            PlugRow(title: "Your ask is running", subtitle: model.askedText, showsChevron: true, action: { path = [.answer] })
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .accessibilityIdentifier("ask-resume")
            PlugDivider()
        }
    }

    func cancelTitle(_ request: ServiceRequest) -> String {
        switch request.status {
        case .confirmed: return "Cancel booking"
        case .userSelected: return "Withdraw request"
        default: return "Stop asking"
        }
    }

    func cancelButton(_ request: ServiceRequest) -> some View {
        let label: String
        if model.isCanceling {
            switch request.status {
            case .confirmed: label = "Canceling…"
            case .userSelected: label = "Withdrawing…"
            default: label = "Stopping…"
            }
        } else {
            label = cancelTitle(request)
        }
        return Button(label) {
            switch request.status {
            case .confirmed, .userSelected: cancellation = request
            default: cancel(request)
            }
        }
        .disabled(!model.canCancel)
    }

    func cancellationMessage(_ request: ServiceRequest) -> String {
        let serviceName = request.constraints.serviceName ?? "Service"
        let offer = model.offers.first { $0.offerId == request.reservation?.offerId }
        var summary = serviceName
        if let offer {
            summary += "\n" + offer.businessName + "\n" + moment(offer.availableAt)
            summary += "\n" + money(offer.priceCents, offer.currency)
        }
        if let reference = request.reservation?.bookingRef { summary += "\n" + reference }
        let effect = request.status == .confirmed
            ? "This cancels your appointment with the provider. Canceling 3 bookings in 30 days pauses new bookings."
            : "This closes your request before the provider confirms."
        return summary + "\n\n" + effect
    }

    // A poll can change the selected reservation while the confirmation is visible.
    func cancel(_ snapshot: ServiceRequest) {
        Task { @MainActor in
            guard let current = model.request, current.requestId == snapshot.requestId,
                  current.status == snapshot.status, current.reservation == snapshot.reservation else {
                toast = "Your request changed. Review it before canceling."
                return
            }
            await model.cancel()
        }
    }

    private var settingsButton: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
    }

    var voiceButton: some View {
        Button { voice.toggle() } label: {
            Image(systemName: voice.isListening ? "mic.fill" : "mic")
                .font(.body)
                .padding(.vertical, PlugTokens.Space.s2)
                .frame(minWidth: PlugTokens.minTouchTarget, minHeight: PlugTokens.minTouchTarget)
                .contentShape(Rectangle())
                .symbolEffect(.pulse, isActive: voice.isListening && !reduceMotion)
        }
        .buttonStyle(.plain)
        .frame(minWidth: PlugTokens.minTouchTarget, minHeight: PlugTokens.minTouchTarget)
        .foregroundStyle(voice.isListening ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink900)
        .disabled(model.isWorking || !voice.isAvailable)
        .accessibilityLabel(voice.isListening ? "Stop dictation" : "Ask by voice")
        .sensoryFeedback(.start, trigger: voice.isListening) { _, listening in listening }
    }

    func ask() {
        guard !sending, model.canRetry else { return }
        showValidation = true
        voice.stop()
        textFocused = false
        guard model.textError == nil else { return }
        if let located = location.location, !location.isStale() {
            submit(model.text, near: located)
        } else {
            locatingDraft = model.text
            location.useDeviceLocation()
            if let located = location.location, !location.isStale() {
                locatingDraft = nil
                submit(model.text, near: located)
            } else if location.errorMessage != nil {
                locatingDraft = nil
            }
        }
    }

    /// The approximate location is taken to list places near you and, when the person sends an
    /// ask, to reach people nearby. If it is denied or unavailable, typing an address keeps the
    /// product usable (§12.2 permission denied).
    @ViewBuilder var locationNote: some View {
        if let label = location.label, location.location != nil {
            Button { showArea = true } label: {
                HStack(spacing: PlugTokens.Space.s2) {
                    Label("Asking near: \(label)", systemImage: "location.fill")
                        .plugText(.caption).foregroundStyle(PlugTokens.Color.ink900)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: PlugTokens.Space.s2)
                    Text("Change").plugText(.label).foregroundStyle(PlugTokens.Color.brandGreen)
                }
                .frame(minHeight: PlugTokens.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sending)
            .accessibilityHint("Opens the search area")
            .accessibilityIdentifier("request-location-ready")
        } else if location.errorMessage != nil {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                if let error = location.errorMessage { fieldError(error) }
                AddressAutocompleteField(title: "Street address and city",
                                         location: location,
                                         fieldIdentifier: "request-address",
                                         disabled: model.isWorking)
                Button(location.isWorking ? "Checking address…" : "Use this address") {
                    showValidation = true
                    guard model.textError == nil else { return }
                    locatingDraft = model.text
                    Task {
                        await location.resolveAddress()
                        if location.errorMessage != nil { locatingDraft = nil }
                    }
                }
                .buttonStyle(AuthActionStyle())
                .disabled(!model.canRetry || location.isWorking || model.isWorking || location.address.isEmpty)
            }
        } else {
            caption(location.isWorking ? "Finding your approximate location…"
                    : "PLUG receives your approximate location only when you ask.")
        }
    }
}

/// Home's short list of the nearest places in the search area. The full list is the Places tab.
struct HomeNearby: View {
    @ObservedObject var location: RequestLocationModel
    let areaLabel: String
    /// The composer already states the location error.
    let errorShownAbove: Bool
    let onSeeAll: () -> Void
    let onOpen: (NearbyPlace) -> Void
    @StateObject private var search = PlaceSearch()
    @State private var loaded: RequestLocation?
    /// Set by a tap on the button, so VoiceOver hears how that tap ended and nothing else.
    @State private var announces = false
    @Environment(\.openURL) private var openURL
    private static let failedText = "Nearby places are unavailable. Use See all to search by name."
    private static let emptyText = "No places found nearby."

    private var near: RequestLocation? { location.isStale() ? nil : location.location }
    /// "you" for a device fix, the area's name for a chosen address.
    private var area: String { near != nil && location.fixedAt == nil ? areaLabel : "you" }

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    heading
                    Spacer(minLength: PlugTokens.Space.s2)
                    seeAll
                }
                VStack(alignment: .leading, spacing: 0) {
                    heading.fixedSize(horizontal: false, vertical: true)
                    seeAll
                }
            }
            if near == nil {
                locationPrompt
            } else if !search.places.isEmpty {
                VStack(spacing: 0) {
                    PlugDivider()
                    ForEach(Array(search.places.prefix(4).enumerated()), id: \.offset) { index, place in
                        NearbyPlaceRow(item: place) { onOpen(place) }
                            .accessibilityIdentifier("home-place-\(index)")
                        PlugDivider()
                    }
                }
                caption("Places and distances from Apple Maps.")
            } else if near != loaded || search.isSearching {
                caption("Finding places near \(area)\u{2026}")
            } else if search.failed {
                caption(Self.failedText)
            } else {
                caption(Self.emptyText)
            }
        }
        .task(id: near) {
            // Coming back to Home with the same area keeps its list; a failed or empty one is tried again.
            let target = near
            if target != loaded || search.places.isEmpty {
                loaded = target
                await search.load(near: target)
            }
            // A newer area took over, or there is none yet: that load announces instead.
            guard target != nil, target == loaded else { return }
            announce(!search.places.isEmpty ? "Showing places near \(area)" : search.failed ? Self.failedText : Self.emptyText)
        }
        .onChange(of: location.errorMessage) { _, _ in
            if let locationError { announce(locationError) }
        }
    }

    private func announce(_ message: String) {
        guard announces else { return }
        announces = false
        AccessibilityNotification.Announcement(message).post()
    }

    private var locationError: String? {
        guard location.errorMessage != nil else { return nil }
        // Not following the device means the last attempt was an address lookup.
        if !location.followsDeviceLocation { return "We could not set your area. Use the area button above to enter an address." }
        return location.accessOff ? "Location is off. Use the area button above to enter an address."
            : "Your location is unavailable. Use the area button above to enter an address."
    }

    private var heading: some View {
        Text("Near \(area)").plugText(.title2).foregroundStyle(PlugTokens.Color.ink900)
            .accessibilityAddTraits(.isHeader)
    }

    private var seeAll: some View {
        Button("See all", action: onSeeAll)
            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
            .accessibilityHint("Opens Places")
            .accessibilityIdentifier("home-see-all")
    }

    /// Only request a device fix after an explicit tap.
    @ViewBuilder private var locationPrompt: some View {
        if location.isWorking || (location.awaitingFix && location.errorMessage == nil) {
            caption("Finding places near you\u{2026}")
        } else {
            if let locationError {
                if !errorShownAbove { caption(locationError) }
            } else {
                caption("To browse nearby places, share your approximate location with Apple Maps.")
            }
            // With access off the tap could do nothing.
            if location.accessOff {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(PlugButtonStyle(kind: .secondary, fullWidth: false))
            } else {
                Button("Show places near me") {
                    announces = true
                    location.useDeviceLocation()
                }
                .buttonStyle(PlugButtonStyle(kind: .secondary, fullWidth: false))
                .accessibilityIdentifier("home-show-places")
            }
        }
    }
}
