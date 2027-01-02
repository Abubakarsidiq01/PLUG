import CoreLocation
import MapKit
import SwiftUI

/// The exact words a "Know before you go" ask sends. The phone only phrases the question; people
/// near the place answer it, and the server says Unknown when nobody can.
enum KnowBefore {
    enum Topic: String, CaseIterable, Identifiable {
        case busy, line, open, parking, other
        var id: Self { self }
        var title: String {
            switch self {
            case .busy: return "How busy is it right now?"
            case .line: return "How long is the line?"
            case .open: return "Is it open right now?"
            case .parking: return "Is parking easy?"
            case .other: return "Something else"
            }
        }
    }

    /// The place name and the free text together stay under the 500-character ask limit.
    static let maxPlace = 120
    static let maxOther = 360

    /// Cuts by unicode scalars, as the send check counts, so an emoji cannot slip past the limit.
    static func limited(_ text: String, to limit: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }

    static func question(_ topic: Topic, place: String, other: String = "") -> String? {
        let place = limited(place.trimmingCharacters(in: .whitespacesAndNewlines), to: maxPlace)
        guard !place.isEmpty else { return nil }
        switch topic {
        case .busy: return "How busy is \(place) right now?"
        case .line: return "How long is the line at \(place) right now?"
        case .open: return "Is it open right now at \(place)?"
        case .parking: return "Is parking easy at \(place) right now?"
        case .other:
            let words = limited(other.trimmingCharacters(in: .whitespacesAndNewlines), to: maxOther)
            return words.isEmpty ? nil : "At \(place): \(words)"
        }
    }

    /// "H-E-B on South Congress Avenue": the street tells people which branch is meant.
    static func placeName(_ name: String, street: String?) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let street = street?.trimmingCharacters(in: .whitespacesAndNewlines), !street.isEmpty,
              !name.localizedCaseInsensitiveContains(street) else { return limited(name, to: maxPlace) }
        return limited("\(name) on \(street)", to: maxPlace)
    }
}

/// A place from Apple Maps. The distance is worked out on the phone and is never sent.
struct NearbyPlace: Hashable {
    let name: String
    let label: String
    let category: String?
    let street: String?
    let metres: Double?
    var mapItem: MKMapItem? = nil
}

/// Browse points of interest around an approved approximate location. Name filtering stays on device.
@MainActor
final class PlaceSearch: ObservableObject {
    @Published private(set) var places: [NearbyPlace] = []
    @Published private(set) var isSearching = false
    @Published private(set) var failed = false
    private var generation = 0

    /// (category, one place, the filter's name), in the order the filters show.
    static let categories: [(MKPointOfInterestCategory, String, String)] = [
        (.cafe, "Cafe", "Cafes"), (.restaurant, "Restaurant", "Restaurants"), (.foodMarket, "Grocery", "Grocery"),
        (.pharmacy, "Pharmacy", "Pharmacies"), (.gasStation, "Gas station", "Gas"), (.fitnessCenter, "Gym", "Gyms"),
        (.bank, "Bank", "Banks"), (.postOffice, "Post office", "Post offices")
    ]
    static func name(_ category: MKPointOfInterestCategory?) -> String? {
        categories.first { $0.0 == category }?.1
    }

    /// Places farther than this from the centre are dropped: Apple Maps treats the region as a hint.
    nonisolated static let maxMetres: Double = 10_000
    /// Only places known to be within reach; one with no distance cannot be shown as nearby.
    nonisolated static func nearbyOnly(_ places: [NearbyPlace], within limit: Double = maxMetres) -> [NearbyPlace] {
        places.filter { ($0.metres ?? .greatestFiniteMagnitude) <= limit }
    }

    /// The only centre Apple Maps receives: rounded, like the location sent with an ask.
    nonisolated static func searchCentre(_ near: RequestLocation) -> CLLocationCoordinate2D {
        let coarse = near.coarsened
        return CLLocationCoordinate2D(latitude: coarse.latitude, longitude: coarse.longitude)
    }

