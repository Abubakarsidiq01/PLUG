import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// The Ask screen: the ask box first, one field for both kinds of ask, example asks as a small
/// service catalogue, and the answer states (working, offers, nobody answered, and the web answer).
/// The server decides the ask type, the counts, the labels and every value; this view renders.
struct AskView: View {
    @ObservedObject var model: RequestModel
    let provider: ProviderProfile?
    @StateObject private var location = RequestLocationModel()
    @StateObject private var workLocation = RequestLocationModel()
    @StateObject private var voice = VoiceDictation()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @FocusState private var textFocused: Bool
    @State private var locatingDraft: String?
    @State private var showValidation = false
    @State private var offeringService = false
    @State private var comparingOffers = false
    @State private var offerOrder = OfferOrder.soonest
    @State private var placeQuery = ""
    @State private var showArea = false
    @State private var browseNearby = false
    @StateObject private var nearbySearch = PlaceSearch()
    @State private var directory: [LivePlace] = []
    @State private var savedPlaces: Set<String> = []
    @State private var liveSelection: LiveSelection?
    @State private var selectedOffer: ServiceOffer?
    @State private var toast: String?
    @State private var cancellation: ServiceRequest?
    @Environment(\.dismiss) private var dismiss
    private let showingBooking: Bool
    @State private var ratingActive = false
    private enum OfferOrder: String, CaseIterable { case soonest = "Soonest first", suggested = "For you", price = "Lowest price", distance = "Closest" }
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var clearGlyph: CGFloat = PlugTokens.Layout.iconSmall
    @ScaledMetric(relativeTo: .body) private var thumbnailSize: CGFloat = 60
    /// Thumbnails grow with the text a little, never past 88pt.
    private var thumbnail: CGFloat { min(thumbnailSize, 88) }
    /// The answer is a pushed page, so the system back button and edge swipe both return home.
    @State private var path: [Page] = []
    private enum Page: Hashable { case answer }
    let service: RequestServing
    var isGuest: Bool = false
    let onProviderChange: (ProviderProfile) -> Void

    init(model: RequestModel, provider: ProviderProfile?, service: RequestServing,
         showingBooking: Bool = false, isGuest: Bool = false, onProviderChange: @escaping (ProviderProfile) -> Void) {
        self.model = model
        self.showingBooking = showingBooking
        self.provider = provider
        self.service = service
        self.isGuest = isGuest
        self.onProviderChange = onProviderChange
    }
    /// The one disclosure left from the preview: shown only where example (seed) offers appear.
    static let exampleNote = "Example offers can't be booked."
    @State private var tileTaps = 0
    /// Know before you go, or one category's example asks. A sheet sends its ask itself; nothing
    /// is put in the home field for the person to notice.
    @State private var sheet: AskSheet?
    @State private var pendingAsk: String?
    private enum AskSheet: Identifiable {
        case nearby(NearbyPlace), knowBefore, examples(title: String, asks: [String])
        var id: String {
            switch self {
            case .nearby(let place): return "nearby-\(place.name)-\(place.street ?? "")"
            case .knowBefore: return "know-before"
            case .examples(let title, _): return title
            }
        }
    }

