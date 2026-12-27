import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

extension AskView {
    /// Keep the action and location disclosure together when composing an ask.
    var composer: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s1) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.medium))
                    .foregroundStyle(textFocused ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                    .padding(.trailing, PlugTokens.Space.s1)
                    .accessibilityHidden(true)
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
                                    if index > 0 { PlugDivider().padding(.horizontal, PlugTokens.Space.s3) }
                                    Button {
                                        voice.stop()
                                        textFocused = false
                                        liveSelection = match
                                    } label: {
                                        HStack(spacing: PlugTokens.Space.s3) {
                                            SymbolTile(name: PlaceKind.resolve(item.name).rawValue, size: 38)
                                            Text(match.topic.map { item.name + ", " + $0.label } ?? item.name)
                                                .plugText(.body).fontWeight(.medium)
                                                .foregroundStyle(PlugTokens.Color.ink900)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.footnote.weight(.medium))
                                                .foregroundStyle(PlugTokens.Color.brandGreen)
                                                .accessibilityHidden(true)
                                        }
                                        .padding(.horizontal, PlugTokens.Space.s3)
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
                if model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !sending {
                    caption("Describe what you need first")
                }
                if !model.text.isEmpty || textFocused || sending || location.errorMessage != nil {
                    if let note = voice.message { caption(note) }
                    if showValidation, let error = model.textError { fieldError(error) }
                    locationNote
                } else if location.isWorking { ProgressView() }
            }
        }
    }

    /// The examples and places while nothing is being asked.
    var discovery: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            if !stillAsking {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    // (title, symbol, its example asks, test identifier).
                    let categories = [("Haircuts", "scissors", Example.hairBeauty, "ask-example-barber"),
                                      ("Repairs", "wrench.and.screwdriver.fill", Example.homeHelp, "ask-example-home"),
                                      ("Cleaning", "sparkles", ["House cleaning on Saturday morning", "Clean my apartment today"], "ask-example-cleaning"),
                                      ("Tech", "laptopcomputer", Example.tech, "ask-example-tech")]
                    // Four across, two at accessibility sizes. Not a lazy grid: a lazy one drops tiles
                    // out of view, and the tests find them by id.
                    let columns = typeSize.isAccessibilitySize ? 2 : 4
                    Grid(alignment: .topLeading, horizontalSpacing: PlugTokens.Space.s3, verticalSpacing: PlugTokens.Space.s4) {
                        ForEach(0..<(categories.count / columns), id: \.self) { row in
                            GridRow {
                                ForEach(0..<columns, id: \.self) { column in categoryTile(categories[row * columns + column]) }
                            }
                        }
                    }
                }
                PlaceDirectory(service: service as? RequestService,
                               nearby: browseNearby && location.location != nil && !location.isStale() && !nearbySearch.isSearching
                                    ? Array(nearbySearch.places.prefix(3)) : [],
                               openNearby: { sheet = .nearby($0) },
                               select: { liveSelection = $0 }, places: $directory, saved: $savedPlaces)
            }
            // The one provider entry on Home; Profile has the other.
            VStack(spacing: 0) {
                PlugDivider()
                PlugRow(title: provider == nil ? "Offer your services" : "Your services",
                        subtitle: "Get requests from people nearby and send offers.", showsChevron: true,
                        action: { offeringService = true }, leading: { SymbolTile(name: "briefcase.fill") })
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("offer-service")
                PlugDivider()
            }
        }
        .foregroundStyle(PlugTokens.Color.ink900)
    }

    /// Each shortcut opens a sheet for review before sending.
    func categoryTile(_ category: (String, String, [String], String)) -> some View {
        let open = {
            guard !model.isWorking else { return }
            tileTaps += 1
            voice.stop()
            sheet = .examples(title: category.0, asks: category.2)
        }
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
            .accessibilityHint("Opens example asks. Nothing is sent until you ask.")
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
                .lineLimit(1)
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
            ? "This cancels your appointment with the provider."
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

    var voiceButton: some View {
        Button { voice.toggle() } label: {
            Image(systemName: voice.isListening ? "mic.fill" : "mic")
                .font(.body)
                .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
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
            Label("Asking near: \(label)", systemImage: "location.fill")
                .plugText(.caption).foregroundStyle(PlugTokens.Color.ink900)
                .accessibilityIdentifier("request-location-ready")
        } else if location.errorMessage != nil {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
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
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                caption(location.isWorking ? "Finding your approximate location…"
                        : "PLUG sends your approximate location only when you ask.")
                if !location.isWorking {
                    Button("Enter address") { showArea = true }
                        .buttonStyle(RequestTextActionStyle())
                        .disabled(model.isWorking)
                }
            }
        }
    }
}