    func load(near: RequestLocation?, only: MKPointOfInterestCategory? = nil) async {
        generation += 1
        let current = generation
        // Unrounded, for the distances worked out on the phone.
        let centre = near.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        let search: MKLocalSearch
        if let near {
            let request = MKLocalPointsOfInterestRequest(center: Self.searchCentre(near), radius: 2_000)
            request.pointOfInterestFilter = MKPointOfInterestFilter(including: only.map { [$0] } ?? Self.categories.map(\.0))
            search = MKLocalSearch(request: request)
        } else {
            places = []
            failed = false
            // A newer search with nothing to look up still ends the spinner an older one started.
            isSearching = false
            return
        }
        places = []
        isSearching = true
        do {
            let items = try await search.start().mapItems
            guard current == generation else { return }
            let found: [NearbyPlace] = items.compactMap { item in
                guard let name = item.name, !name.isEmpty else { return nil }
                let street = item.placemark.thoroughfare
                return NearbyPlace(name: name, label: KnowBefore.placeName(name, street: street),
                                   category: Self.name(item.pointOfInterestCategory),
                                   street: street,
                                   metres: centre.flatMap { centre in item.placemark.location.map { $0.distance(from: centre) } }, mapItem: item)
            }
            places = (centre == nil ? found : Self.nearbyOnly(found))
            .sorted { ($0.metres ?? .greatestFiniteMagnitude) < ($1.metres ?? .greatestFiniteMagnitude) }
            .prefix(20).map { $0 }
            failed = false
        } catch {
            guard current == generation else { return }
            places = []
            failed = (error as? MKError)?.code != .placemarkNotFound
        }
        isSearching = false
    }
}