    var body: some View {
        Group {
            if showingBooking {
                NavigationStack {
                    answerScreen.modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .topBarLeading) { dismiss() })
                }
            } else {
                askNavigation
            }
        }
        .alert(cancellation?.status == .confirmed ? "Cancel this booking?" : "Withdraw this request?",
               isPresented: Binding(get: { cancellation != nil }, set: { if !$0 { cancellation = nil } }),
               presenting: cancellation) { request in
            Button(cancelTitle(request), role: .destructive) { cancel(request) }
            Button(request.status == .confirmed ? "Keep booking" : "Keep request", role: .cancel) {}
        } message: { request in
            Text(cancellationMessage(request))
        }
    }

    private var shouldAnnounceAskSent: Bool {
        model.request?.clarification == nil && model.askQuestion == nil && model.hasActiveAsk
    }

    private var askNavigation: some View {
        NavigationStack(path: $path) {
            home
            .navigationDestination(for: Page.self) { _ in answerScreen }
            .onChange(of: model.hasAsk) { _, hasAsk in
                if hasAsk, path.isEmpty { path = [.answer] }
                if !hasAsk { path = [] }
            }
            .onChange(of: shouldAnnounceAskSent) { _, sent in
                if sent { toast = "Ask sent" }
            }
            .onChange(of: model.askId) { _, id in
                if id != nil, path.isEmpty { path = [.answer] }
            }
            .onChange(of: path) { _, pages in
                // Back from the answer. Anything finished is cleared; a request still asking
                // people keeps running and stays one tap away, never silently abandoned.
                guard pages.isEmpty, model.hasAsk, !model.hasActiveAsk else { return }
                model.startAgain()
                showValidation = false
            }
            .onChange(of: location.fixSequence) { _, _ in
                guard let draft = locatingDraft, let located = location.location, !location.isStale() else { return }
                locatingDraft = nil
                submit(draft, near: located)
            }
            // A later location update must never submit a replacement draft.
            .onChange(of: model.text) { _, text in
                if locatingDraft != text { locatingDraft = nil }
            }
            .onChange(of: location.errorMessage) { _, error in
                if error != nil { locatingDraft = nil }
            }
            .onChange(of: sheet?.id) { _, id in
                if id != nil { locatingDraft = nil }
            }
            .onChange(of: voice.transcript) { _, words in if !words.isEmpty { model.text = words } }
            .sheet(item: $sheet, onDismiss: sendPendingAsk) { shown in
                switch shown {
                case .nearby(let place):
                    NavigationStack {
                        KnowBeforeQuestion(place: place.label, mapItem: place.mapItem) { question in
                            pendingAsk = question
                            sheet = nil
                        }.modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .topBarLeading) { sheet = nil })
                    }
                case .knowBefore:
                    KnowBeforeSheet(location: location, liveService: service as? RequestService,
                                    initialQuery: placeQuery) { pendingAsk = $0 }
                case .examples(let title, let asks):
                    ExampleAskSheet(title: title, asks: asks) { pendingAsk = $0 }
                }
            }
            .sheet(isPresented: $offeringService) {
                ProviderOnboardingView(service: service, location: workLocation, current: provider, isGuest: isGuest) { profile in
                    offeringService = false
                    onProviderChange(profile)
                    toast = "Your provider profile is saved."
                }
            }
        }
        .tint(PlugTokens.Color.ink900)
        .sheet(item: $liveSelection, onDismiss: {
            if pendingAsk != nil { sendPendingAsk() }
            else if model.hasAsk { Task { await model.refresh() } }
        }) { selection in
            if let live = service as? RequestService {
                NavigationStack {
                    LiveChecksView(service: live, location: location, selection: selection,
                                   onOther: model.hasActiveAsk ? nil : { pendingAsk = $0; liveSelection = nil })
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { Button("Close") { liveSelection = nil } }
                            ToolbarItem(placement: .topBarTrailing) {
                                let id = selection.place.placeId
                                let saved = savedPlaces.contains(id)
                                Button {
                                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
                                        if saved { savedPlaces.remove(id) } else { savedPlaces.insert(id) }
                                    }
                                    UserDefaults.standard.set(Array(savedPlaces), forKey: bookmarkKey)
                                } label: {
                                    Image(systemName: saved ? "bookmark.fill" : "bookmark")
                                        .symbolEffect(.bounce, value: reduceMotion ? false : saved)
                                }.accessibilityLabel(saved ? "Remove saved place" : "Save place")
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $showArea) {
            SearchAreaSheet(
                location: location,
                browseNearby: $browseNearby,
                onBrowsePlaces: {
                    showArea = false
                    openPlaces()
                }
            )
        }
        .onChange(of: showArea) { _, open in
            if open { locatingDraft = nil }
        }
        .task(id: browseNearby ? location.location : nil) {
            guard browseNearby, let fix = location.location, !location.isStale() else { return }
            await nearbySearch.load(near: fix)
        }
        // Active means the Ask tab is on screen; attached to the stack, not a page in it.
        .task {
            if model.openAnswer { path = [.answer]; model.openAnswer = false }
            savedPlaces = Set(UserDefaults.standard.stringArray(forKey: bookmarkKey) ?? [])
            location.startFollowingIfAuthorized()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                location.startFollowingIfAuthorized()
            } else if phase == .background {
                location.pauseFollowing()
            }
        }
        .onDisappear {
            voice.stop()
            location.pauseFollowing()
        }
    }

    // MARK: 1. Ask

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    masthead
                    homeTitle
                    if !stillAsking { composer }
                    failure
                }
                if model.hasAsk { resumeCard }
                discovery
            }
            .padding(.horizontal, PlugTokens.Space.s6)
            .padding(.bottom, PlugTokens.Space.s8)
            .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
            .frame(maxWidth: .infinity)
            .foregroundStyle(PlugTokens.Color.ink900)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(PlugTokens.Color.paper)
        .overlay(alignment: .top) {
            GeometryReader { proxy in
                PlugTokens.Color.paper
                    .frame(height: proxy.safeAreaInsets.top)
                    .offset(y: -proxy.safeAreaInsets.top)
            }
            .allowsHitTesting(false)
        }
        .plugToast($toast)
        .onDisappear { textFocused = false }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { textFocused = false }
            }
        }
    }

    private var bookmarkKey: String {
        let client = service as? RequestService
        return "places." + (client?.client.environment.baseURL?.absoluteString ?? "") + "." + (client?.userId ?? "")
    }

    private var areaLabel: String {
        if !location.isStale() {
            if let area = location.areaName, !area.isEmpty {
                return area
            }
            if location.fixedAt == nil, let label = location.label, !label.isEmpty {
                return label
            }
        }
        return location.fixedAt == nil ? "Set location" : "Near me"
    }

    /// PLUG on cream.
    private var masthead: some View {
        // Wraps below the logotype when the area name does not fit beside it.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                PlugLogotype(size: 32)
                Spacer(minLength: PlugTokens.Space.s2)
                areaChip(lines: 1)
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                PlugLogotype(size: 32)
                areaChip(lines: 3)
            }
        }
        .padding(.top, PlugTokens.Space.s1)
    }

    private func areaChip(lines: Int) -> some View {
        Group {
            Button { showArea = true } label: {
                let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                HStack(spacing: PlugTokens.Space.s1 + 2) {
                    Image(systemName: "location.fill")
                        .font(.caption)
                        .foregroundStyle(PlugTokens.Color.brandGreen)
                    Text(areaLabel)
                        .plugText(.label).fontWeight(.medium)
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .lineLimit(lines)
                        // One line never truncates: ViewThatFits falls back to the wrapped layout instead.
                        .fixedSize(horizontal: lines == 1, vertical: true)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PlugTokens.Color.ink600)
                }
                .padding(.horizontal, PlugTokens.Space.s3)
                .frame(minHeight: PlugTokens.minTouchTarget - 6)
                .background(PlugTokens.Color.sunk, in: shape)
                .overlay(shape.strokeBorder(PlugTokens.Color.rule200, lineWidth: PlugShape.rule))
                .frame(minHeight: PlugTokens.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlugPressStyle())
            .disabled(sending)
        }
    }

    private var homeTitle: some View {
        Text(stillAsking ? "Your request" : "What do you need?")
            .plugText(.hero)
            .minimumScaleFactor(0.85)
            .foregroundStyle(PlugTokens.Color.ink900)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("ask-home-title")
    }

    /// Keep the action and location disclosure together when composing an ask.
    private var composer: some View {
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
                        if (matches.isEmpty && PlaceKind.resolve(query) != .place) || !matches.isEmpty {
                            let panel = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
                            VStack(alignment: .leading, spacing: 0) {
                                if matches.isEmpty && PlaceKind.resolve(query) != .place {
                                    Button { openPlaces(query) } label: {
                                        HStack(spacing: PlugTokens.Space.s3) {
                                            SymbolTile(name: PlaceKind.resolve(query).rawValue, size: 38)
                                            Text("Check this place")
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
                                }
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

    private func openPlaces(_ query: String = "") {
        voice.stop()
        textFocused = false
        placeQuery = KnowBefore.limited(query, to: KnowBefore.maxPlace)
        sheet = .knowBefore
    }

    /// The examples while nothing is being asked; offering a service is always here.
    private var discovery: some View {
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
                               search: { openPlaces() }, select: { liveSelection = $0 }, places: $directory, saved: $savedPlaces)
            }
            if provider == nil {
                VStack(spacing: 0) {
                    PlugDivider()
                    featureRow(art: "briefcase.fill", title: "Offer a service",
                               line: "Add your skills, hours and how far you travel.", id: "offer-service",
                               label: "Offer a service") {
                        offeringService = true
                    }
                    PlugDivider()
                }
            } else {
                Button { offeringService = true } label: {
                    HStack(spacing: PlugTokens.Space.s2) {
                        Image(systemName: "briefcase.fill")
                            .foregroundStyle(PlugTokens.Color.brandGreen)
                        Text("Your services")
                            .plugText(.bodySmall).fontWeight(.medium)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(PlugTokens.Color.brandGreen)
                    }
                    .padding(.horizontal, PlugTokens.Space.s4)
                    .frame(minHeight: PlugTokens.minTouchTarget)
                    .background(PlugTokens.Color.sunk, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                }
                .buttonStyle(PlugPressStyle())
                .disabled(model.isWorking)
            }
        }
        .foregroundStyle(PlugTokens.Color.ink900)
    }

    /// Each shortcut opens a sheet for review before sending.
    private func categoryTile(_ category: (String, String, [String], String)) -> some View {
        let open = {
            guard !model.isWorking else { return }
            tileTaps += 1
            voice.stop()
            if category.2.isEmpty { openPlaces() }
            else { sheet = .examples(title: category.0, asks: category.2) }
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

    /// A compact row: a small illustration tile, a serif title, one line, and a chevron. The
    /// tile sits beside the button, so the audit reads the words against the cream.
    private func featureRow(art: String, title: String, line: String, id: String,
                            label: String? = nil, hint: String = "",
                            action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
            SymbolTile(name: art, size: thumbnail)
                .onTapGesture { if !model.isWorking { action() } }
            Button(action: action) {
                HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                        Text(title).plugText(.title2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(line).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.footnote.weight(.medium))
                        .foregroundStyle(PlugTokens.Color.brandGreen)
                        .accessibilityHidden(true)
                }
                .multilineTextAlignment(.leading)
                .foregroundStyle(PlugTokens.Color.ink900)
                .frame(minHeight: thumbnail)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlugPressStyle())
            .disabled(model.isWorking)
            .accessibilityLabel(label ?? title)
            .accessibilityIdentifier(id)
            .accessibilityHint(hint)
        }
        .padding(.vertical, PlugTokens.Space.s4)
    }

    /// A sheet's ask goes out once the sheet has gone, through the same path as the home field:
    /// the same checks, the same approximate-location request and notice.
    private func sendPendingAsk() {
        guard let text = pendingAsk else { return }
        pendingAsk = nil
        voice.stop()
        // After an explicit send, keep the attempted text through location fallback
        // and uncertain responses so a retry cannot post an unrelated older draft.
        model.text = text
        ask()
    }

    private func submit(_ draft: String, near location: RequestLocation) {
        Task { @MainActor in
            guard model.text == draft else { return }
            await model.submit(location: location)
        }
    }

    private var stillAsking: Bool { model.hasActiveAsk }
    /// The ask is on its way: submitting, or waiting for the location it needs first.
    private var sending: Bool { (model.isWorking && !model.hasAsk) || locatingDraft != nil }

    /// Shown after swiping back from a request that is still asking people.
    private var resumeCard: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            Text(model.statusTitle)
                .plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text(model.askedText).plugText(.title).foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
            if let progress = model.request?.progress {
                PeopleProgress(contacted: progress.contacted, replied: progress.replied)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: PlugTokens.Space.s4) {
                    resumeAction.fixedSize(horizontal: true, vertical: false)
                    stopAction.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) { resumeAction; stopAction }
            }
            if model.request?.status == .canceled { caption("Stopped. You're free to ask again.") }
        }
        .plugCard()
    }

    private var resumeAction: some View {
        Button { path = [.answer] } label: {
            Text("Open this ask")
        }
        .buttonStyle(PlugButtonStyle(kind: .secondary, fullWidth: false))
        .accessibilityIdentifier("ask-resume")
    }

    @ViewBuilder private var stopAction: some View {
        if let request = model.request, request.status.canCancel {
            cancelButton(request)
                .buttonStyle(PlugPressStyle())
                .plugText(.action)
                .foregroundStyle(PlugTokens.Color.alert600)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .accessibilityIdentifier("ask-stop")
        }
    }

    private func cancelTitle(_ request: ServiceRequest) -> String {
        switch request.status {
        case .confirmed: return "Cancel booking"
        case .userSelected: return "Withdraw request"
        default: return "Stop asking"
        }
    }

    private func cancelButton(_ request: ServiceRequest) -> some View {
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

    private func cancellationMessage(_ request: ServiceRequest) -> String {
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
    private func cancel(_ snapshot: ServiceRequest) {
        Task { @MainActor in
            guard let current = model.request, current.requestId == snapshot.requestId,
                  current.status == snapshot.status, current.reservation == snapshot.reservation else {
                toast = "Your request changed. Review it before canceling."
                return
            }
            await model.cancel()
        }
    }

    private var voiceButton: some View {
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

    private func ask() {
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
    @ViewBuilder private var locationNote: some View {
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

    // MARK: 2 to 4. The answer

    private var answerScreen: some View {
        answerChrome(answerScroll)
            .sheet(item: $selectedOffer) { offer in
                OfferDetailView(offer: offer, budgetCents: model.request?.constraints.budgetCents, cached: model.isCached, service: service as? RequestService,
                                choice: model.request?.status == .ranked && offer.source != .seed
                                    ? (model.bookingUnavailable ? .unavailable : .available) : .none,
                                choosing: model.isWorking, canRetry: model.canRetry,
                                requiresMemberUpgrade: model.requiresMemberUpgrade,
                                error: model.errorMessage) {
                    Task { await model.select(offer) }
                }
                    // Full height: at the medium detent the sheet edge cut through text, which the
                    // accessibility audit reports as clipped.
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(PlugTokens.Color.paper)
                    .presentationCornerRadius(PlugShape.sheet)
            }
            .sheet(isPresented: $comparingOffers) {
                OfferComparisonSheet(offers: orderedOffers, budgetCents: model.request?.constraints.budgetCents) { offer in
                    comparingOffers = false
                    selectedOffer = offer
                }
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(PlugTokens.Color.paper)
                    .presentationCornerRadius(PlugShape.sheet)
            }
            .onChange(of: model.request?.reservation) { previous, _ in
                guard scenePhase == .active, !model.isCached,
                      let message = model.request?.bookingAnnouncement(after: previous) else { return }
                AccessibilityNotification.Announcement(message).post()
            }
            // Chosen: the sheet gives way to the pending reservation the server returned.
            .onChange(of: model.request?.status) { _, status in
                if status != .ranked { selectedOffer = nil }
            }
    }

    private var answerScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                answerBand
                VStack(alignment: .leading, spacing: model.offers.isEmpty ? PlugTokens.Space.s6 : 12) {
                    failure
                    Group {
                        if let question = model.askQuestion {
                            questionCard(question)
                        } else if let place = model.placeQuestion {
                            PlaceAnswerClock(deadline: place.answer?.expiresAt ?? place.webAnswer?.expiresAt) { now in
                                placeAnswer(place, now: now)
                            }
                        } else if let request = model.request {
                            serviceAnswer(request)
                        }
                    }
                    // Offers fade up row by row (offerList); the rest of a server change lands in place.
                    actions
                    if let request = model.request, model.askQuestion == nil {
                        DetailsButton { RequestDetails(request: request) }
                    } else if let place = model.placeQuestion {
                        DetailsButton { PlaceDetails(place: place) }
                    }
                }
                .padding(.horizontal, PlugTokens.Space.s6)
                .padding(.top, PlugTokens.Space.s6)
                .padding(.bottom, PlugTokens.Space.s4)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(PlugTokens.Color.ink900)
        }
    }

    private func answerChrome<Content: View>(_ content: Content) -> some View {
        content
        .background(PlugTokens.Color.paper)
        .plugToast($toast)
        .navigationTitle(model.request == nil ? "Your ask" : "Your request")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .refreshable { await model.refresh() }
        .sensoryFeedback(.success, trigger: model.offers.count) { (old: Int, new: Int) -> Bool in old == 0 && new > 0 }
        .sensoryFeedback(.error, trigger: model.errorMessage) { (_: String?, new: String?) -> Bool in new != nil }
        .modifier(FlatToolbarButton(systemImage: "arrow.clockwise", label: "Refresh", disabled: model.isWorking || !model.canRetry) {
            Task { await model.refresh() }
        })
    }

    /// The ask itself in the serif, the status in plain words, and the live count of people
    /// being asked between hairlines.
    private var answerBand: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            if let place = model.placeQuestion {
                SymbolTile(name: PlaceKind.resolve(place.placeName ?? place.text).rawValue)
            }
            Text(model.placeQuestion?.placeName ?? model.askedText).plugText(.display).foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let place = model.placeQuestion, place.status == .asking {
                Text(place.liveContext?.topic.title ?? place.text)
                    .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status = bandStatus {
                HStack(alignment: .firstTextBaseline, spacing: PlugTokens.Space.s2) {
                    AskingPulse()
                    Text(status).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.isCached {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Label("Saved result. Refresh to check it is still current.", systemImage: "clock.arrow.circlepath")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
                        .accessibilityIdentifier("request-cached")
                    if let at = model.refreshedAt {
                        caption("Last updated \(moment(at))")
                    }
                }
            }
            // Lands in place: a moving layout under the counts read as a moving target.
            progressCard
        }
        .padding(.horizontal, PlugTokens.Space.s6)
        .padding(.top, PlugTokens.Space.s4)
        .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var bandStatus: String? {
        if model.askQuestion == nil, let request = model.request, request.nextAction == .waitForOffers {
            if let name = request.constraints.serviceName?.lowercased() {
                return "Asking nearby providers for \(name)"
            }
            return "Asking nearby providers"
        }
        if model.askQuestion == nil, model.request?.nextAction == .awaitSupplierConfirmation {
            return nil
        }
        if let place = model.placeQuestion, place.status == .asking {
            return "Asking people near \(place.placeName ?? "this place")"
        }
        return nil
    }

    /// Reply counts come from the server; the visual never implies elapsed-time progress.
    @ViewBuilder private var progressCard: some View {
        if model.askQuestion == nil, let request = model.request, request.nextAction == .waitForOffers {
            progressBox(deadline: request.expiresAt) {
                PeopleProgress(contacted: request.progress.contacted, replied: request.progress.replied,
                               note: "Offers from people nearby show up here.")
            }
            .accessibilityIdentifier("request-progress")
        } else if let place = model.placeQuestion, place.status == .asking {
            progressBox(deadline: place.expiresAt) {
                PeopleProgress(contacted: place.progress.notified, replied: place.progress.answered,
                               summary: "\(place.progress.notified) notified, \(place.progress.opened) opened, \(place.progress.answered) answered",
                               spokenCounts: "\(place.progress.opened) opened, \(place.progress.answered) answered",
                               note: "Checking with people nearby.")
            }
            .accessibilityIdentifier("place-progress")
        }
    }

    private func progressBox<Content: View>(deadline: Date, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            PlugDivider()
            content()
            PlugDeadlineTag(until: deadline)
            PlugDivider()
        }
        .padding(.top, PlugTokens.Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func questionCard(_ question: ServiceRequest.Clarification) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                Text(question.question).plugText(.display).fixedSize(horizontal: false, vertical: true)
                Text("One quick detail to find the right help.").plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
            }
            ForEach(question.options, id: \.value) { option in
                Button { Task { await model.answer(option.value) } } label: {
                    HStack {
                        Text(option.label).multilineTextAlignment(.leading)
                        Spacer(minLength: PlugTokens.Space.s3)
                        Image(systemName: "arrow.right").fontWeight(.medium).accessibilityHidden(true)
                    }
                }.buttonStyle(PlugButtonStyle(kind: .outline)).disabled(model.isWorking || !model.canRetry)
            }
            Button("Rephrase my ask") {
                let current = model.askedText
                model.prepareRetweak(text: current)
                showValidation = false
                textFocused = true
            }
            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
            .disabled(model.isWorking)
            .accessibilityIdentifier("clarify-rephrase")
        }.foregroundStyle(PlugTokens.Color.ink900)
    }

    @ViewBuilder private func serviceAnswer(_ request: ServiceRequest) -> some View {
        switch request.nextAction {
        case .answerClarification:
            if let question = request.clarification { questionCard(question) }
        case .waitForOffers:
            offerList(request)
        case .awaitSupplierConfirmation:
            if let reservation = request.reservation { bookingCard(reservation) }
        case .showResult where request.status == .completed:
            PlugNotice(title: "Service completed", message: "This booking is closed.")
            #if DEBUG
            if ProcessInfo.processInfo.environment["PLUG_RATINGS_ENABLED"] == "YES",
               let client = service as? RequestService {
                JobRatingForm(service: client, requestID: request.requestId, active: $ratingActive)
                    .id(request.requestId)
            }
            #endif
        case .showResult where request.reservation?.status == .confirmed:
            if let reservation = request.reservation { bookingCard(reservation) }
        case .chooseOffer, .showResult:
            if request.isRecovering, !model.offers.isEmpty {
                PlugNotice(title: request.reservation?.status == .timedOut ? "They didn't confirm in time" : "They couldn't confirm",
                           message: "Here are your other offers.",
                           detail: "Nothing was booked. Choose another offer below.")
                    .accessibilityIdentifier("booking-recovery")
            }
            offerList(request)
            if model.offers.isEmpty, !model.isWorking {
                nobody("No current offers", "Refresh to check whether this request is still open.", request.progress.contacted)
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
                    .disabled(model.isWorking || !model.canRetry)
            }
        case .showNoResult:
            switch request.noResultReason {
            case .notConfirmed:
                PlugNotice(title: "Not confirmed", message: ServiceRequest.NoResultReason.notConfirmed.explanation)
                    .accessibilityIdentifier("booking-not-confirmed")
            case .noCoverage:
                let radius = distance(request.constraints.maxDistanceM)
                PlugNotice(title: "No providers within \(radius)",
                           message: "Edit your distance or try another area. Nothing will be sent until you ask again.",
                           actionTitle: "Change area") {
                    showArea = true
                }
                .accessibilityIdentifier("request-no-coverage")
                quickTweakChips(for: request)
            case .clarificationUnanswered:
                PlugNotice(title: "Request expired", message: "Add the missing detail and ask again.")
            case .noOffers, nil:
                let noReplies = request.progress.contacted > 0 && request.progress.replied == 0
                let repliedWithoutOffers = request.progress.replied > 0 && request.progress.offersReady == 0
                nobody(noReplies ? "No replies" : repliedWithoutOffers ? "No offers from replies" : "No current offers",
                       repliedWithoutOffers ? "Providers replied, but none could make an offer."
                           : "Try another time or edit your request.",
                       request.progress.contacted)
                quickTweakChips(for: request)
            }
        case .none:
            if request.reservation?.status == .canceled {
                PlugNotice(title: "You canceled this request", message: "Nothing is booked, and nobody else will be contacted.")
            } else {
                PlugNotice(title: "You stopped asking", message: "This request is closed. Nobody else will be contacted.")
            }
        }
    }

    private func quickTweakChips(for request: ServiceRequest) -> some View {
        let base = request.text
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            Text("Try adjusting").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: PlugTokens.Space.s2) {
                    if let cents = request.constraints.budgetCents {
                        let bumped = (cents / 100) + 15
                        tweakChip("Up to $\(bumped)", tweaked: "\(base), up to $\(bumped)")
                    }
                    tweakChip("Within 10 mi", tweaked: "\(base) within 10 miles")
                    tweakChip("Later today", tweaked: "\(base) later today")
                }
            }
        }
        .accessibilityIdentifier("quick-tweak-chips")
    }

    private func tweakChip(_ label: String, tweaked: String) -> some View {
        Button(label) {
            model.prepareRetweak(text: tweaked)
            showValidation = false
            textFocused = true
        }
        .buttonStyle(PlugButtonStyle(kind: .outline, fullWidth: false))
        .disabled(model.isWorking)
    }

    /// The reservation, pending or confirmed. "Booked" appears only when the server says confirmed.
    private func bookingCard(_ reservation: Reservation) -> some View {
        let offer = model.offers.first { $0.offerId == reservation.offerId }
        let name = offer?.business?.name ?? offer?.place?.name ?? "the provider"
        let confirmed = reservation.status == .confirmed
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if confirmed {
                Label { Text("Confirmed by the provider") } icon: { DrawnCheck(size: 22, circled: true) }
                    .plugText(.title3).foregroundStyle(PlugTokens.Color.brandGreen)
                if let offer {
                    BusinessIdentity(name: name, business: offer.business, score: offer.providerScore)
                }
            } else {
                Overline("Action pending")
            }
            Text(confirmed ? "Booked with \(name)" : "Waiting for \(name) to confirm")
                .plugText(.display).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text("Booking reference").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(reservation.bookingRef).plugDisplay(PlugTokens.TypeSize.hero, weight: 500).monospaced().kerning(4)
                    .accessibilityLabel(reservation.bookingRef.map(String.init).joined(separator: " "))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("booking-ref")
            VStack(spacing: 0) {
                PlugDivider()
                if let offer {
                    valueRow("Price", money(offer.priceCents, offer.currency))
                    valueRow("Starts", moment(offer.availableAt, includeTimeZone: true))
                    if let place = offer.place {
                        valueRow("Where", place.address)
                    } else if offer.source == .portal {
                        valueRow("Where", "Coordinate below")
                    }
                }
                if confirmed, let at = reservation.confirmedAt {
                    valueRow("Confirmed at", moment(at, includeTimeZone: true), last: true)
                } else {
                    valueRow("They confirm by", moment(reservation.confirmBy, includeTimeZone: true), last: true)
                }
            }
            Text(confirmed ? "Both of you can quote this reference. Pay provider directly in person." : "Nothing is booked until they confirm.")
                .plugText(.body).fontWeight(confirmed ? .regular : .medium)
                .fixedSize(horizontal: false, vertical: true)
            if confirmed, let offer {
                VStack(spacing: PlugTokens.Space.s2) {
                    if let live = service as? RequestService, let requestId = model.request?.requestId {
                        BookingCoordinationCard(requestId: requestId, service: live, myRole: .customer, isPortal: offer.source == .portal)
                        BookingOutcomeCard(requestId: requestId, service: live, availableAt: offer.availableAt)
                    }
                    ShareLink(item: CalendarEventFile(reservation: reservation, offer: offer, name: name),
                              preview: SharePreview("\(offer.serviceName) with \(name)")) {
                        Label("Add to Calendar", systemImage: "calendar.badge.plus")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .secondary))
                    if let place = offer.place,
                       let url = CalendarEventFile.mapsURL(for: "\(place.name), \(place.address)") {
                        Button { openURL(url) } label: {
                            Label("Open in Maps", systemImage: "map")
                        }
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                    }
                }
            } else if !confirmed {
                caption("If they can't make it, you can choose from your other offers.")
            }
        }
        .plugCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(confirmed ? "booking-confirmed" : "booking-pending")
    }

    private var orderedOffers: [ServiceOffer] {
        switch offerOrder {
        case .soonest: return model.offers.enumerated().sorted {
            if $0.element.availableAt != $1.element.availableAt { return $0.element.availableAt < $1.element.availableAt }
            if $0.element.priceCents != $1.element.priceCents { return $0.element.priceCents < $1.element.priceCents }
            if $0.element.distanceM != $1.element.distanceM { return $0.element.distanceM < $1.element.distanceM }
            return $0.offset < $1.offset
        }.map(\.element)
        case .suggested: return model.offers
        case .price: return model.offers.enumerated().sorted {
            $0.element.priceCents == $1.element.priceCents ? $0.offset < $1.offset : $0.element.priceCents < $1.element.priceCents
        }.map(\.element)
        case .distance: return model.offers.enumerated().sorted {
            $0.element.distanceM == $1.element.distanceM ? $0.offset < $1.offset : $0.element.distanceM < $1.element.distanceM
        }.map(\.element)
        }
    }

    @ViewBuilder private func offerList(_ request: ServiceRequest) -> some View {
        if !model.offers.isEmpty {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(offersTitle(request))
                Text("Within \(distance(request.constraints.maxDistanceM))")
            }
            .font(.subheadline).foregroundStyle(PlugTokens.Color.ink600)
            .accessibilityElement(children: .combine)
            if model.offers.contains(where: { $0.place != nil }) {
                SearchAreaMap(location: request.constraints.location, radius: request.constraints.maxDistanceM,
                              offers: model.offers, onSelect: { selectedOffer = $0 })
                    .id(request.requestId)
            }
            if model.offers.contains(where: { $0.source == .seed }) { caption(Self.exampleNote) }
            let sortLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            sortLayout {
                Text("\(model.offers.count) \(model.offers.count == 1 ? "offer" : "offers")")
                    .plugText(.title2)
                if model.offers.count > 1 {
                    if !typeSize.isAccessibilitySize { Spacer() }
                    if model.offers.count >= 2 {
                        Button("Compare offers") { comparingOffers = true }
                            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                            .accessibilityIdentifier("offers-compare")
                    }
                    Menu {
                        Picker("Sort offers", selection: $offerOrder) {
                            ForEach(OfferOrder.allCases, id: \.self) { order in Text(order.rawValue).tag(order) }
                        }
                    } label: {
                        Label(offerOrder.rawValue, systemImage: "arrow.up.arrow.down").font(.headline)
                            .foregroundStyle(PlugTokens.Color.brandGreen).frame(minHeight: 44)
                    }.accessibilityIdentifier("offers-sort")
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                PlugDivider()
                ForEach(Array(orderedOffers.enumerated()), id: \.element.id) { index, offer in
                    VStack(spacing: 0) {
                        offerRow(offer).padding(.vertical, PlugTokens.Space.s3)
                        PlugDivider()
                    }
                    .plugArrival(index)
                }
            }
        }
    }

    /// An offer as a row between hairlines: the name in the serif, and the price, larger, opposite.
    private func offerRow(_ offer: ServiceOffer) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
            : AnyLayout(HStackLayout(spacing: PlugTokens.Space.s3))
        return Button { selectedOffer = offer } label: {
            layout {
                BusinessPortrait(name: offer.businessName, photo: offer.business?.photoBase64, size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text(offer.businessName).plugText(.title3)
                        .foregroundStyle(PlugTokens.Color.ink900)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(moment(offer.availableAt)), \(distance(offer.distanceM))")
                        .font(.subheadline).foregroundStyle(PlugTokens.Color.ink900)
                    if let line = scoreText(offer.providerScore) {
                        Text(line).font(.caption).foregroundStyle(PlugTokens.Color.ink600)
                    }
                    TruthBadge(label: offer.truthLabel, isOffer: true)
                    if let budget = model.request?.constraints.budgetCents, offer.priceCents > budget {
                        Text("+\(money(offer.priceCents - budget, offer.currency)) over budget")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(PlugTokens.Color.alert600)
                            .accessibilityIdentifier("offer-above-budget")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Text(money(offer.priceCents, offer.currency))
                        .plugText(.title2).monospacedDigit()
                        .foregroundStyle(PlugTokens.Color.brandGreen)
                    Image(systemName: "chevron.right")
                        .foregroundStyle(PlugTokens.Color.ink600)
                        .frame(minWidth: 24, minHeight: 44)
                        .accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("offer-row")
        .accessibilityHint("Shows offer details")
    }

    private func offersTitle(_ request: ServiceRequest) -> String {
        let service = request.constraints.serviceName ?? "Offers"
        guard let budget = request.constraints.budgetCents else { return service }
        return "\(service), budget \(money(budget, request.constraints.currency))"
    }

    /// A place question: the human answer, the designed Unknown, and the web answer below them.
    @ViewBuilder private func placeAnswer(_ place: PlaceQuestion, now: Date) -> some View {
        if place.status == .asking {
            EmptyView()
        } else if let answer = place.currentAnswer(at: now) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                Text(place.liveContext?.topic.title ?? place.text).plugText(.title3)
                ResultHeadline(value: answer.value, label: answer.truthLabel)
                Text(answer.summary).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                PlaceSources(answer: answer)
                caption("This answer stops being current at \(answer.expiresAt.formatted(date: .omitted, time: .shortened)).")
            }
            .plugCard()
        } else {
            let expired = place.status == .answered && (place.answer?.expiresAt ?? .distantFuture) <= now
            let hasReplies = place.progress.answered > 0
            let canInvite = (service as? RequestService)?.client.environment.liveChecksEnabled == true
            let noScoutsNearby = place.progress.notified == 0 && place.liveContext == nil && !hasReplies && !expired
            let message = place.liveContext?.places.count == 0 ? "Add a neighborhood or landmark to identify the branch."
                : (place.liveContext?.places.count ?? 0) > 1 ? "Choose a branch to see current answers."
                : expired ? "The last answer expired. Ask again for a fresh check."
                : place.liveContext != nil && canInvite ? "You can invite Scouts nearby to check."
                : place.liveContext != nil ? "Try checking this place again later."
                : place.progress.answered > 0 ? "The replies didn’t establish a current answer."
                : noScoutsNearby ? "No active Scouts were nearby to check this place right now."
                : "No one nearby could check this time."
            let ambiguous = place.liveContext.map { $0.places.count != 1 } ?? false
            let fallback = hasReplies || place.liveContext != nil ? "No current answer" : noScoutsNearby ? "No active Scouts nearby" : "No replies yet"
            PlugNotice(title: ambiguous ? "Which location?" : expired ? "Answer expired" : fallback,
                       unknown: true, subject: place.placeName, message: message,
                       detail: place.liveContext != nil ? "No one has been contacted for this ask."
                           : "\(place.progress.notified) notified, \(place.progress.answered) answered")
                .accessibilityIdentifier("request-unknown")
            if let web = place.webAnswer, web.canDisplay(at: now) { WebAnswerCard(answer: web) }
        }
        if let context = place.liveContext, let live = service as? RequestService,
           live.client.environment.liveChecksEnabled {
            ForEach(context.places, id: \.placeId) { branch in
                Button(context.places.count == 1 ? "Review Live Check" : branch.name) {
                    liveSelection = LiveSelection(place: branch, topic: context.topic)
                }
                .buttonStyle(PlugButtonStyle(kind: context.places.count == 1 ? .primary : .outline))
                .accessibilityIdentifier("ask-live-" + branch.placeId)
            }
        }
    }

    private func nobody(_ title: String, _ detail: String, _ notified: Int, subject: String? = nil) -> some View {
        PlugNotice(title: title, unknown: true, subject: subject, message: detail,
                   detail: notified == 0 ? "Nobody was notified" : notified == 1 ? "1 person notified" : "\(notified) people notified")
            .accessibilityIdentifier("request-unknown")
    }

    @ViewBuilder private var actions: some View {
        if let request = model.request, request.status.canCancel {
            cancelButton(request)
                .buttonStyle(FlowActionStyle(destructive: true))
                .accessibilityIdentifier("request-cancel")
        } else if !showingBooking && model.placeQuestion?.status != .asking {
            // While the one question is open, answering it is the task; starting over is secondary.
            let hasLiveChoice = (model.placeQuestion?.liveContext?.places.count ?? 0) > 0
                && (service as? RequestService)?.client.environment.liveChecksEnabled == true
            let editableRequest = model.request?.nextAction == .showNoResult ? model.request : nil
            let editablePlace = model.placeQuestion.flatMap {
                $0.status != .asking && $0.currentAnswer(at: Date()) == nil ? $0 : nil
            }
            let editable = editableRequest != nil || editablePlace != nil
            if let request = editableRequest {
                Button("Edit request") {
                    model.startAgain()
                    model.text = request.text
                    showValidation = false
                    textFocused = true
                }
                .buttonStyle(FlowActionStyle(primary: true))
                .disabled(model.isWorking)
                .accessibilityIdentifier("request-edit")
            } else if let place = editablePlace {
                Button("Edit request") {
                    model.startAgain()
                    model.text = place.text
                    showValidation = false
                    textFocused = true
                }
                .buttonStyle(FlowActionStyle(primary: !hasLiveChoice))
                .disabled(model.isWorking)
                .accessibilityIdentifier("request-edit")
            }
            Button("Ask something else") { model.startAgain(); showValidation = false }
                .buttonStyle(FlowActionStyle(primary: model.askQuestion == nil && model.request?.clarification == nil
                    && !editable && !hasLiveChoice && !ratingActive))
                .disabled(model.isWorking)
        }
    }

    // MARK: Shared

    /// Says what failed and whether anything was saved.
    @ViewBuilder private var failure: some View {
        if let message = model.errorMessage {
            PlugNotice(message: message,
                       tone: .alert,
                       actionTitle: model.hasAsk ? "Retry update" : nil,
                       actionDisabled: model.isWorking || !model.canRetry) { Task { await model.refresh() } }
                .accessibilityIdentifier("request-error")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
        }
    }
    private func fieldError(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle.fill")
            .plugText(.bodySmall).fontWeight(.semibold).foregroundStyle(PlugTokens.Color.alert600)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Ready-made asks for each category tile, from skills in contracts/skills.yaml. The first is
/// the one shown in the sheet's box when it opens.
private enum Example {
    static let hairBeauty = ["Someone to do knotless braids, $120 max", "Barber under $35 in the next hour",
                             "Nails done this afternoon", "Brows shaped today"]
    static let homeHelp = ["Fix a leaking sink today", "Mount a TV this weekend",
                           "Build a bed frame tomorrow", "House cleaning on Saturday morning"]
    static let tech = ["I need help repairing my laptop", "Fix a cracked phone screen today",
                       "Phone battery replacement this week"]
}

/// The server's score wording, or nil when it sent a scored state without a value: no number
/// is ever filled in on the phone.
func scoreText(_ score: ProviderScore) -> String? {
    switch score.state {
    case .new: return score.completedJobs == 0 ? "New provider"
        : "New provider, \(score.completedJobs) \(score.completedJobs == 1 ? "job" : "jobs")"
    case .scored:
        guard let value = score.value else { return nil }
        return "Score \(value) from \(score.completedJobs) jobs"
    }
}

func caption(_ text: String) -> some View {
    Text(text).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
        .fixedSize(horizontal: false, vertical: true)
}

/// Values right-aligned in a key/value column so they scan vertically.
func valueRow(_ label: String, _ value: String, last: Bool = false) -> some View {
    VStack(spacing: 0) {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: PlugTokens.Space.s2)
                Text(value).plugText(.title3).monospacedDigit().foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: true, vertical: false)
                    .multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(label).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                Text(value).plugText(.title3).monospacedDigit().foregroundStyle(PlugTokens.Color.ink900)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, PlugTokens.Space.s2)
        if !last { PlugDivider() }
    }
    .accessibilityElement(children: .combine)
}

