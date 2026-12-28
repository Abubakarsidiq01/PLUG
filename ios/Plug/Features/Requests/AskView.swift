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
    @StateObject var location: RequestLocationModel
    @StateObject var voice = VoiceDictation()
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.openURL) var openURL
    @FocusState var textFocused: Bool
    @State var locatingDraft: String?
    @State var showValidation = false
    @State var comparingOffers = false
    @State var offerOrder = OfferOrder.soonest
    @State var showArea = false
    /// Loaded only to match the composer's suggestions; Home does not list PLUG places.
    @State var directory: [LivePlace] = []
    @State var liveSelection: LiveSelection?
    @State var selectedOffer: ServiceOffer?
    @State var toast: String?
    @State var cancellation: ServiceRequest?
    @Environment(\.dismiss) var dismiss
    let showingBooking: Bool
    @State var ratingActive = false
    enum OfferOrder: String, CaseIterable { case soonest = "Soonest first", suggested = "For you", price = "Lowest price", distance = "Closest" }
    @Environment(\.dynamicTypeSize) var typeSize
    @ScaledMetric(relativeTo: .body) var clearGlyph: CGFloat = PlugTokens.Layout.iconSmall
    /// The answer is a pushed page, so the system back button and edge swipe both return home.
    @State var path: [Page] = []
    enum Page: Hashable { case answer }
    let service: RequestServing

    var isGuest: Bool = false
    /// Opens the Places tab on Home's search area.
    let onSeeAllPlaces: (RequestLocationModel) -> Void
    let onProviderChange: (ProviderProfile) -> Void

    init(model: RequestModel, provider: ProviderProfile?, service: RequestServing,
         showingBooking: Bool = false, isGuest: Bool = false,
         onSeeAllPlaces: @escaping (RequestLocationModel) -> Void = { _ in },
         onProviderChange: @escaping (ProviderProfile) -> Void) {
        self.onSeeAllPlaces = onSeeAllPlaces
        self.model = model
        self.showingBooking = showingBooking
        self.provider = provider
        self.isGuest = isGuest
        self.onProviderChange = onProviderChange
        self.service = service
        _location = StateObject(wrappedValue: RequestLocationModel(userId: (service as? RequestService)?.userId))
    }
    /// The one disclosure left from the preview: shown only where example (seed) offers appear.
    static let exampleNote = "Example offers can't be booked."
    @State var tileTaps = 0
    /// One category's example asks. The sheet sends its ask itself; nothing is put in the home
    /// field for the person to notice.
    @State var sheet: AskSheet?
    @State var pendingAsk: String?
    enum AskSheet: Identifiable {
        case examples(title: String, asks: [String])
        case nearby(NearbyPlace)
        var id: String {
            switch self {
            case .examples(let title, _): return title
            case .nearby(let place): return "nearby-\(place.name)-\(place.street ?? "")"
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
        .task(id: model.pendingSubmit) {
            guard model.pendingSubmit, !showingBooking else { return }
            model.pendingSubmit = false
            ask()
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

    var shouldAnnounceAskSent: Bool {
        model.request?.clarification == nil && model.askQuestion == nil && model.hasActiveAsk
    }

    var askNavigation: some View {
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
                case .examples(let title, let asks):
                    ExampleAskSheet(title: title, asks: asks) { pendingAsk = $0 }
                case .nearby(let place):
                    NavigationStack {
                        KnowBeforeQuestion(place: place.label, mapItem: place.mapItem) {
                            pendingAsk = $0
                            sheet = nil
                        }
                        .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .topBarLeading,
                                                    id: "sheet-close") { sheet = nil })
                    }
                    .tint(PlugTokens.Color.brandGreen)
                    .presentationDetents([.large])
                    .presentationBackground(PlugTokens.Color.paper)
                    .presentationCornerRadius(PlugShape.sheet)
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
                        }
                }
            }
        }
        .sheet(isPresented: $showArea) {
            SearchAreaSheet(location: location)
        }
        .onChange(of: showArea) { _, open in
            if open { locatingDraft = nil }
        }
        // Active means the Ask tab is on screen; attached to the stack, not a page in it.
        .task {
            if model.openAnswer { path = [.answer]; model.openAnswer = false }
            location.startFollowingIfAuthorized()
        }
        .task {
            guard let live = service as? RequestService, live.client.environment.liveChecksEnabled,
                  let found = try? await live.liveDirectory() else { return }
            directory = found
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
            // An address lookup outlives pauseFollowing(); without its draft it sends nothing.
            locatingDraft = nil
            location.pauseFollowing()
        }
    }

    // MARK: 1. Ask

    var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    masthead
                    homeTitle
                    if !stillAsking { composer }
                    failure
                }
                if model.hasActiveAsk { resumeCard }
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

    /// PLUG on cream, with the search area beside it, or under it when large text does not fit.
    /// A running request keeps the area it was sent with, so the button is not offered then.
    var masthead: some View {
        Group {
            if stillAsking {
                PlugLogotype(size: 32)
            } else {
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
            }
        }
        .padding(.top, PlugTokens.Space.s1)
    }

    var areaLabel: String {
        if !location.isStale() {
            if let area = location.areaName, !area.isEmpty { return area }
            if location.fixedAt == nil, let label = location.label, !label.isEmpty { return label }
        }
        return location.fixedAt == nil ? "Set location" : "Near me"
    }

    private func areaChip(lines: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
        return Button { showArea = true } label: {
            HStack(spacing: PlugTokens.Space.s2) {
                Image(systemName: "location.fill").font(.caption)
                    .foregroundStyle(PlugTokens.Color.brandGreen).accessibilityHidden(true)
                Text(areaLabel).plugText(.label).fontWeight(.medium)
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .multilineTextAlignment(.leading)
                    .lineLimit(lines)
                    .fixedSize(horizontal: lines == 1, vertical: true)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    .foregroundStyle(PlugTokens.Color.ink600).accessibilityHidden(true)
            }
            .padding(.horizontal, PlugTokens.Space.s3)
            .padding(.vertical, PlugTokens.Space.s1)
            .frame(minHeight: PlugTokens.minTouchTarget - 6)
            .background(PlugTokens.Color.sunk, in: shape)
            .overlay(shape.strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule))
            .frame(minHeight: PlugTokens.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .disabled(sending)
        .accessibilityLabel("Search area: \(areaLabel)")
        .accessibilityHint("Opens the search area")
        .accessibilityIdentifier("home-area")
    }

    var homeTitle: some View {
        Text(stillAsking ? "Your request" : "What do you need?")
            .plugText(.hero)
            .minimumScaleFactor(0.85)
            .foregroundStyle(PlugTokens.Color.ink900)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("ask-home-title")
    }
}