/// "Know before you go": choose a place, choose what to check, see the exact question, and send
/// it through the same ask as the home field. Nothing is placed in the home field.
struct KnowBeforeSheet: View {
    @ObservedObject var location: RequestLocationModel
    var liveService: RequestService? = nil
    /// One ask runs at a time; while this says why, a question stays on its page instead of being sent.
    var hold: String? = nil
    var initialQuery = ""
    @State private var directory: [LivePlace] = []
    @State private var directoryFailed = false
    @State private var selectedItem: MKMapItem?
    @State private var member = false
    @State private var memberKnown = false
    /// Returns false when the question was refused, so its page stays open.
    let onSend: (String) -> Bool
    @StateObject private var search = PlaceSearch()
    @State private var query = ""
    @State private var place: String?
    @State private var kind: MKPointOfInterestCategory?
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    Text("Places").plugText(.display)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(KnowBeforeCopy.howItWorks).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
                searchField
                if let liveService, liveService.client.environment.liveChecksEnabled, !matches.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Overline("PLUG places")
                        ForEach(matches) { match in
                            let item = match.place
                            NavigationLink {
                                LiveChecksView(service: liveService, location: location,
                                               selection: match, onOther: hold != nil ? nil : { _ = onSend($0) }, resumesRunningCheck: true)
                            } label: {
                                HStack {
                                    SymbolTile(name: PlaceKind.resolve(item.name).rawValue)
                                    Text(item.name).plugText(.title3)
                                    Spacer()
                                    chevron
                                }.padding(.vertical, 8).contentShape(Rectangle())
                            }.accessibilityIdentifier("place-result-" + item.placeId)
                            PlugDivider()
                        }
                    }
                }
                if directoryFailed {
                    Button("Retry PLUG places") { Task { await loadDirectory() } }
                        .buttonStyle(PlugButtonStyle(kind: .secondary))
                }
                if !trimmedQuery.isEmpty { typedPlace }
                if trimmedQuery.isEmpty || !nearbyMatches.isEmpty { nearby }
                if let liveService, liveService.client.environment.liveChecksEnabled {
                    comparePlaces(liveService)
                    answerNearby(liveService)
                }
            }
            .knowBeforePage()
            .overlay(alignment: .top) {
                GeometryReader { proxy in
                    PlugTokens.Color.paper
                        .frame(height: proxy.safeAreaInsets.top)
                        .offset(y: -proxy.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $place) { chosen in
                KnowBeforeQuestion(place: chosen, mapItem: selectedItem, hold: hold) { question in
                    if onSend(question) { place = nil }
                }
            }
            .task { await loadDirectory() }
            .task { member = await liveService?.sessions.current()?.account.isGuest == false; memberKnown = true }
            .task(id: searchKey) {
                // Only browse nearby points of interest. Free text stays in PLUG.
                await search.load(near: near, only: kind)
            }
        }
        .tint(PlugTokens.Color.brandGreen)
        .onAppear { if query.isEmpty { query = initialQuery } }
    }

    /// No place chosen: LiveChecksView shows its place picker, which is where Compare places lives.
    private func comparePlaces(_ service: RequestService) -> some View {
        NavigationLink {
            LiveChecksView(service: service, location: location)
        } label: {
            HStack(spacing: PlugTokens.Space.s4) {
                SymbolTile(name: "arrow.left.arrow.right")
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text("Compare places").plugText(.title3)
                    Text("See two places side by side before you go.")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                chevron
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, PlugTokens.Space.s4)
            .frame(minHeight: PlugTokens.minTouchTarget)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("open-compare-places")
    }

    /// The one way into answering other people's questions. Signed-in members open it; a guest is
    /// told in one sentence what signing in unlocks.
    @ViewBuilder private func answerNearby(_ service: RequestService) -> some View {
        if member {
            NavigationLink {
                ScoutView(service: service, location: location)
            } label: {
                HStack(spacing: PlugTokens.Space.s4) {
                    SymbolTile(name: "location.circle")
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                        Text("Answer questions nearby").plugText(.title3)
                        Text("Help people near you with quick crowd and wait-time checks.")
                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    chevron
                }
                .multilineTextAlignment(.leading)
                .padding(.vertical, PlugTokens.Space.s4)
                .frame(minHeight: PlugTokens.minTouchTarget)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("open-scout")
        } else if memberKnown {
            Text("Sign in to answer questions from people nearby.")
                .plugText(.bodySmall)
                .foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A device fix older than ten minutes is treated as no location, so the list is not of somewhere else.
    private var near: RequestLocation? { location.isStale() ? nil : location.location }
    /// The list's heading: the typed address's name when the Ask screen set one, else "Near you".
    private var nearTitle: String {
        if location.location != nil, location.fixedAt == nil, let label = location.label, !label.isEmpty { return "Near \(label)" }
        return "Near you"
    }
    private var searchKey: String {
        "\(kind?.rawValue ?? "all")|\(near.map { "\($0.latitude),\($0.longitude)" } ?? "-")"
    }

    private var matches: [LiveSelection] {
        LiveSelection.matches(trimmedQuery, in: directory)
    }

    private func loadDirectory() async {
        guard let liveService, liveService.client.environment.liveChecksEnabled else { return }
        do {
            directory = try await liveService.liveDirectory()
            directoryFailed = false
        } catch { if !Task.isCancelled { directoryFailed = true } }
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
        return HStack(spacing: PlugTokens.Space.s4) {
            Image(systemName: "magnifyingglass").foregroundStyle(PlugTokens.Color.ink600).accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Search a place, or type its name").plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                TextField("", text: $query)
                    .plugText(.body)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .tint(PlugTokens.Color.brandGreen)
                    .accessibilityLabel("Search a place, or type its name")
                    .accessibilityIdentifier("kbg-search")
                    .onChange(of: query) { _, value in
                        if value.unicodeScalars.count > KnowBefore.maxPlace { query = KnowBefore.limited(value, to: KnowBefore.maxPlace) }
                    }
            }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark").font(.system(size: min(glyph, PlugTokens.Layout.iconMax), weight: .medium))
                        .foregroundStyle(PlugTokens.Color.ink600)
                        .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, PlugTokens.Space.s4)
        .frame(minHeight: PlugShape.buttonHeight)
        .background(PlugTokens.Color.card, in: shape)
        .overlay(shape.strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule))
    }

    /// The plain fallback: the name exactly as typed, for when Apple Maps has no match.
    private var typedPlace: some View {
        Button { selectedItem = nil; place = trimmedQuery } label: {
            HStack(spacing: PlugTokens.Space.s4) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text("Ask about \u{201C}\(trimmedQuery)\u{201D}").plugText(.title3)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Use the name as you typed it").plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                chevron
            }
            .multilineTextAlignment(.leading)
            .padding(PlugTokens.Space.s4)
            .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                .strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .foregroundStyle(PlugTokens.Color.ink900)
        .accessibilityIdentifier("kbg-typed-place")
    }

    private var nearbyMatches: [NearbyPlace] {
        search.places.filter { trimmedQuery.isEmpty || $0.name.localizedStandardContains(trimmedQuery) }
    }

    @ViewBuilder private var nearby: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            HStack(alignment: .firstTextBaseline) {
                Overline(nearTitle)
                Spacer()
                if search.isSearching || location.isWorking { ProgressView().controlSize(.small).tint(PlugTokens.Color.ink600) }
            }
            if near == nil {
                locationPrompt
            } else {
                filters
                if search.failed {
                    caption("Nearby places are unavailable. Enter the name above.")
                } else if search.places.isEmpty && !search.isSearching {
                    caption("No places of this kind found nearby.")
                }
            }
            if !nearbyMatches.isEmpty {
                VStack(spacing: 0) {
                    PlugDivider()
                    ForEach(Array(nearbyMatches.enumerated()), id: \.offset) { index, item in
                        NearbyPlaceRow(item: item) { selectedItem = item.mapItem; place = item.label }
                            .accessibilityIdentifier("kbg-place-\(index)")
                        PlugDivider()
                    }
                }
                caption("Places and distances from Apple Maps.")
            }
        }
        .animation(.plugSheet(reduceMotion: reduceMotion), value: search.places.count)
    }

    /// One kind of place at a time, so a pharmacy or a gas station is not buried under cafes.
    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: PlugTokens.Space.s2) {
                PlugChip(title: "All", selected: kind == nil) { kind = nil }
                    .accessibilityIdentifier("kbg-kind-all")
                ForEach(PlaceSearch.categories, id: \.0) { category in
                    PlugChip(title: category.2, selected: kind == category.0) { kind = category.0 }
                        .accessibilityIdentifier("kbg-kind-\(category.0.rawValue)")
                }
            }
            .padding(.vertical, PlugTokens.Space.s1)
        }
        // Edge to edge, so chips scroll under the sheet's sides, not under the page margin.
        .contentMargins(.horizontal, PlugTokens.Space.s6, for: .scrollContent)
        .padding(.horizontal, -PlugTokens.Space.s6)
    }

    /// Only request a device fix after an explicit tap.
    @ViewBuilder private var locationPrompt: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if location.isWorking {
                caption("Finding places near you\u{2026}")
            } else {
                if location.errorMessage != nil {
                    caption(location.accessOff ? "Location is off. Search by name above, or type the place name."
                            : "Your location is unavailable. Search by name above, or type the place name.")
                } else {
                    caption("To browse nearby places, share your approximate location with Apple Maps.")
                }
                if location.accessOff {
                    OpenSettingsButton()
                } else {
                    Button("Show places near me") { location.useDeviceLocation() }
                        .buttonStyle(PlugButtonStyle(kind: .secondary, fullWidth: false))
                        .accessibilityIdentifier("kbg-use-location")
                }
            }
        }
        .padding(.top, PlugTokens.Space.s1)
    }

    private var chevron: some View { PlaceChevron() }
}

