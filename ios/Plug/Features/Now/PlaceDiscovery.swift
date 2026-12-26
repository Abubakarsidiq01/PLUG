import SwiftUI

enum PlaceKind: String, CaseIterable {
    case gym = "dumbbell.fill", post = "envelope.fill", hospital = "cross.case.fill"
    case pharmacy = "pills.fill", cafe = "cup.and.saucer.fill", restaurant = "fork.knife"
    case market = "cart.fill", bank = "building.columns.fill", gas = "fuelpump.fill"
    case dmv = "car.fill", office = "building.2.fill", library = "books.vertical.fill"
    case school = "graduationcap.fill", airport = "airplane", hotel = "bed.double.fill"
    case park = "tree.fill", shop = "storefront.fill", place = "mappin.circle.fill"

    static func resolve(_ name: String, category: String? = nil) -> Self {
        if let category {
            let known = resolve(category)
            if known != .place { return known }
        }
        let text = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let words = Set(text.split { !$0.isLetter }.map(String.init))
        func has(_ terms: String...) -> Bool { !words.isDisjoint(with: terms) }
        if has("gym", "gyms", "fitness", "crossfit", "yoga", "pilates", "workout", "ymca") { return .gym }
        if has("usps") || text.contains("post office") { return .post }
        if has("hospital", "clinic", "emergency", "medical") { return .hospital }
        if has("pharmacy", "walgreens", "cvs") { return .pharmacy }
        if has("coffee", "cafe", "espresso", "bakery", "starbucks") { return .cafe }
        if has("dining", "restaurant", "cafeteria", "pizza", "grill", "burger") { return .restaurant }
        if has("dmv") { return .dmv }
        if has("office", "headquarters", "hq") { return .office }
        if has("walmart", "market", "groceries", "grocery", "supermarket", "costco", "kroger", "aldi") { return .market }
        if has("bank", "atm") { return .bank }
        if has("gas", "fuel") { return .gas }
        if has("library") { return .library }
        if has("university", "school", "college") { return .school }
        if has("airport") { return .airport }
        if has("hotel", "motel", "inn") { return .hotel }
        if has("park", "playground") { return .park }
        if has("mall", "store", "shop", "target") { return .shop }
        return .place
    }

    var topic: LiveTopic {
        switch self {
        case .market, .restaurant, .cafe, .bank, .post, .dmv, .pharmacy, .shop: .line
        default: .busy
        }
    }
}

extension LivePlace {
    var primaryTopic: LiveTopic { PlaceKind.resolve(name).topic }
}

@MainActor
enum FeaturedReports {
    static func load(_ places: [LivePlace],
                     fetch: @escaping @MainActor (LivePlace) async throws -> NowResult,
                     receive: (String, NowResult?) -> Void) async {
        await withTaskGroup(of: (String, NowResult?).self) { group in
            for place in places.prefix(3) {
                _ = group.addTaskUnlessCancelled {
                    let report = try? await fetch(place)
                    return (place.placeId, report)
                }
            }
            for await (id, report) in group {
                guard !Task.isCancelled else { return }
                receive(id, report)
            }
        }
    }
}