func distance(_ metres: Int) -> String {
    Measurement(value: Double(metres), unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
}

func money(_ cents: Int, _ currency: String) -> String {
    (Decimal(cents) / 100).formatted(.currency(code: currency).precision(.fractionLength(cents % 100 == 0 ? 0 : 2)))
}

/// Keep the value dominant; move the evidence below it when large text needs room.
private struct ResultHeadline: View {
    let value: String
    let label: ServiceOffer.TruthLabel
    var size: CGFloat = 42
    var color: Color = PlugTokens.Color.ink900
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At accessibility sizes always stacked, so the value keeps the full width over the badge.
        if typeSize.isAccessibilitySize {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                    title.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    TruthBadge(label: label, large: true).accessibilityLabel(label.title)
                }
                stacked
            }
        }
    }
    private var stacked: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            title.fixedSize(horizontal: false, vertical: true)
            TruthBadge(label: label, large: true).accessibilityLabel(label.title)
        }
    }
    private var title: some View {
        Text(value).plugDisplay(size, weight: 500).monospacedDigit().foregroundStyle(color)
    }
}

struct PlaceSources: View {
    let answer: PlaceAnswer
    @ScaledMetric(relativeTo: .footnote) private var sourceMark: CGFloat = PlugTokens.Space.s8 + 4