/// One Apple Maps place, shared by Home and the Places tab.
struct NearbyPlaceRow: View {
    let item: NearbyPlace
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                SymbolTile(name: PlaceKind.resolve(item.name, category: item.category).rawValue)
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text(item.name).plugText(.title2).fixedSize(horizontal: false, vertical: true)
                    let facts = [item.category, item.metres.map { distance(Int($0)) }, item.street].compactMap { $0 }
                    if !facts.isEmpty {
                        Text(facts.joined(separator: ", ")).plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                PlaceChevron()
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, PlugTokens.Space.s4)
            .frame(minHeight: PlugTokens.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .foregroundStyle(PlugTokens.Color.ink900)
    }
}

/// iOS asks for location once, so after a No only Settings can turn it on.
struct OpenSettingsButton: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .buttonStyle(PlugButtonStyle(kind: .secondary, fullWidth: false))
    }
}

private struct PlaceChevron: View {
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = 14

    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: min(glyph, PlugTokens.Layout.iconMax), weight: .medium))
            .foregroundStyle(PlugTokens.Color.brandGreen).accessibilityHidden(true)
    }
}

/// Step 2: what to check, the exact question, and the one green action.
struct KnowBeforeQuestion: View {
    let place: String
    let mapItem: MKMapItem?
    var customOnly = false
    /// Why the question cannot be sent now; nil when it can.
    var hold: String? = nil
    let onSend: (String) -> Void
    @State private var topic: KnowBefore.Topic?
    @State private var other = ""
    /// The page's bottom safe area, keyboard included.
    @State private var bottomInset: CGFloat = 0
    @FocusState private var otherFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.bottomBarReserve) private var barReserve
    @Environment(\.dynamicTypeSize) private var typeSize

    private var question: String? { (customOnly ? .other : topic).flatMap { KnowBefore.question($0, place: place, other: other) } }
    /// Measured, not read from focus: a hardware keyboard leaves the navigation bar on screen.
    private var keyboardOpen: Bool { bottomInset > PlugNavigationBar.reserved }
    /// At accessibility text sizes a pinned reason would cover most of the page, so it sits under the header.
    private var holdInPage: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                SymbolTile(name: PlaceKind.resolve(mapItem?.name ?? place, category: PlaceSearch.name(mapItem?.pointOfInterestCategory)).rawValue, size: 56)
                Text(place).plugText(.display)
                Text("What do you want to know?").plugText(.title3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            if holdInPage, let hold { caption(hold) }
            if !customOnly {
                ForEach(KnowBefore.Topic.allCases) { choice in
                    ChoiceRow(title: choice.title, selected: topic == choice) {
                        withAnimation(.plugSheet(reduceMotion: reduceMotion)) { topic = choice }
                        otherFocused = choice == .other
                    }
                    .accessibilityIdentifier("kbg-topic-\(choice.rawValue)")
                }
            }
            if customOnly || topic == .other {
                AskTextBox(text: $other, limit: KnowBefore.maxOther, placeholder: "What do you want to check there?",
                           focus: $otherFocused, label: "Your question", id: "kbg-other-text")
                    .transition(.opacity)
            }
            QuestionPreview(question: question, empty: customOnly ? "Type a question to preview it." : "Choose one above to see your question.")
                .accessibilityIdentifier("kbg-preview")
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                caption(KnowBeforeCopy.howItWorks)
                caption(KnowBeforeCopy.location)
            }
        }
        .knowBeforePage()
        .safeAreaInset(edge: .bottom) { sendBar }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
        .navigationTitle("Your question")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .sensoryFeedback(.selection, trigger: topic)
    }

    /// The button stays in view above the navigation bar while the page scrolls, with why it is off
    /// beside it below the accessibility text sizes.
    private var sendBar: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if !holdInPage, let hold { caption(hold) }
            Button { if let question { onSend(question) } } label: { Text("Ask people nearby") }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .disabled(question == nil || hold != nil)
                .accessibilityIdentifier("kbg-send")
        }
        .padding(.horizontal, PlugTokens.Space.s6)
        .padding(.top, PlugTokens.Space.s4)
        .padding(.bottom, keyboardOpen ? PlugTokens.Space.s4 : max(PlugTokens.Space.s4, barReserve))
        .frame(maxWidth: PlugTokens.Layout.measure)
        .frame(maxWidth: .infinity)
        .background(PlugTokens.Color.paper)
    }
}

