import SwiftUI

enum LiveTopic: String, Codable, CaseIterable {
    case busy, line, open, parking

    var title: String {
        switch self {
        case .busy: "How busy is it?"
        case .line: "How long is the line?"
        case .open: "Is it open right now?"
        case .parking: "Is parking easy?"
        }
    }
    var options: [(String, String)] {
        switch self {
        case .busy: [("quiet", "Quiet"), ("moderate", "Moderate"), ("busy", "Busy")]
        case .line: [("none", "No wait"), ("1-5", "1–5 min"), ("6-10", "6–10 min"),
                     ("11-15", "11–15 min"), ("16-30", "16–30 min"), ("31+", "31+ min")]
        case .open: [("open", "Open"), ("closed", "Closed")]
        case .parking: [("easy", "Easy"), ("limited", "Limited"), ("full", "Full")]
        }
    }
}

struct LivePlace: Decodable, Hashable {
    let placeId: String
    let name: String

    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: #/plc_[a-zA-Z0-9-]{1,60}/#) != nil
    }

    static func validList(_ places: [Self], limit: Int) -> Bool {
        let names = places.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return places.count <= limit && Set(places.map(\.placeId)).count == places.count
            && Set(names).count == places.count && !names.contains("")
            && places.allSatisfy { validID($0.placeId) && $0.name.unicodeScalars.count <= 120 }
    }
}

struct LiveContext: Decodable, Equatable {
    let topic: LiveTopic
    let places: [LivePlace]

    var isValid: Bool {
        LivePlace.validList(places, limit: 10)
    }
}

extension LiveTopic {
    var label: String {
        switch self {
        case .busy: "Crowds"
        case .line: "Wait time"
        case .open: "Open or closed"
        case .parking: "Parking"
        }
    }

    var symbol: String {
        switch self {
        case .busy: "person.3.fill"
        case .line: "clock"
        case .open: "door.left.hand.open"
        case .parking: "parkingsign.circle.fill"
        }
    }

    var hasHistory: Bool { self == .busy || self == .line }

    /// Only explicit topic words outside the place name count. Ambiguity goes to the chooser.
    static func intent(in text: String) -> LiveTopic? {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        var topics: [Self] = []
        let parking = !words.isDisjoint(with: ["parking", "parked", "park"])
        if parking { topics.append(.parking) }
        if !words.isDisjoint(with: ["crowd", "crowded", "crowds", "busy", "quiet", "packed", "occupancy"]) { topics.append(.busy) }
        if !words.isDisjoint(with: ["wait", "waiting", "line", "queue", "checkout", "delay"]) { topics.append(.line) }
        let parkingSpace = parking && !words.isDisjoint(with: ["spot", "spots", "space", "spaces"])
        if !parkingSpace && !words.isDisjoint(with: ["open", "opens", "closed", "closing", "hours"]) { topics.append(.open) }
        return topics.count == 1 ? topics.first : nil
    }
}

struct LiveSelection: Identifiable {
    let place: LivePlace
    let topic: LiveTopic?
    var id: String { place.placeId + "." + (topic?.rawValue ?? "choose") }

    static func matches(_ query: String, in directory: [LivePlace]) -> [Self] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        return directory.compactMap { item in
            if text.isEmpty || item.name.localizedStandardContains(text) {
                return Self(place: item, topic: nil)
            }
            let name = item.name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            let padded = " " + normalized + " "
            guard !name.isEmpty, padded.contains(" " + name + " ") else { return nil }
            let question = padded.replacingOccurrences(of: " " + name + " ", with: " ")
            return Self(place: item, topic: LiveTopic.intent(in: question))
        }
    }
}

struct LiveCheck: Decodable {
    enum Status: String, Decodable { case asking, stopped, closed }
    let checkId: String
    let placeId: String
    let topic: LiveTopic
    let status: Status
    let progress: PlaceQuestion.Progress
    let expiresAt: Date
    let result: NowResult?

    func validated() throws -> Self {
        guard LivePlace.validID(placeId), checkId.wholeMatch(of: #/chk_[a-zA-Z0-9-]{1,60}/#) != nil,
              (0...5).contains(progress.notified), (0...progress.notified).contains(progress.opened),
              (0...progress.opened).contains(progress.answered), (status == .closed) == (result != nil)
        else { throw APIError.contractViolation(requestID: nil) }
        guard result?.webAnswer == nil || progress.answered == 0 else {
            throw APIError.contractViolation(requestID: nil)
        }
        _ = try result?.validated()
        return self
    }
}

struct ScoutTask: Decodable {
    let taskId: String
    let placeName: String
    let topic: LiveTopic
    let expiresAt: Date
}

struct ScoutPresence: Encodable {
    let enabled: Bool
    let initials: String?
    let latitude: Double?
    let longitude: Double?