    var body: some View {
        if !answer.sources.isEmpty {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                PlugDivider()
                Text("Who answered").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                PlugFlowLayout(spacing: PlugTokens.Space.s4) {
                    ForEach(Array(answer.sources.enumerated()), id: \.offset) { _, source in
                        // Each source is a person, so their initials sit in a circle.
                        HStack(spacing: PlugTokens.Space.s2) {
                            Text(source.initials).plugText(.label).foregroundStyle(PlugTokens.Color.paper)
                                .frame(minWidth: sourceMark, minHeight: sourceMark)
                                .background(PlugTokens.Color.ink900, in: Circle())
                            Text(source.answeredAt.formatted(.relative(presentation: .numeric)))
                                .plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .accessibilityIdentifier("place-answer-sources")
        }
        DisclosureGroup("How replies were counted") {
            Text("Each person counts once. Only their latest unexpired reply counts. If current reports disagree, the answer stays Unknown.")
                .plugText(.bodySmall).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, PlugTokens.Space.s2)
        }
        .frame(minHeight: 44)
        .accessibilityIdentifier("place-counting-details")
    }
}

/// What the web says: a dashed hairline, labelled Not verified, and set smaller and quieter than
/// any human answer above it. Never a human answer.
struct WebAnswerCard: View {
    let answer: WebAnswer
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            HStack {
                TruthBadge(label: .notVerified)
                Spacer(minLength: 0)
            }
            Text(answer.headline).plugText(.title2)
                .foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
            Label("From the web", systemImage: "globe").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text(answer.summary).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            PlugDivider()
            Text("Where this came from").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text("\(answer.sourceName), retrieved \(answer.retrievedAt.formatted(.relative(presentation: .numeric)))")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
            caption("No person checked this. Conditions may have changed.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(PlugShape.cardPadding)
        .overlay(shape.strokeBorder(PlugTokens.Color.ruleControl, style: StrokeStyle(lineWidth: PlugShape.rule, dash: [4, 3])))
    }
}

/// The offer in full, as a sheet over the results. Choosing asks the provider to confirm; it
/// never books by itself.
private struct OfferDetailView: View {
    enum Choice { case none, available, unavailable }
    let offer: ServiceOffer
    let budgetCents: Int?
    let cached: Bool
    let service: RequestService?
    var choice: Choice = .none
    var choosing = false
    var canRetry = true
    var requiresMemberUpgrade = false
    var error: String? = nil
    var onChoose: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                PlaceAnswerClock(deadline: offer.expiresAt) { now in
                    let expired = offer.expiresAt <= now
                    let live = !cached && !expired
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                            Text(offer.businessName).plugText(.display)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(offer.serviceName).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                            if offer.source == .seed { caption("Example offer for preview. Nothing is booked.") }
                            if let line = scoreText(offer.providerScore) {
                                Text(line).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            }
                        }
                        if expired {
                            PlugNotice(message: "This offer expired. Go back to check current offers.")
                        } else if cached {
                            PlugNotice(message: "This saved offer needs a fresh check. Go back and refresh.")
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .bottom, spacing: PlugTokens.Space.s3) {
                                priceText.fixedSize()
                                Spacer(minLength: 0)
                                TruthBadge(label: offer.truthLabel, large: true, isOffer: true).padding(.bottom, PlugTokens.Space.s3)
                            }
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                                priceText
                                TruthBadge(label: offer.truthLabel, large: true, isOffer: true)
                            }
                        }
                        if let budgetCents, offer.priceCents > budgetCents {
                            Text("This offer is \(money(offer.priceCents - budgetCents, offer.currency)) above your \(money(budgetCents, offer.currency)) budget.")
                                .plugText(.label).accessibilityIdentifier("offer-above-budget")
                        }
                        facts
                        explanation
                        // Contract: shown to the asker as plain text. Untrusted, so never markup or a link.
                        if let note = offer.note {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                                Text("Their note").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                                Text(verbatim: note).plugText(.body).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("offer-note")
                        }
                        chooseSection(live: live)
                        if let about = offer.business?.about {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                                BusinessIdentity(name: offer.businessName, business: offer.business, score: offer.providerScore)
                                Text(about).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let links = offer.business?.links, !links.isEmpty {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                                Text("See their work").plugText(.title2)
                                BusinessLinks(links: links)
                            }
                            .padding(.top, PlugTokens.Space.s2)
                        }
                        HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                            DetailsButton { OfferDetails(offer: offer) }
                            Spacer()
                            if RequestService.safetyEnabled, let service, offer.source == .portal {
                                SafetyLink(service: service, reference: offer.offerId, subtle: true)
                            }
                        }
                    }
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .padding(.horizontal, PlugTokens.Space.s6)
                    .padding(.top, PlugTokens.Space.s2)
                    .padding(.bottom, PlugTokens.Space.s8)
                }
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Offer").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .confirmationAction) { dismiss() })
        }
        .tint(PlugTokens.Color.ink900)
    }

    @ViewBuilder private func chooseSection(live: Bool) -> some View {
        switch choice {
        case .available where live:
            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                caption("Nothing is booked until they confirm.")
                Button { onChoose() } label: {
                    ZStack {
                        Text("Request this provider").opacity(choosing ? 0 : 1)
                        if choosing {
                            HStack(spacing: PlugTokens.Space.s2) {
                                ProgressView().tint(PlugTokens.Color.paper).controlSize(.small)
                                Text("Asking them to confirm")
                            }
                        }
                    }
                }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .disabled(choosing || !canRetry)
                .accessibilityIdentifier("offer-choose")
                .accessibilityHint("Asks the provider to confirm. Nothing is booked until they do.")
                .plugTapFeedback(trigger: choosing)
                if requiresMemberUpgrade {
                    PlugNotice(title: "Sign in to book",
                               message: "Guest sessions can browse offers, but booking requires a verified account. Open Profile to sign in.")
                        .accessibilityIdentifier("offer-member-upgrade")
                } else if let error {
                    PlugNotice(message: error, tone: .alert)
                }
            }
        case .unavailable:
            caption("Booking isn’t available yet. Nothing was booked.")
                .accessibilityIdentifier("offer-booking-unavailable")
        default:
            EmptyView()
        }
    }

    private var priceText: some View {
        Text(money(offer.priceCents, offer.currency)).plugText(.hero).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.25)
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlugDivider()
            valueRow("Away", distance(offer.distanceM))
            valueRow("Earliest", moment(offer.availableAt, includeTimeZone: true))
            if let duration = offer.estimatedDurationM {
                valueRow("Estimated duration", "\(duration) min")
            }
            if let place = offer.place {
                valueRow("Where to find them", place.address)
            }
            valueRow("Offer ends", moment(offer.expiresAt, includeTimeZone: true), last: true)
        }
    }

    /// What the label means for this offer, in its own colour and edge.
    private var explanation: some View {
        let label = offer.truthLabel
        let shape = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
        let dashed = ![ServiceOffer.TruthLabel.confirmed, .recent].contains(label)
        return HStack(alignment: .top, spacing: PlugTokens.Space.s3) {
            TruthGlyph(label: label, size: 18).foregroundStyle(label.foreground)
            Text(label.offerExplanation).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(PlugTokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(label.surface, in: shape)
        .overlay { if dashed { shape.strokeBorder(label.border, style: StrokeStyle(lineWidth: PlugShape.rule, dash: [4, 3])) } }
        .accessibilityElement(children: .combine)
    }
}

/// A monogram on sand when a business has chosen not to share a photo.
private enum BusinessPortraitCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        return cache
    }()
}