/// A category's ready-made asks: tap one to see it in the box, change any words, then send.
struct ExampleAskSheet: View {
    let title: String
    let asks: [String]
    let onSend: (String) -> Void
    @State private var text: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(title: String, asks: [String], onSend: @escaping (String) -> Void) {
        self.title = title
        self.asks = asks
        self.onSend = onSend
        _text = State(initialValue: asks.first ?? "")
    }

    private var ready: String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    Text("Start from an example").plugText(.display)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text("Tap one, change any words, then ask people nearby.").plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: PlugTokens.Space.s4) {
                    ForEach(Array(asks.enumerated()), id: \.offset) { index, ask in
                        ChoiceRow(title: ask, selected: text == ask) { text = ask }
                            .accessibilityIdentifier("example-ask-\(index)")
                    }
                }
                AskTextBox(text: $text, limit: 500, placeholder: "Tell us what you need\u{2026}",
                           focus: $focused, label: "Your ask", id: "example-ask-text")
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    Button { if let ready { onSend(ready); dismiss() } } label: { Text("Ask people nearby") }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .disabled(ready == nil)
                        .accessibilityIdentifier("example-ask-send")
                    caption(KnowBeforeCopy.location)
                }
            }
            .knowBeforePage()
            .knowBeforeChrome(title) { dismiss() }
        }
        .tint(PlugTokens.Color.brandGreen)
        .knowBeforePresentation()
        .sensoryFeedback(.selection, trigger: text) { old, new in asks.contains(new) && old != new }
    }
}