struct PlaceDirectory: View {
    let service: RequestService?
    let nearby: [NearbyPlace]
    let openNearby: (NearbyPlace) -> Void
    let search: () -> Void
    let select: (LiveSelection) -> Void
    @Binding var places: [LivePlace]
    @State private var answers: [String: NowResult] = [:]
    @State private var loading = true
    @State private var directoryFailed = false
    @State private var reportsFailed = false
    @State private var reportRetry = 0
    private struct ReportsKey: Equatable {
        let placeIds: [String]
        let retry: Int
    }
    @State private var reload = 0
    @Binding var saved: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !places.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                        Text("Places now").plugText(.title)
                            .accessibilityAddTraits(.isHeader)
                        Label("Live Scouts", systemImage: "person.2.wave.2")
                            .plugText(.caption)
                            .foregroundStyle(PlugTokens.Color.brandGreen)
                    }
                    Spacer()
                    Button(action: search) {
                        Text("See all").plugText(.bodySmall).fontWeight(.semibold).frame(minHeight: PlugTokens.minTouchTarget)
                    }
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                }
                .padding(.bottom, PlugTokens.Space.s1)
            }
            if loading && places.isEmpty && (service?.client.environment.liveChecksEnabled == true) {
                ProgressView().padding(.vertical)
            }
            ForEach(featured, id: \.placeId) { place in
                Button { select(LiveSelection(place: place, topic: nil)) } label: {
                    placeRow(name: place.name, detail: place.primaryTopic.label,
                             answer: answers[place.placeId]?.answer)
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("directory-" + place.placeId)
                PlugDivider()
            }
            if !places.isEmpty && (directoryFailed || reportsFailed) {
                Button("Couldn’t load all reports. Retry") {
                    if directoryFailed { reload += 1 } else { reportRetry += 1 }
                }.frame(minHeight: 44)
            }
            if !nearby.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text("Nearby in Maps").plugText(.title2)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("Apple Maps").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                }
                .padding(.top, PlugTokens.Space.s4)
                .padding(.bottom, PlugTokens.Space.s1)
                ForEach(nearby, id: \.self) { place in
                    Button { openNearby(place) } label: {
                        placeRow(name: place.name, category: place.category,
                                 detail: [place.metres.map { distance(Int($0)) }, place.category]
                                    .compactMap { $0 }.joined(separator: ", "), answer: nil)
                    }.buttonStyle(.plain)
                    PlugDivider()
                }
            }
            browseAllRow
        }
        // Search still uses the directory when nearby results are also shown.
        .task(id: reload) { await loadDirectory() }
        .task(id: ReportsKey(placeIds: featured.map(\.placeId).sorted(), retry: reportRetry)) {
            guard let service, service.client.environment.liveChecksEnabled else { return }
            reportsFailed = false
            let visible = featured
            answers = answers.filter { id, _ in visible.contains { $0.placeId == id } }
            await FeaturedReports.load(visible) { place in
                try await service.nowResult(place.placeId, topic: place.primaryTopic)
            } receive: { id, report in
                answers[id] = report
                if report == nil { reportsFailed = true }
            }
        }
    }

    private var browseAllRow: some View {
        Button(action: search) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                SymbolTile(name: "mappin.and.ellipse", size: 52)
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text("Browse all places").plugText(.title2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Pick a place, choose what to check, and ask people nearby.")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(PlugTokens.Color.brandGreen)
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(PlugTokens.Color.ink900)
            .padding(.vertical, PlugTokens.Space.s3)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .accessibilityLabel("Browse all places")
        .accessibilityIdentifier("ask-example-place")
        .accessibilityHint("Opens a place search. Nothing is sent until you ask.")
    }

    private func placeRow(name: String, category: String? = nil, detail: String, answer: PlaceAnswer?) -> some View {
        HStack(spacing: PlugTokens.Space.s3) {
            SymbolTile(name: PlaceKind.resolve(name, category: category).rawValue, size: 52)
            PlaceAnswerClock(deadline: answer?.expiresAt) { now in
                let current = answer?.current(at: now)
                HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                        Text(name)
                            .plugText(.title3)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(detail.isEmpty ? "Tap to check" : detail)
                            .font(.subheadline)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(current?.value ?? "Check")
                        .font(.headline)
                        .foregroundStyle(PlugTokens.Color.brandGreen)
                        .fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, PlugTokens.Space.s3)
        .contentShape(Rectangle()).multilineTextAlignment(.leading)
    }

    private var featured: [LivePlace] {
        Array(places.sorted { saved.contains($0.placeId) && !saved.contains($1.placeId) }.prefix(3))
    }

    private func loadDirectory() async {
        loading = true
        directoryFailed = false
        defer { if !Task.isCancelled { loading = false } }
        guard let service, service.client.environment.liveChecksEnabled else { return }
        do {
            let directory = try await service.liveDirectory()
            try Task.checkCancellation()
            places = directory
        } catch {
            if !Task.isCancelled { directoryFailed = true }
        }
    }
}

struct PlaceTrends: Decodable {
    struct Hour: Decodable { let hourUtc: Int; let option: String }
    let hours: [Hour]

    func levels(for topic: LiveTopic) throws -> [Int: Int] {
        var levels: [Int: Int] = [:]
        for hour in hours {
            guard (0..<24).contains(hour.hourUtc), levels[hour.hourUtc] == nil,
                  let level = topic.options.firstIndex(where: { $0.0 == hour.option }) else {
                throw APIError.contractViolation(requestID: nil)
            }
            levels[hour.hourUtc] = level
        }
        return levels
    }
}

private struct HourlyChart: View {
    let levels: [Int: Int]
    let topic: LiveTopic
    let now: Date
    @State private var selected: Int?

    // Anchor the UTC buckets to today's device offset, including half-hour time zones.
    private var start: Date {
        let midnight = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        return Date(timeIntervalSince1970: floor(midnight / 3600) * 3600)
    }

    private func time(_ index: Int) -> Date { start.addingTimeInterval(Double(index) * 3600) }
    private func level(_ index: Int) -> Int? { levels[Int(time(index).timeIntervalSince1970 / 3600) % 24] }
    private var current: Int { (Int(floor(now.timeIntervalSince(start) / 3600)) + 24) % 24 }
    private func summary(_ index: Int) -> String {
        let value = level(index).map { topic.options[$0].1 } ?? "No reports"
        return time(index).formatted(date: .omitted, time: .shortened) + ", " + value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            HStack(alignment: .bottom, spacing: PlugTokens.Space.s1) {
                ForEach(0..<24, id: \.self) { index in
                    let height = level(index).map { CGFloat($0 + 1) * 76 / CGFloat(topic.options.count) } ?? 0
                    let focus = index == (selected ?? current)
                    VStack(spacing: PlugTokens.Space.s1) {
                        RoundedRectangle(cornerRadius: PlugTokens.Radius.badge / 2, style: .continuous)
                            .fill(PlugTokens.Color.brandGreen.opacity(focus ? 1 : 0.38))
                            .frame(height: height)
                        RoundedRectangle(cornerRadius: PlugTokens.Radius.badge / 2, style: .continuous)
                            .fill(index == current ? PlugTokens.Color.brandGreen : PlugTokens.Color.rule300)
                            .frame(height: PlugTokens.Space.s1)
                    }
                }
            }
            .frame(height: 84, alignment: .bottom)
            .contentShape(Rectangle())
            .overlay {
                GeometryReader { geo in
                    Color.clear.contentShape(Rectangle()).onTapGesture { point in
                        selected = min(23, max(0, Int(point.x * 24 / max(1, geo.size.width))))
                    }
                }
            }
            HStack {
                ForEach([0, 6, 12, 18], id: \.self) { index in
                    Text(time(index), format: .dateTime.hour()).frame(maxWidth: .infinity, alignment: .leading)
                }
            }.font(.caption).foregroundStyle(PlugTokens.Color.ink600)
            Text((selected == nil ? "Now, " : "") + summary(selected ?? current)).font(.subheadline.bold())
            caption("Typical ranges in your time zone. Tap a bar for details. Gaps mean too few reports.")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Typical ranges by hour")
        .accessibilityValue(summary(selected ?? current))
        .accessibilityAdjustableAction { direction in
            selected = ((selected ?? current) + (direction == .increment ? 1 : 23)) % 24
        }
    }
}

/// Matches the discrete ranges Scouts can actually report. A shorter wait also
/// satisfies a maximum, but crowd, parking and opening states are exact.
struct WatchGoal: Identifiable, Equatable {
    let topic: LiveTopic
    let option: String
    let title: String
    var id: String { topic.rawValue + "." + option }

    static func choices(for topic: LiveTopic) -> [Self] {
        var choices = topic.options.map { key, value in
            let title: String
            switch (topic, key) {
            case (.parking, _): title = "Parking is " + value.lowercased()
            case (.busy, _): title = "It’s " + (key == "moderate" ? "moderately busy" : value.lowercased())
            case (.open, _): title = "It’s " + value.lowercased()
            case (.line, "none"): title = "No wait"
            case (.line, "31+"): title = "Wait is 31+ min"
            default: title = "Wait is " + (key.split(separator: "-").last.map(String.init) ?? value) + " min or less"
            }
            return Self(topic: topic, option: key, title: title)
        }
        if topic == .parking {
            choices.insert(Self(topic: topic, option: "available", title: "Parking is easy or limited"), at: 0)
        }
        return choices
    }

    var watchingTitle: String {
        if option == "none" { return "Alert me when there’s no wait" }
        if topic == .line { return "Alert me when the " + title.lowercased() }
        return "Alert me when " + title.lowercased()
    }

    func matches(_ answer: PlaceAnswer?, at date: Date) -> Bool {
        guard let report = answer?.current(at: date),
              report.truthLabel == .confirmed || report.truthLabel == .recent,
              let actual = topic.options.firstIndex(where: { $0.1 == report.value }) else { return false }
        if topic == .parking && option == "available" { return actual < 2 }
        guard let target = topic.options.firstIndex(where: { $0.0 == option }) else { return false }
        return topic == .line && option != "31+" ? actual <= target : actual == target
    }
}

struct VisitWatch: View {
    let service: RequestService
    let place: String
    let name: String
    let topic: LiveTopic
    let answer: PlaceAnswer?
    let refresh: () async throws -> PlaceAnswer?
    @Environment(\.scenePhase) private var phase
    @State private var levels: [Int: Int]?
    @State private var failed = false
    @State private var retry = 0
    @State private var deadline: Date?
    @State private var message: String?
    @State private var choosing = false
    @State private var goal: WatchGoal?
    @State private var matched: PlaceAnswer?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if topic.hasHistory {
                PlugDivider()
                Text(topic == .busy ? "Typical crowd by hour" : "Typical wait by hour")
                    .plugText(.title2)
                if let levels, !levels.isEmpty {
                    TimelineView(.everyMinute) { context in
                        HourlyChart(levels: levels, topic: topic, now: context.date)
                    }
                } else if failed {
                    Button("Retry hourly reports") { retry += 1 }
                        .buttonStyle(PlugButtonStyle(kind: .secondary, fullWidth: false))
                } else if levels == nil {
                    ProgressView()
                } else {
                    caption("Not enough history yet. Each hour needs reports from several Scouts over several days.")
                }
            }
            if let goal, let deadline {
                Label(goal.watchingTitle, systemImage: "bell.fill").font(.headline)
                Text("Watching until \(deadline, style: .time) on this screen.").font(.subheadline)
                Button("Stop watching") { stop() }.buttonStyle(PlugButtonStyle(kind: .outline))
            } else {
                Button { choosing = true } label: {
                    Label("Set an alert", systemImage: "bell")
                }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .confirmationDialog("Notify me when…", isPresented: $choosing, titleVisibility: .visible) {
                    ForEach(WatchGoal.choices(for: topic)) { choice in
                        Button(choice.title) {
                            message = nil
                            goal = choice
                            deadline = Date.now.addingTimeInterval(900)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("\(name), \(topic.label). Only recent or confirmed Scout reports trigger alerts.")
                }
            }
            caption(message ?? "Checks every minute for a short while. Leaving this screen or changing the question ends the alert.")
        }
        .task(id: retry) {
            guard topic.hasHistory else { return }
            failed = false
            do { levels = try await service.trends(place, topic: topic) }
            catch { if !Task.isCancelled { failed = true } }
        }
        .onChange(of: answer) { _, report in
            if phase == .active { evaluate(report) }
        }
        .onDisappear { stop() }
        .task(id: phase == .active ? deadline : nil) {
            guard phase == .active, let until = deadline else { return }
            evaluate(answer)
            while !Task.isCancelled, deadline == until, Date.now < until {
                do {
                    try await Task.sleep(for: .seconds(min(60, max(0, until.timeIntervalSinceNow))))
                    guard !Task.isCancelled, deadline == until, Date.now < until else { break }
                    let report = try await refresh()
                    guard !Task.isCancelled, deadline == until else { return }
                    evaluate(report)
                } catch {
                    guard !Task.isCancelled, deadline == until else { return }
                    stop()
                    message = "Watch stopped. Refresh to check the connection."
                    return
                }
            }
            if !Task.isCancelled, deadline == until {
                stop()
                message = "Watch ended. No matching report arrived."
            }
        }
        .alert("Report for \(name)", isPresented: Binding(get: { matched != nil }, set: { if !$0 { matched = nil } })) {
            Button("OK") { matched = nil }
        } message: {
            if let matched { Text("\(topic.label), \(matched.value), \(matched.truthLabel.title)") }
        }
    }

    private func evaluate(_ report: PlaceAnswer?) {
        guard let deadline, deadline > .now, goal?.matches(report, at: .now) == true else { return }
        matched = report
        stop()
    }

    private func stop() {
        deadline = nil
        goal = nil
    }
}