struct BusinessPortrait: View {
    let name: String
    let photo: String?
    var size: CGFloat = PlugTokens.Layout.portrait
    private var picture: UIImage? {
        guard let photo, photo.count <= 65536 else { return nil }
        let key = photo as NSString
        if let cached = BusinessPortraitCache.images.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: photo), let decoded = UIImage(data: data) else { return nil }
        BusinessPortraitCache.images.setObject(decoded, forKey: key)
        return decoded
    }
    var body: some View {
        Group {
            if let picture {
                Image(uiImage: picture).resizable().scaledToFill()
            } else {
                Text(name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased())
                    .plugDisplay(size >= PlugTokens.Layout.portrait ? 24 : 17, weight: 500, relativeTo: .title3)
                    .lineLimit(1).minimumScaleFactor(0.4)
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PlugTokens.Color.sunk)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

}

struct BusinessIdentity: View {
    let name: String
    let business: BusinessProfile?
    let score: ProviderScore
    var prominent = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s3))
            : AnyLayout(HStackLayout(alignment: .center, spacing: PlugTokens.Space.s4))
        layout {
            BusinessPortrait(name: name, photo: business?.photoBase64,
                             size: prominent ? PlugTokens.Layout.portraitLarge : PlugTokens.Layout.portraitSmall)
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(name).plugText(prominent ? .title : .title3).foregroundStyle(PlugTokens.Color.ink900)
                if let line = scoreText(score) {
                    Text(line).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct BusinessLinks: View {
    let links: [BusinessLink]
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = PlugTokens.Layout.icon
    var body: some View {
        ForEach(Array(links.enumerated()), id: \.offset) { _, link in
            if let url = link.destination {
                Link(destination: url) {
                    HStack(alignment: .center, spacing: PlugTokens.Space.s3) {
                        Image(systemName: link.label.lowercased().contains("instagram") ? "camera.fill" : "globe")
                            .font(.system(size: min(glyph, PlugTokens.Layout.iconMax), weight: .regular))
                            .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                            .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous).strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                            Text(link.label).plugText(.action)
                            Text(url.host() ?? "").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").fontWeight(.medium).accessibilityHidden(true)
                    }
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .padding(.vertical, PlugTokens.Space.s1)
                    .frame(minHeight: PlugTokens.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Opens the business's external website")
            }
        }
    }
}

extension View {
    /// One card style; the name stays for its call sites.
    func marketCard() -> some View { plugCard() }
}

struct FlowMetrics: View {
    let items: [(String, String, String)]
    var compact = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        // One row when every label fits whole; otherwise a column, so "Answered" never breaks.
        if typeSize.isAccessibilitySize {
            cells(AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s3)), whole: false)
        } else {
            ViewThatFits(in: .horizontal) {
                cells(AnyLayout(HStackLayout(alignment: .top, spacing: PlugTokens.Space.s3)), whole: true)
                cells(AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s3)), whole: false)
            }
        }
    }
    private func cells(_ layout: AnyLayout, whole: Bool) -> some View {
        layout {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text(item.0).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: whole, vertical: false)
                    Text(item.1).plugText(compact ? .title3 : .title2)
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// On-device dictation for the Voice button. Audio and transcripts never leave the phone except
/// as the text the person then chooses to ask.
@MainActor
final class VoiceDictation: ObservableObject {
    @Published private(set) var transcript = ""
    @Published private(set) var isListening = false
    @Published private(set) var message: String?
    private let recognizer = SFSpeechRecognizer()
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    var isAvailable: Bool { recognizer?.isAvailable == true }

    func toggle() { isListening ? stop() : start() }

    private func start() {
        message = nil
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else {
                    self.message = "Voice needs speech recognition permission. You can type instead."
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        if granted { self.begin() }
                        else { self.message = "Voice needs microphone permission. You can type instead." }
                    }
                }
            }
        }
    }

    private func begin() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer?.supportsOnDeviceRecognition == true { request.requiresOnDeviceRecognition = true }
            self.request = request
            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isListening = true
            task = recognizer?.recognitionTask(with: request) { result, error in
                let text = result?.bestTranscription.formattedString
                let done = error != nil || result?.isFinal == true
                Task { @MainActor in
                    if let text { self.transcript = text }
                    if done { self.stop() }
                }
            }
        } catch {
            message = "Voice could not start. You can type instead."
            stop()
        }
    }

    func stop() {
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// A small green dot with one ring breathing out of it, beside "Asking ... nearby". The only
/// looping motion in the app; still under Reduce Motion.
private struct AskingPulse: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var out = false
    var body: some View {
        Circle().fill(PlugTokens.Color.brandGreen).frame(width: 8, height: 8)
            .background {
                Circle().stroke(PlugTokens.Color.brandGreen, lineWidth: 1)
                    .scaleEffect(out ? 2.6 : 1).opacity(out ? 0 : 0.7)
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) { out = true }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Details

/// A time the server sent: the clock alone today, the day too otherwise.
private func moment(_ date: Date, includeTimeZone: Bool = false) -> String {
    let base = Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    guard includeTimeZone, let zone = TimeZone.current.abbreviation(for: date) else { return base }
    return "\(base) \(zone)"
}

private func detailSection<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
        Text(title).plugText(.title2).foregroundStyle(PlugTokens.Color.ink900).accessibilityAddTraits(.isHeader)
        content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
}

/// The illustrated stand-in when there is no position to show: no coordinates were sent.
private struct DetailsArt: View {
    let art: String
    let title: String
    let line: String
    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            SymbolTile(name: art, size: 54)
            Text(title).plugText(.title).fixedSize(horizontal: false, vertical: true)
            caption(line)
        }
    }
}