    init(initials: String, location: RequestLocation) {
        enabled = true
        self.initials = initials
        latitude = (location.latitude * 1000).rounded() / 1000
        longitude = (location.longitude * 1000).rounded() / 1000
    }

    init() { enabled = false; initials = nil; latitude = nil; longitude = nil }
}

struct LiveChecksView: View {
    let service: RequestService
    @ObservedObject var location: RequestLocationModel
    var selection: LiveSelection?
    var onOther: ((String) -> Void)?
    @State private var choseTopic = false
    @State private var otherCheck: LiveCheck?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @State private var places: [LivePlace] = []
    @State private var place = ""
    @State private var topic = LiveTopic.busy
    @State private var result: NowResult?
    @State private var alternative: LivePlace?
    @State private var comparison: NowResult?
    @State private var check: LiveCheck?
    @State private var startKey = UUID().uuidString
    @State private var member = false
    @State private var working = false
    @State private var notice = ""
    @State private var loaded = false
    @State private var pollingPaused = false

    // Only the opaque check reference survives dismissal. Reauthorize every read.
    private var recoveryKey: String {
        "live-check." + (service.client.environment.baseURL?.absoluteString ?? "") + "." + service.userId
    }

    private var asking: Bool { check?.status == .asking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugShape.cardPadding) {
                if let selection {
                    HStack(spacing: PlugTokens.Space.s3) {
                        SymbolTile(name: PlaceKind.resolve(selection.place.name).rawValue, size: 56)
                        Text(selection.place.name).plugText(.display)
                            .accessibilityAddTraits(.isHeader)
                    }
                    PlugDivider()
                } else {
                    Text("Now").plugText(.hero)
                        .accessibilityAddTraits(.isHeader)
                }
                if !notice.isEmpty { Text(notice).plugText(.body).accessibilityIdentifier("live-notice") }
                if !loaded {
                    if !working && !notice.isEmpty {
                        Button("Try again") { Task { await load() } }.buttonStyle(PlugButtonStyle(kind: .outline))
                    }
                } else if places.isEmpty {
                    Text("No places are approved for Live Checks yet. You can still ask a regular place question.")
                } else {
                    if !asking {
                        if selection == nil { placePicker }
                        topicChooser
                    }
                    if choseTopic || asking { requester }
                }
                if selection == nil { PlugDivider() }
                if member && selection == nil {
                    NavigationLink {
                        ScoutView(service: service, location: location)
                    } label: {
                        Label("Scout nearby", systemImage: "location.circle")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
                    .accessibilityIdentifier("open-scout")
                } else if loaded && selection == nil {
                    Text("Scouts are signed-in members who answer quick crowd and wait-time checks nearby. Sign in to join as a Scout.")
                        .plugText(.bodySmall)
                        .foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if working { ProgressView().accessibilityLabel("Updating") }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
            .disabled(working)
        }
        .background(PlugTokens.Color.paper)
        .overlay(alignment: .top) {
            if selection == nil {
                GeometryReader { proxy in
                    PlugTokens.Color.paper
                        .frame(height: proxy.safeAreaInsets.top)
                        .offset(y: -proxy.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
        }
        .toolbar(selection == nil ? .hidden : .visible, for: .navigationBar)
        .navigationTitle("Now").navigationBarTitleDisplayMode(.inline)
        .task {
            if !loaded || (selection == nil && UserDefaults.standard.string(forKey: recoveryKey) != check?.checkId) {
                reset()
                choseTopic = false
                otherCheck = nil
                loaded = false
                await load()
            }
        }
        .onChange(of: check?.status) { _, status in
            if status == .closed || status == .stopped,
               UserDefaults.standard.string(forKey: recoveryKey) == check?.checkId {
                UserDefaults.standard.removeObject(forKey: recoveryKey)
            }
        }
        .task(id: phase == .active && asking && !pollingPaused ? check?.checkId : nil) {
            guard let id = check?.checkId, phase == .active, !pollingPaused else { return }
            while !Task.isCancelled && asking {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard !working, check?.checkId == id, asking else { continue }
                do {
                    try await refresh(id, automatic: true)
                } catch {
                    guard !Task.isCancelled, asking, check?.checkId == id else { return }
                    if working { continue }
                    pollingPaused = true
                    notice = "Couldn’t update this check. Tap Refresh to retry."
                    // Wait for a manual retry after errors, including rate limits.
                    return
                }
            }
        }
    }

    private var topicChooser: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What would you like to check?").plugText(.title3)
            let columns = typeSize.isAccessibilitySize ? 1 : 2
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: columns), spacing: 8) {
                ForEach(LiveTopic.allCases, id: \.self) { option in
                    let active = choseTopic && topic == option
                    Button {
                        guard !working, !asking, !active else { return }
                        reset()
                        topic = option
                        choseTopic = true
                        Task { await run { result = try await service.nowResult(place, topic: option) } }
                    } label: {
                        let shape = RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                        Label(option.label, systemImage: option.symbol)
                            .plugText(.bodySmall).fontWeight(.semibold)
                            .frame(maxWidth: .infinity, minHeight: PlugTokens.minTouchTarget + PlugTokens.Space.s1)
                            .foregroundStyle(active ? PlugTokens.Color.paper : PlugTokens.Color.ink900)
                            .background(active ? PlugTokens.Color.brandGreen : PlugTokens.Color.sunk, in: shape)
                            .overlay {
                                if !active {
                                    shape.strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("check-topic-" + option.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            if selection != nil, let onOther {
                NavigationLink {
                    KnowBeforeQuestion(place: selectedName, mapItem: nil, customOnly: true, onSend: onOther)
                } label: {
                    Label("Ask something else", systemImage: "text.bubble")
                }
                .buttonStyle(PlugButtonStyle(kind: .outline))
                .accessibilityIdentifier("check-other")
            }
        }
    }

    private var placePicker: some View {
        HStack {
            SymbolTile(name: PlaceKind.resolve(selectedName).rawValue)
            VStack(alignment: .leading, spacing: 0) {
                caption("Place")
                Picker("Place", selection: $place) {
                    ForEach(places, id: \.placeId) { Text($0.name).tag($0.placeId) }
                }.pickerStyle(.menu).frame(minHeight: 44)
            }
            Spacer()
        }
        .onChange(of: place) { old, _ in
            if !old.isEmpty && !asking && place != check?.placeId {
                reset()
                choseTopic = false
            }
        }
    }

    @ViewBuilder private var requester: some View {
        if asking {
            if selection == nil { Text(selectedName).plugText(.label) }
            Text(topic.title).plugText(.title2)
        }
        if let result {
            if alternative != nil { Text(selectedName).plugText(.title3) }
            answerCard(result)
        }
        if let alternative, let comparison {
            PlugDivider()
            Text(alternative.name).plugText(.title3)
            answerCard(comparison)
        }
        if !asking, selection == nil, places.count > 1 {
            PlugDivider()
            Text("Compare with").plugText(.title3)
            Picker("Compare with", selection: $alternative) {
                Text("Just this place").tag(nil as LivePlace?)
                ForEach(places.filter { $0.placeId != place }, id: \.placeId) { item in
                    Text(item.name).tag(Optional(item))
                }
            }
            .pickerStyle(.menu).frame(minHeight: 44)
            .accessibilityIdentifier("compare-place")
            .onChange(of: alternative) { comparison = nil }
        }
        if let result, !asking, alternative == nil {
            let watchedPlace = place
            let watchedTopic = topic
            VisitWatch(service: service, place: watchedPlace, name: selectedName, topic: watchedTopic, answer: result.answer) {
                guard !working && !asking else { return nil }
                let updated = try await service.nowResult(watchedPlace, topic: watchedTopic)
                guard !Task.isCancelled, !working, !asking, place == watchedPlace, topic == watchedTopic else { return nil }
                self.result = updated
                return updated.answer
            }.id(place + "." + topic.rawValue)
        }
        if let check, asking {
            if result == nil { Text("Waiting for replies").plugText(.title3) }
            VStack(alignment: .leading, spacing: 8) {
                Text("\(check.progress.notified) invited")
                Text("\(check.progress.answered) answered")
                Text("Closes at \(check.expiresAt, style: .time)").plugText(.bodySmall)
            }
            Button("Refresh") { Task { await run { try await refresh(check.checkId) } } }
                .buttonStyle(PlugButtonStyle(kind: .outline))
            Button("Stop Live Check") {
                Task { await run {
                    self.check = try await service.loadCheck(check.checkId, stopKey: UUID().uuidString)
                    pollingPaused = false
                    result = self.check?.result
                    notice = self.check?.status == .stopped ? "Live Check stopped." : "Live Check closed."
                    startKey = UUID().uuidString
                } }
            }.buttonStyle(PlugButtonStyle(kind: .secondary))
                .plugTapFeedback(trigger: startKey)
        } else {
            if selection == nil || result == nil {
                Button(alternative == nil ? (result == nil ? "See current answer" : "Refresh answer") : "Compare now") {
                    Task { await run {
                        comparison = nil
                        if let check, check.status == .closed {
                            if let alternative {
                                async let altResult = service.nowResult(alternative.placeId, topic: topic)
                                try await refresh(check.checkId)
                                comparison = try await altResult
                            } else {
                                try await refresh(check.checkId)
                            }
                        } else if let alternative {
                            async let primary = service.nowResult(place, topic: topic)
                            async let altResult = service.nowResult(alternative.placeId, topic: topic)
                            let (primaryRes, altRes) = try await (primary, altResult)
                            result = primaryRes
                            comparison = altRes
                        } else {
                            result = try await service.nowResult(place, topic: topic)
                        }
                    } }
                }.buttonStyle(PlugButtonStyle(kind: result == nil ? .primary : .outline))
            }
            if let otherCheck {
                caption("A Live Check is running. Manage it in Now. You can still view reports and set alerts here.")
                Button("Check if it’s finished") {
                    Task { await run {
                        let active = try await service.loadCheck(otherCheck.checkId)
                        guard active.status == .asking else {
                            self.otherCheck = nil
                            if UserDefaults.standard.string(forKey: recoveryKey) == active.checkId {
                                UserDefaults.standard.removeObject(forKey: recoveryKey)
                            }
                            notice = "The previous check has ended."
                            return
                        }
                        notice = "Open Now to manage the active check."
                    } }
                }.frame(minHeight: 44)
            } else if result != nil {
                if alternative != nil { Text("Live Check for \(selectedName)").plugText(.label) }
                Button(selection == nil ? "Start Live Check" : "Request a Live Check") {
                    Task { await run {
                        let started = try await service.startCheck(place, topic: topic, key: startKey)
                        UserDefaults.standard.set(started.checkId, forKey: recoveryKey)
                        alternative = nil
                        comparison = nil
                        check = started
                        result = started.result
                        startKey = UUID().uuidString
                    } }
                }.buttonStyle(PlugButtonStyle(kind: selection == nil ? .primary : .outline))
                    .plugTapFeedback(trigger: startKey)
                    .accessibilityIdentifier("Start Live Check")
                caption("Invite up to 5 nearby Scouts for 5 minutes. Up to 4 checks per hour.")
                if selection != nil {
                    Button { Task { await run { result = try await service.nowResult(place, topic: topic) } } } label: {
                        Label("Refresh answer", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .secondary))
                }
            }
        }
    }

    private var selectedName: String {
        places.first { $0.placeId == place }?.name ?? "Selected place"
    }

    private var reportTitle: String {
        switch topic {
        case .busy: "Crowd level"
        case .line: PlaceKind.resolve(selectedName) == .market ? "Checkout wait" : "Current wait"
        case .open: "Open or closed?"
        case .parking: topic.title
        }
    }

    private func answerCard(_ result: NowResult) -> some View {
        PlaceAnswerClock(deadline: result.answer?.expiresAt ?? result.webAnswer?.expiresAt) { now in
            let answer = result.currentAnswer(at: now)
            if selection != nil {
                HStack {
                    Text(reportTitle).plugText(.title2)
                    Spacer()
                    TruthBadge(label: answer?.truthLabel ?? .unknown)
                }
            }
            if let answer {
                PlugFlowLayout(spacing: 10) {
                    Text(answer.value).plugText(.display)
                        .foregroundStyle(PlugTokens.Color.ink900)
                    if selection == nil { TruthBadge(label: answer.truthLabel) }
                }
                if let date = answer.sources.map(\.answeredAt).max(), selection != nil {
                    let count = answer.sources.count
                    Text("\(count) \(count == 1 ? "Scout" : "Scouts"), \(date.formatted(.relative(presentation: .numeric)))")
                        .foregroundStyle(PlugTokens.Color.ink600)
                    DisclosureGroup("Report details") {
                        Text(answer.summary)
                        PlaceSources(answer: answer)
                    }
                } else {
                    Text(answer.summary)
                    PlaceSources(answer: answer)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if asking || selection == nil { Text(asking ? "Waiting for replies" : "Unknown").plugText(.title3) }
                    if !asking { Text("No current answer from people nearby.").plugText(.bodySmall) }
                }
                if !asking, let web = result.webAnswer, web.canDisplay(at: now) { WebAnswerCard(answer: web) }
            }
        }
    }

    private func reset() {
        alternative = nil
        comparison = nil
        pollingPaused = false
        result = nil
        check = nil
        notice = ""
        startKey = UUID().uuidString
    }

    private func load() async {
        await run {
            member = await service.sessions.current()?.account.isGuest == false
            if let selection {
                places = [selection.place]
                place = selection.place.placeId
                if let requested = selection.topic {
                    topic = requested
                    choseTopic = true
                }
            } else {
                places = try await service.liveDirectory()
            }
            if let id = UserDefaults.standard.string(forKey: recoveryKey) {
                do {
                    let saved = try await service.loadCheck(id)
                    if saved.status == .asking {
                        if selection != nil && (!choseTopic || saved.placeId != place || saved.topic != topic) {
                            otherCheck = saved
                        } else {
                            place = saved.placeId
                            topic = saved.topic
                            choseTopic = true
                            check = saved
                        }
                    } else {
                        if saved.status == .closed && (selection == nil || (choseTopic && saved.placeId == place && saved.topic == topic)),
                           places.contains(where: { $0.placeId == saved.placeId }) {
                            place = saved.placeId
                            topic = saved.topic
                            choseTopic = true
                            check = saved
                            result = saved.result
                        }
                        UserDefaults.standard.removeObject(forKey: recoveryKey)
                    }
                } catch let error as APIError where error.code == "not_found" {
                    UserDefaults.standard.removeObject(forKey: recoveryKey)
                }
            }
            if selection != nil && choseTopic && check == nil { result = try await service.nowResult(place, topic: topic) }
            if place.isEmpty { place = places.first?.placeId ?? "" }
            loaded = true
        }
    }

    private func refresh(_ id: String, automatic: Bool = false) async throws {
        let fresh = try await service.loadCheck(id)
        guard fresh.placeId == place, fresh.topic == topic else {
            throw APIError.contractViolation(requestID: nil)
        }
        var latest = fresh.result
        if fresh.status == .asking {
            latest = try await service.nowResult(fresh.placeId, topic: fresh.topic)
        }
        guard !Task.isCancelled, check?.checkId == id, !automatic || (!working && asking) else { return }
        result = latest
        check = fresh
        pollingPaused = false
        if fresh.status == .stopped { notice = "Live Check stopped." }
    }

    private func run(_ work: () async throws -> Void) async {
        guard !working else { return }
        notice = ""
        working = true
        defer { working = false }
        do { try await work() }
        catch let error as APIError {
            if let wait = error.retryAfterSeconds, wait <= 86400 {
                notice = "Try again in \(max(1, (wait + 59) / 60)) min."
            } else { notice = error.message }
        } catch { notice = "Couldn’t connect. Please try again." }
    }
}

struct ScoutView: View {
    let service: RequestService
    @ObservedObject var location: RequestLocationModel
    @Environment(\.scenePhase) private var phase
    var requestedTask: String? = nil
    @State private var tasks: [ScoutTask] = []
    @State private var initials = ""
    @State private var replyKeys: [String: String] = [:]
    @State private var working = false
    @State private var notice = ""
    @State private var revision = 0
    @State private var availableUntil: Date?
    @State private var loaded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var validInitials: Bool { initials.uppercased().wholeMatch(of: #/[A-Z]{1,3}/#) != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Scout nearby").plugText(.display).accessibilityAddTraits(.isHeader)
                if !notice.isEmpty {
                    Text(notice).plugText(.body).accessibilityIdentifier("scout-notice")
                }
                if working { ProgressView().accessibilityLabel("Updating") }
                PlaceAnswerClock(deadline: availableUntil) { now in
                    if let end = availableUntil, end > now {
                        activeScout(until: end)
                    } else if loaded {
                        enrollment
                    } else if !notice.isEmpty {
                        Button("Try again") { Task { await refresh() } }
                            .buttonStyle(PlugButtonStyle(kind: .outline))
                    } else {
                        ProgressView().accessibilityLabel("Checking availability")
                    }
                }
            }
            .disabled(working)
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Scout").navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    @ViewBuilder private func activeScout(until end: Date) -> some View {
        if tasks.isEmpty {
            Text("Available until \(end, style: .time)").plugText(.title3)
            Text("No open questions. We’ll check automatically while this screen is open.").plugText(.bodySmall)
        }
        ForEach(tasks, id: \.taskId) { task in
            PlaceAnswerClock(deadline: task.expiresAt) { now in
                if task.expiresAt > now { question(task) }
                else { Text("This question has closed.").plugText(.bodySmall) }
            }
            .transition(.plugRemoval(reduceMotion: reduceMotion))
        }
        Button("Refresh questions") { Task { await refresh() } }
            .buttonStyle(PlugButtonStyle(kind: .outline))
        Button("Turn off Scout") {
            Task { await run {
                try await service.scoutPreference(.init())
                tasks = []
                initials = ""
                availableUntil = nil
                notice = "Scout is off."
            } }
        }.buttonStyle(PlugButtonStyle(kind: .secondary))
    }

    @ViewBuilder private var enrollment: some View {
        Text("Answer questions about public places within 500 meters. We use your approximate location once to find places. Your availability expires after 10 minutes.")
            .plugText(.body)
            .fixedSize(horizontal: false, vertical: true)
        Text("People see your initials and when you answered.")
            .plugText(.bodySmall)
            .fixedSize(horizontal: false, vertical: true)
        PlugTextField(title: "Your initials", text: $initials,
                      error: !initials.isEmpty && !validInitials ? "Enter 1 to 3 letters, A to Z." : nil)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .accessibilityIdentifier("scout-initials")
        if let fix = location.location, location.fixedAt != nil, !location.isStale() {
            Button("Be a Scout for 10 minutes") {
                Task { await run {
                    guard !location.isStale() else { notice = "Refresh your location first."; return }
                    let start = Date.now
                    try await service.scoutPreference(.init(initials: initials.uppercased(), location: fix))
                    availableUntil = start.addingTimeInterval(600)
                    tasks = try await service.scoutTasks()
                } }
            }.buttonStyle(PlugButtonStyle(kind: .primary)).disabled(!validInitials)
        } else {
            Button("Use my location") { location.useDeviceLocation() }
                .buttonStyle(PlugButtonStyle(kind: .outline)).disabled(location.isWorking)
            if let error = location.errorMessage { Text(error) }
        }
    }

    private func question(_ task: ScoutTask) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(task.placeName).plugText(.label)
            Text(task.topic.title).plugText(.title3)
            Text("Closes at \(task.expiresAt, style: .time)").plugText(.bodySmall)
            ForEach(task.topic.options, id: \.0) { option in
                Button(option.1) { submit(task, option.0) }.buttonStyle(PlugButtonStyle(kind: .outline))
            }
            Button("Skip") { submit(task, "skip") }.buttonStyle(PlugButtonStyle(kind: .secondary))
            PlugDivider()
        }
    }

    private func refresh() async {
        guard !working else { return }
        revision += 1
        let current = revision
        do {
            let end = try await service.scoutAvailability()
            let fresh = end == nil ? [] : try await service.scoutTasks()
            guard current == revision, !Task.isCancelled else { return }
            if let requestedTask {
                tasks = fresh.filter { $0.taskId == requestedTask }
                if !loaded && tasks.isEmpty { notice = "That question is no longer available." }
            } else { tasks = fresh }
            availableUntil = end
            loaded = true
            if notice == "Couldn’t refresh questions." { notice = "" }
        } catch {
            if current == revision && !Task.isCancelled { notice = "Couldn’t refresh questions." }
        }
    }

    private func run(_ work: () async throws -> Void) async {
        guard !working else { return }
        revision += 1
        working = true
        notice = ""
        defer { working = false }
        do { try await work() }
        catch let error as APIError { notice = error.message }
        catch { notice = "Couldn’t connect. Please try again." }
    }

    private func submit(_ task: ScoutTask, _ option: String) {
        Task { await run {
            let id = task.taskId + ":" + option
            let key = replyKeys[id] ?? UUID().uuidString
            replyKeys[id] = key
            let credit = try await service.answerScoutTask(task, option: option, key: key)
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                tasks.removeAll { $0.taskId == task.taskId }
            }
            notice = option == "skip" ? "Skipped." : credit == 1 ? "Answer sent. You earned 1 credit." : "Answer sent."
        } }
    }

}
