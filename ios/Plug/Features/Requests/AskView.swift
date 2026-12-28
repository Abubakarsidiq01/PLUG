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
    @StateObject var location = RequestLocationModel()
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
    /// Loaded only to match the composer's suggestions; Home does not list places.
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
    let onProviderChange: (ProviderProfile) -> Void

    init(model: RequestModel, provider: ProviderProfile?, service: RequestServing,
         showingBooking: Bool = false, isGuest: Bool = false, onProviderChange: @escaping (ProviderProfile) -> Void) {
        self.model = model
        self.showingBooking = showingBooking
        self.provider = provider
        self.isGuest = isGuest
        self.onProviderChange = onProviderChange
        self.service = service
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
        var id: String {
            switch self {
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

    /// PLUG on cream.
    var masthead: some View {
        PlugLogotype(size: 32)
            .padding(.top, PlugTokens.Space.s1)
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