/// The search area of a service request: the approximate point the request carries, with a soft
/// circle for its distance limit. No pin, so it never reads as a precise position.
private struct SearchAreaMap: View {
    let location: RequestLocation
    let radius: Int
    var offers: [ServiceOffer] = []
    var onSelect: (ServiceOffer) -> Void = { _ in }
    @State private var pins: [String: CLLocationCoordinate2D] = [:]
    @State private var showPrices = false

    var body: some View {
        let centre = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
        let span = Double(radius) * 2.8
        let shape = RoundedRectangle(cornerRadius: PlugShape.illustration, style: .continuous)
        if !offers.isEmpty {
            Button { showPrices.toggle() } label: {
                Label(showPrices ? "Hide map" : "Show offers on the map", systemImage: "map")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        if offers.isEmpty || showPrices {
            Map(initialPosition: .region(MKCoordinateRegion(center: centre, latitudinalMeters: span, longitudinalMeters: span)),
                interactionModes: showPrices ? [.zoom, .pan] : []) {
                MapCircle(center: centre, radius: CLLocationDistance(radius))
                    .foregroundStyle(PlugTokens.Color.brandGreen.opacity(0.06))
                    .stroke(PlugTokens.Color.brandGreen.opacity(0.5), lineWidth: 1)
                Annotation("Search center", coordinate: centre) {
                    Circle().fill(PlugTokens.Color.ink900).frame(width: 14, height: 14)
                        .overlay(Circle().stroke(PlugTokens.Color.paper, lineWidth: 2))
                }.annotationTitles(.hidden)
                ForEach(offers) { offer in
                    if let point = pins[offer.id] {
                        Annotation(offer.businessName, coordinate: point) {
                            Button { onSelect(offer) } label: {
                                Text(money(offer.priceCents, offer.currency))
                                    .plugText(.label).fontWeight(.semibold)
                                    .foregroundStyle(PlugTokens.Color.paper)
                                    .padding(.horizontal, PlugTokens.Space.s2)
                                    .padding(.vertical, PlugTokens.Space.s1)
                                    .frame(minWidth: PlugTokens.minTouchTarget, minHeight: PlugTokens.minTouchTarget)
                                    .background(PlugTokens.Color.brandGreen,
                                                in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                            }.accessibilityLabel("\(offer.businessName), \(money(offer.priceCents, offer.currency))")
                        }.annotationTitles(.hidden)
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: false))
            .mapControls { }
            .frame(height: offers.isEmpty ? 220 : 175)
            .clipShape(shape)
            .overlay(shape.strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
            .accessibilityIdentifier("details-map")
            if showPrices {
                caption("Only matched public addresses have price pins.")
                    .task(id: offers.map(\.id)) {
                        pins = [:]
                        let geocoder = CLGeocoder()
                        let origin = CLLocation(latitude: centre.latitude, longitude: centre.longitude)
                        for offer in offers.prefix(10) {
                            guard !Task.isCancelled else { return }
                            guard let address = offer.place?.address, !address.isEmpty,
                                  let matches = try? await geocoder.geocodeAddressString(address),
                                  matches.count == 1, let match = matches.first,
                                  match.thoroughfare != nil, match.subThoroughfare != nil,
                                  let point = match.location, point.distance(from: origin) <= Double(radius),
                                  !Task.isCancelled else { continue }
                            pins[offer.id] = point.coordinate
                        }
                    }
            }
        }
    }
}

/// Your ask: where PLUG is looking, what has happened so far, and what comes next.
struct RequestDetails: View {
    let request: ServiceRequest

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                SearchAreaMap(location: request.constraints.location, radius: request.constraints.maxDistanceM)
                caption("Searching within \(distance(request.constraints.maxDistanceM)) of where you asked. The map shows the area, not your exact spot.")
            }
            detailSection("So far") { DetailTimeline(steps: steps) }
            detailSection("What happens next") {
                Text(next).plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var steps: [DetailTimeline.Step] {
        let progress = request.progress
        let open = request.status.canCancel
        var steps = [DetailTimeline.Step(title: "Asked", value: moment(request.createdAt))]
        steps.append(.init(title: "People nearby",
                           value: progress.contacted == 0 ? "Nobody notified yet"
                               : "\(progress.contacted) notified, \(progress.replied) replied",
                           done: progress.contacted > 0))
        if progress.offersReady > 0 {
            steps.append(.init(title: "Offers", value: "\(progress.offersReady) \(progress.offersReady == 1 ? "offer" : "offers") ready"))
        }
        steps.append(.init(title: open ? "Offers stop" : "Closed", value: open ? moment(request.expiresAt) : status,
                           done: !open))
        return steps
    }

    private var status: String {
        switch request.status {
        case .expired: return "Ended at \(moment(request.expiresAt))"
        case .canceled: return "You stopped asking"
        case .blocked: return "Not sent"
        case .confirmed: return "Confirmed by the provider"
        case .completed: return "Completed"
        default: return "Closed"
        }
    }

    private var next: String {
        switch request.nextAction {
        case .answerClarification: return "Answer the question on your ask so PLUG knows who to ask."
        case .waitForOffers: return "People nearby who offer this see your ask and can send an offer. Offers show up on your ask."
        case .chooseOffer: return "Compare the offers by price, time and distance. Nothing is booked until a provider confirms."
        case .awaitSupplierConfirmation: return "The provider has been asked to confirm. Nothing is booked until they do."
        case .showResult: return "This request is finished."
        case .showNoResult: return request.noResultReason?.explanation ?? "No current offers are available."
        case .none: return "This request is closed. Nobody else will be contacted."
        }
    }
}

/// Update source ages each minute and hide expired evidence even when offline.
struct PlaceAnswerClock<Content: View>: View {
    let deadline: Date?
    @ViewBuilder let content: (Date) -> Content
    @Environment(\.scenePhase) private var phase
    @State private var lastTick = Date.distantPast

    var body: some View {
        content(max(lastTick, Date.now))
            .task(id: phase == .active ? deadline : nil) {
                guard phase == .active, let deadline else { return }
                while !Task.isCancelled {
                    lastTick = Date.now
                    guard lastTick < deadline else { return }
                    do { try await Task.sleep(for: .seconds(min(60, deadline.timeIntervalSince(lastTick)))) }
                    catch { return }
                }
            }
    }
}

/// A place question: who was asked, what came back and how long it holds.
struct PlaceDetails: View {
    let place: PlaceQuestion

    var body: some View {
        PlaceAnswerClock(deadline: place.answer?.expiresAt ?? place.webAnswer?.expiresAt) { now in
            details(now: now)
        }
    }

    private func details(now: Date) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            DetailsArt(art: PlaceKind.resolve(place.placeName ?? place.text).rawValue, title: place.placeName ?? "Your question",
                       line: "Answered by people nearby.")
            detailSection("So far") { DetailTimeline(steps: steps(at: now)) }
            if let web = place.webAnswer, web.canDisplay(at: now) {
                detailSection("From the web") {
                    HStack { TruthBadge(label: .notVerified); Spacer(minLength: 0) }
                    caption("\(web.sourceName), read \(web.retrievedAt.formatted(.relative(presentation: .named))). No person checked this.")
                }
            }
            detailSection("What happens next") {
                Text(next(at: now)).plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func steps(at now: Date) -> [DetailTimeline.Step] {
        let progress = place.progress
        var steps = [DetailTimeline.Step(title: "Asked", value: moment(place.createdAt)),
                     .init(title: "People nearby",
                           value: progress.notified == 0 ? "Nobody notified"
                               : "\(progress.notified) notified, \(progress.opened) opened, \(progress.answered) answered",
                           done: progress.notified > 0)]
        switch place.status {
        case .asking:
            steps.append(.init(title: "Question open until", value: moment(place.expiresAt), done: false))
        case .answered:
            if let answer = place.currentAnswer(at: now) {
                steps.append(.init(title: "Answer", value: answer.value))
                steps.append(.init(title: "Current until", value: moment(answer.expiresAt), done: false))
            } else {
                steps.append(.init(title: "Answer", value: "Unknown. The last answer expired."))
            }
        case .unknown:
            steps.append(.init(title: "Answer", value: "Unknown. There is no current answer."))
        }
        return steps
    }

    private func next(at now: Date) -> String {
        switch place.status {
        case .asking: return "People nearby can see your question and answer it. Answers show up on your ask."
        case .answered:
            return place.currentAnswer(at: now) == nil ? "Ask again for a fresh check."
                : "This answer is current until the time above."
        case .unknown: return "You can ask again later."
        }
    }
}

/// An offer: how far, when, and how choosing works today.
private struct OfferDetails: View {
    let offer: ServiceOffer

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            if let place = offer.place {
                DetailsArt(art: PlaceKind.resolve(place.name).rawValue, title: "\(distance(offer.distanceM)) away",
                           line: "\(place.name), \(place.address)")
            } else {
                DetailsArt(art: "briefcase.fill", title: "\(distance(offer.distanceM)) away",
                           line: "This provider works through PLUG and has no public address.")
            }
            detailSection("Timing") {
                DetailTimeline(steps: [
                    .init(title: "Information recorded", value: moment(offer.observedAt)),
                    .init(title: "Earliest", value: moment(offer.availableAt), done: offer.availableAt <= Date()),
                    .init(title: "Offer ends", value: moment(offer.expiresAt), done: offer.expiresAt <= Date())
                ])
            }
            detailSection("How choosing works") {
                Text(offer.source == .seed
                     ? "This is an example offer for preview. Nothing is booked."
                     : "Choosing an offer asks the provider to confirm it. Nothing is booked until they do. If they can't, your other offers stay open.")
                    .plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Generates a portable `.ics` calendar file so confirmed bookings can be added without a permission prompt.
private struct CalendarEventFile: Transferable {
    let reservation: Reservation
    let offer: ServiceOffer
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .calendarEvent) { event in
            Data(event.icsString.utf8)
        }
        .suggestedFileName("plug-booking.ics")
    }

    private var icsString: String {
        let now = Self.icsDate(Date())
        let start = Self.icsDate(offer.availableAt)
        let end = Self.icsDate(offer.availableAt.addingTimeInterval(3600))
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
            "DTEND:\(end)",
            "SUMMARY:\(summary)",
            "DESCRIPTION:\(description)"
        ]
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
    @State private var outcome: BookingOutcome?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Group {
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
        .task(id: requestId) {
            guard availableAt <= Date() else { return }
            outcome = try? await service.outcome(requestId)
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
            outcome = try await service.submitOutcome(requestId, response: choice)
        } catch {
            self.error = "Couldn't save your response. Refresh and try again."
        }
    }
}

/// Side-by-side comparison for up to 3 offers, keeping missing values explicit.
private struct OfferComparisonSheet: View {
    let offers: [ServiceOffer]
    let budgetCents: Int?
    let onSelect: (ServiceOffer) -> Void
    @State private var chosenIds: [String]
    @Environment(\.dismiss) private var dismiss

    init(offers: [ServiceOffer], budgetCents: Int?, onSelect: @escaping (ServiceOffer) -> Void) {
        self.offers = offers
        self.budgetCents = budgetCents
        self.onSelect = onSelect
        _chosenIds = State(initialValue: Array(offers.prefix(3).map(\.id)))
    }

    private var compared: [ServiceOffer] {
        offers.filter { chosenIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    Text("Compare offers side by side.")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                    if offers.count > 3 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: PlugTokens.Space.s2) {
                                ForEach(offers) { offer in
                                    let selected = chosenIds.contains(offer.id)
                                    PlugChip(title: offer.businessName, selected: selected) {
                                        if selected {
                                            if chosenIds.count > 2 { chosenIds.removeAll { $0 == offer.id } }
                                        } else if chosenIds.count < 3 {
                                            chosenIds.append(offer.id)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: PlugTokens.Space.s3) {
                            ForEach(compared) { offer in
                                column(offer)
                            }
                        }
                        .padding(.bottom, PlugTokens.Space.s2)
                    }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .padding(.horizontal, PlugTokens.Space.s6)
                .padding(.top, PlugTokens.Space.s2)
                .padding(.bottom, PlugTokens.Space.s8)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Compare offers").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .confirmationAction) { dismiss() })
        }
        .tint(PlugTokens.Color.ink900)
    }

    private func column(_ offer: ServiceOffer) -> some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(offer.businessName)
                    .plugText(.title3)
                    .fixedSize(horizontal: false, vertical: true)
                TruthBadge(label: offer.truthLabel, isOffer: true)
            }
            PlugDivider()
            cell("Price", money(offer.priceCents, offer.currency))
            cell("Budget", budgetDelta(offer), alert: budgetCents.map { offer.priceCents > $0 } ?? false)
            cell("Time", moment(offer.availableAt, includeTimeZone: true))
            cell("Distance", distance(offer.distanceM))
            cell("Score", scoreText(offer.providerScore) ?? "Not shared")
            cell("Source", sourceLabel(offer.source))
            cell("Address", offer.place?.address ?? "Not shared")
            Spacer(minLength: PlugTokens.Space.s2)
            Button("View offer") { onSelect(offer) }
                .buttonStyle(PlugButtonStyle(kind: .outline))
        }
        .padding(PlugTokens.Space.s4)
        .frame(width: 210, alignment: .leading)
        .background(PlugTokens.Color.card, in: shape)
        .overlay(shape.strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
    }

    private func cell(_ label: String, _ value: String, alert: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text(value).plugText(.bodySmall).monospacedDigit()
                .foregroundStyle(alert ? PlugTokens.Color.alert600 : PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func budgetDelta(_ offer: ServiceOffer) -> String {
        guard let budgetCents else { return "Not shared" }
        let delta = offer.priceCents - budgetCents
        if delta > 0 { return "+\(money(delta, offer.currency)) over" }
        if delta < 0 { return "\(money(-delta, offer.currency)) under" }
        return "At budget"
    }

    private func sourceLabel(_ source: ServiceOffer.Source) -> String {
        switch source {
        case .portal: return "In-app provider"
        case .sms: return "SMS provider"
        case .seed: return "Example offer"
        }
    }
}

#if DEBUG
private struct JobRatingForm: View {
    private static let quickTags = ["On time", "Clean work", "Fair price", "Great communication"]
    let service: RequestService
    let requestID: String
    @Binding var active: Bool
    @State private var stars: Int = 0
    @State private var chosenTags: Set<String> = []
    @State private var review = ""
    @State private var receipt: RatingReceipt?
    @State private var loaded = false
    @State private var busy = false
    @State private var failed = false
    @State private var attempt: (body: JobRating, key: String)?

    private var note: String {
        let tagList = Self.quickTags.filter { chosenTags.contains($0) }.joined(separator: ", ")
        let typed = review.trimmingCharacters(in: .whitespacesAndNewlines)
        if tagList.isEmpty { return typed }
        if typed.isEmpty { return tagList }
        return "\(tagList). \(typed)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if let receipt {
                PlugNotice(title: "Rating received", message: message(receipt.status))
            } else if loaded {
                Text("How was the service?").plugText(.title3)
                HStack(spacing: PlugTokens.Space.s2) {
                    ForEach(1...5, id: \.self) { value in
                        Button {
                            stars = value
                        } label: {
                            Image(systemName: value <= stars ? "star.fill" : "star")
                                .font(.title2)
                                .foregroundStyle(value <= stars ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                                .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(value) \(value == 1 ? "star" : "stars")")
                        .accessibilityAddTraits(value <= stars ? .isSelected : [])
                        .accessibilityIdentifier("rating-star-\(value)")
                        .plugTapFeedback(trigger: stars)
                    }
                    Spacer(minLength: 0)
                    if stars > 0 {
                        Text("\(stars) / 5").plugText(.bodySmall).monospacedDigit()
                            .foregroundStyle(PlugTokens.Color.ink600)
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: PlugTokens.Space.s2) {
                        ForEach(Self.quickTags, id: \.self) { tag in
                            let on = chosenTags.contains(tag)
                            PlugChip(title: tag, selected: on) {
                                if on { chosenTags.remove(tag) } else { chosenTags.insert(tag) }
                            }
                        }
                    }
                }
                TextField("Write a review (optional)", text: $review, axis: .vertical)
                    .plugText(.body)
                    .lineLimit(2...5)
                    .padding(PlugTokens.Space.s3)
                    .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                        .strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule))
                    .accessibilityLabel("Write a review (optional)")
                if note.unicodeScalars.count > 1000 {
                    Text("Shorten your review to 1,000 characters.").plugText(.caption).foregroundStyle(PlugTokens.Color.alert600)
                }
                Text("You can rate this job once. Leave out personal details.").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                Button(busy ? "Sending…" : "Submit rating") { Task { await send() } }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .disabled(stars == 0 || note.unicodeScalars.count > 1000)
                    .accessibilityIdentifier("submit-rating")
            } else if !failed {
                ProgressView("Checking for a rating…")
            }
            if failed {
                Text("We couldn’t confirm your rating. Check again before submitting.").plugText(.caption)
                Button("Check again") { Task { await load() } }.buttonStyle(PlugButtonStyle(kind: .outline))
            }
        }
        .plugCard()
        .disabled(busy)
        .onAppear { active = receipt == nil }
        .onChange(of: receipt) { _, value in active = value == nil }
        .onDisappear { active = false }
        .task { await load() }
    }

    private func message(_ status: RatingReceipt.Status) -> String {
        switch status {
        case .submitted: return "Thanks for sharing your experience."
        case .held: return "Your rating is under review."
        case .published: return "Your rating has been published."
        case .overturned: return "This rating no longer counts toward the provider’s score."
        }
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            receipt = try await service.rating(requestID)
            loaded = true
        } catch {
            loaded = false
            failed = true
        }
    }

    private func send() async {
        guard !busy, receipt == nil, stars > 0 else { return }
        busy = true
        defer { busy = false }
        let body = JobRating(score: stars * 20, review: note.isEmpty ? nil : note)
        let key = attempt?.body == body ? attempt?.key ?? UUID().uuidString : UUID().uuidString
        attempt = (body, key)
        do { receipt = try await service.rate(requestID, body: body, key: key) }
        catch {
            loaded = false
            failed = true
        }
    }
}
#endif

private struct SearchAreaSheet: View {
    @ObservedObject var location: RequestLocationModel
    @Binding var browseNearby: Bool
    let onBrowsePlaces: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var placeName = ""
    @State private var savedNotice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        Text("Your search area helps match local requests. Choose GPS, enter an address, or pick a saved place.")
                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        Button {
                            browseNearby = true
                            location.useDeviceLocation()
                            dismiss()
                        } label: {
                            Label("Use my approximate location", systemImage: "location.fill")
                        }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .accessibilityIdentifier("area-use-gps")
                        caption(location.followsDeviceLocation
                                ? "Updates automatically as you move while the app is open. Sent only when you ask."
                                : "Tap above to follow your current location again.")

                        if browseNearby {
                            Button("Show PLUG directory") {
                                browseNearby = false
                                dismiss()
                            }
                            .buttonStyle(PlugButtonStyle(kind: .outline))
                        }
                    }

                    PlugDivider()

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                        Text("Enter an address, city, or ZIP").plugText(.title3)
                        AddressAutocompleteField(title: "Street address, city, or ZIP",
                                                 location: location,
                                                 fieldIdentifier: "area-address-field")
                        if let error = location.errorMessage {
                            Text(error).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button(location.isWorking ? "Finding address…" : "Use this address") {
                            Task {
                                await location.resolveAddress()
                                if location.location != nil && location.errorMessage == nil {
                                    browseNearby = true
                                    dismiss()
                                }
                            }
                        }
                        .buttonStyle(PlugButtonStyle(kind: .secondary))
                        .disabled(location.isWorking || location.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("area-use-address")

                        if let resolved = location.location, let resolvedLabel = location.label,
                           !location.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: PlugTokens.Space.s2) {
                                PlugTextField(title: "Label (e.g. Home, Work)", text: $placeName)
                                Button("Save") {
                                    let chosen = placeName.trimmingCharacters(in: .whitespacesAndNewlines)
                                    location.savePlace(name: chosen.isEmpty ? "Saved place" : chosen,
                                                       address: resolvedLabel,
                                                       latitude: resolved.latitude,
                                                       longitude: resolved.longitude)
                                    savedNotice = "Saved \(chosen.isEmpty ? "Saved place" : chosen)."
                                    placeName = ""
                                }
                                .buttonStyle(PlugButtonStyle(kind: .outline, fullWidth: false))
                            }
                        }
                        if let savedNotice {
                            caption(savedNotice)
                        }
                    }

                    if !location.savedPlaces.isEmpty {
                        PlugDivider()
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                            Text("Saved places").plugText(.title3)
                            ForEach(location.savedPlaces) { place in
                                HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                                    Button {
                                        location.setResolvedLocation(label: place.name,
                                                                     latitude: place.latitude,
                                                                     longitude: place.longitude)
                                        browseNearby = true
                                        dismiss()
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(place.name).plugText(.body).fontWeight(.semibold)
                                            Text(place.address).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        location.removeSavedPlace(place.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(PlugTokens.Color.ink600)
                                            .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove \(place.name)")
                                }
                                PlugDivider()
                            }
                        }
                    }

                    PlugDivider()

                    Button {
                        onBrowsePlaces()
                    } label: {
                        HStack {
                            Label("Browse places in Now", systemImage: "mappin.and.ellipse")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
                    .accessibilityIdentifier("area-browse-places")
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .padding(PlugTokens.Space.s6)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Search area")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .confirmationAction) { dismiss() })
        }
        .presentationDetents([.large])
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }
}