private enum KnowBeforeCopy {
    static let howItWorks = "People near the place answer. If nobody can, PLUG says Unknown."
    static let location = "When you ask, PLUG receives your question and approximate location."
}

/// A large choice: the words on the left, an open or filled green circle on the right.
private struct ChoiceRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = PlugTokens.Layout.icon

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
        Button(action: action) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                Text(title).plugText(.body).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                let size = min(glyph, PlugTokens.Layout.iconMax)
                if selected {
                    DrawnCheck(size: size, circled: true)
                } else {
                    Circle().strokeBorder(PlugTokens.Color.ruleControl, lineWidth: 1.5)
                        .frame(width: size, height: size).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, PlugTokens.Space.s4)
            .padding(.vertical, PlugTokens.Space.s4)
            .frame(maxWidth: .infinity, minHeight: PlugShape.choiceHeight, alignment: .leading)
            .background(selected ? PlugTokens.Color.card : .clear, in: shape)
            .overlay(shape.strokeBorder(selected ? PlugTokens.Color.brandGreen : PlugTokens.Color.rule300,
                                        lineWidth: selected ? PlugShape.focusRule : PlugShape.rule))
            .contentShape(shape)
        }
        .buttonStyle(PlugPressStyle())
        .foregroundStyle(PlugTokens.Color.ink900)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The exact words that will be sent, in the serif, on sand.
private struct QuestionPreview: View {
    let question: String?
    let empty: String
    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            Text("You will ask").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            if let question {
                Text(question).plugText(.title).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            } else {
                Text(empty).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(PlugTokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PlugTokens.Color.sunk, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// A sand box like the home field, with a label above and a character count once it is long.
private struct AskTextBox: View {
    @Binding var text: String
    let limit: Int
    let placeholder: String
    var focus: FocusState<Bool>.Binding
    let label: String
    let id: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            Text(label).plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                TextField("", text: $text, axis: .vertical)
                    .plugText(.body)
                    .lineLimit(2...6)
                    .focused(focus)
                    .tint(PlugTokens.Color.brandGreen)
                    .accessibilityLabel(label)
                    .accessibilityIdentifier(id)
                    .onChange(of: text) { _, value in
                        if value.unicodeScalars.count > limit { text = KnowBefore.limited(value, to: limit) }
                    }
            }
            .padding(PlugTokens.Space.s4)
            .background(PlugTokens.Color.card, in: shape)
            .overlay(shape.strokeBorder(focus.wrappedValue ? PlugTokens.Color.brandGreen : PlugTokens.Color.ruleControl,
                                        lineWidth: focus.wrappedValue ? PlugShape.focusRule : PlugShape.rule))
            .overlay(shape.strokeBorder(focus.wrappedValue ? PlugTokens.Color.brandGreen : .clear, lineWidth: PlugShape.focusRule))
            if text.unicodeScalars.count > limit - 60 {
                caption("\(text.unicodeScalars.count) of \(limit) characters")
            }
        }
    }
}

private extension View {
    func knowBeforeChrome(_ title: String, close: @escaping () -> Void) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .topBarLeading,
                                        id: "sheet-close", action: close))
    }

    /// The sheets' shared page: one readable column on paper that scrolls the keyboard away.
    func knowBeforePage() -> some View {
        ScrollView {
            self.foregroundStyle(PlugTokens.Color.ink900)
                .padding(.horizontal, PlugTokens.Space.s6)
                .padding(.top, PlugTokens.Space.s2)
                .padding(.bottom, PlugTokens.Space.s8)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(PlugTokens.Color.paper)
    }

    func knowBeforePresentation() -> some View {
        presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationBackground(PlugTokens.Color.paper)
            .presentationCornerRadius(PlugShape.sheet)
    }
}
