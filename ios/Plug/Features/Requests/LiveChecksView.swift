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

struct NeighborPreference: Decodable, Equatable {
    let helpRequests: Bool
    let areaUpdatedAt: Date?
    let latitude: Double?
    let longitude: Double?
}

struct NeighborPreferenceUpdate: Encodable, Equatable {
    let helpRequests: Bool
    let adultConfirmed: Bool?
    let latitude: Double?
    let longitude: Double?

    /// The raw fix is sent; the server rounds it.
    init(adultConfirmed: Bool, location: RequestLocation) {
        helpRequests = true
        self.adultConfirmed = adultConfirmed
        latitude = location.latitude
        longitude = location.longitude
    }

    init() { helpRequests = false; adultConfirmed = nil; latitude = nil; longitude = nil }
}

struct LiveChecksView: View {
    let service: RequestService
    @ObservedObject var location: RequestLocationModel
    var selection: LiveSelection?
    var onOther: ((String) -> Void)?
    /// Opened from the Places tab: a running check at this place is resumed, not set aside.
    var resumesRunningCheck = false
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
    @State private var working = false
    @State private var notice = ""
    /// True when `notice` is an error (shown as an alert with Try again), false for plain status.
    @State private var failed = false
    @State private var loaded = false
    @State private var pollingPaused = false
    /// What failed last, so "Try again" repeats it.
    @State private var failedWork: (() async throws -> Void)?

    private func retry() {
        if !loaded { Task { await load() } }
        else if let id = check?.checkId, asking { Task { await run { try await refresh(id) } } }
        else if let failedWork { Task { await run(failedWork) } }
        else { notice = ""; failed = false }
    }

    private static func message(for error: APIError) -> String {
        switch error.code {
        case "rate_limited": "Too many tries. Wait, then try again."
        case "unauthenticated": "Your session ended. Sign in again to continue."
        case "forbidden": "You can’t do this right now."
        case "not_found": "That check is no longer available."
        default: "Couldn’t complete that. Please try again."
        }
    }

    // Only the opaque check reference survives dismissal. Reauthorize every read.
    private var recoveryKey: String {
        LiveCheckRecovery.key(for: service.userId, in: service.client.environment)
    }

    private var asking: Bool { check?.status == .asking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugShape.cardPadding) {
                if let selection {
                    HStack(spacing: PlugTokens.Space.s4) {
                        SymbolTile(name: PlaceKind.resolve(selection.place.name).rawValue, size: 56)
                        Text(selection.place.name).plugText(.title)
                            .accessibilityAddTraits(.isHeader)
                    }
                    PlugDivider()
                }
                if !notice.isEmpty {
                    if failed {
                        PlugNotice(message: notice, tone: .alert, actionTitle: "Try again", actionDisabled: working) { retry() }
                            .accessibilityIdentifier("live-notice")
                    } else {
                        Text(notice).plugText(.body).accessibilityIdentifier("live-notice")
                    }
                }
                if !loaded {
                    if notice.isEmpty { PlugLoadingRows(count: 2, label: "Loading places") }
                } else if places.isEmpty {
                    PlugEmptyState(title: "No places to ask about yet",
                                   message: "People can’t be asked at any place near you yet. You can still ask a regular place question.")
                } else {
                    if !asking {
                        if selection == nil { placePicker }
                        topicChooser
                    }
                    if choseTopic || asking { requester }
                }
                if working { ProgressView().accessibilityLabel("Updating") }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
            .disabled(working)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle(selection == nil ? "Places" : "").navigationBarTitleDisplayMode(.inline)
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
                    failed = true
                    notice = "Couldn’t update this check."
                    // Wait for a manual retry after errors, including rate limits.
                    return
                }
            }
        }
    }

    private var topicChooser: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            Text("What would you like to check?").plugText(.title3)
            let columns = typeSize.isAccessibilitySize ? 1 : 2
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: columns), spacing: PlugTokens.Space.s2) {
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
            if check.progress.notified == 0 {
                PlugNotice(message: "Nobody nearby could be invited. Stop asking and try again later.")
            } else {
                Text("Waiting for replies").plugText(.title3)
            }
            PlaceAnswerClock(deadline: check.expiresAt) { now in
                let closed = check.expiresAt <= now
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    Text("\(check.progress.notified) invited · \(check.progress.answered) answered").plugText(.body)
                    if closed { Text("Closed").plugText(.bodySmall) }
                    else { Text("Closes at \(check.expiresAt, style: .time)").plugText(.bodySmall) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(check.progress.notified) invited, \(check.progress.answered) answered, "
                    + (closed ? "closed" : "closes at \(check.expiresAt.formatted(date: .omitted, time: .shortened))"))
                .onChange(of: closed) { _, now in
                    if now && !working { Task { await run { try await refresh(check.checkId) } } }
                }
            }
            if check.progress.notified > 0 {
                Button("Refresh") { Task { await run { try await refresh(check.checkId) } } }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
            }
            Button("Stop asking") {
                Task { await run {
                    self.check = try await service.loadCheck(check.checkId, stopKey: UUID().uuidString)
                    pollingPaused = false
                    result = self.check?.result
                    notice = self.check?.status == .stopped ? "Stopped asking." : "Asking has ended."
                    startKey = UUID().uuidString
                } }
            }.buttonStyle(PlugButtonStyle(kind: .secondary))
                .plugTapFeedback(trigger: startKey)
                .accessibilityIdentifier("Stop Live Check")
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
                caption("You’re already asking people at another place. Open that place in Places to manage it. You can still view reports and set alerts here.")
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
                        notice = "Open that place in Places to manage it."
                    } }
                }.buttonStyle(PlugButtonStyle(kind: .outline))
            } else if result != nil {
                if alternative != nil { Text("Ask people at \(selectedName)").plugText(.label) }
                Button("Ask people there") {
                    Task { await run {
                        let started = try await service.startCheck(place, topic: topic, key: startKey)
                        UserDefaults.standard.set(started.checkId, forKey: recoveryKey)
                        alternative = nil
                        comparison = nil
                        check = started
                        result = started.result
                        startKey = UUID().uuidString
                    } }
                }.buttonStyle(PlugButtonStyle(kind: .primary))
                    .plugTapFeedback(trigger: startKey)
                    .accessibilityIdentifier("Start Live Check")
                caption("Invite people nearby to answer. Up to 4 checks per hour.")
                if selection != nil {
                    Button {
                        Task { await run {
                            // A closed check keeps its own result, including the web answer; a plain read would drop it.
                            if let check, check.status == .closed { try await refresh(check.checkId) }
                            else { result = try await service.nowResult(place, topic: topic) }
                        } }
                    } label: {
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
                    // The Unknown notice below carries its own badge.
                    if asking || answer != nil { TruthBadge(label: answer?.truthLabel ?? .unknown) }
                }
            }
            if let answer {
                PlugFlowLayout(spacing: PlugTokens.Space.s4) {
                    Text(answer.value).plugText(alternative == nil ? .display : .title)
                        .foregroundStyle(PlugTokens.Color.ink900)
                    if selection == nil { TruthBadge(label: answer.truthLabel) }
                }
                if let date = answer.sources.map(\.answeredAt).max(), selection != nil {
                    let count = answer.sources.count
                    Text("\(count) \(count == 1 ? "person" : "people") · \(date.formatted(.relative(presentation: .numeric)))")
                        .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                    DisclosureGroup("Report details") {
                        Text(answer.summary)
                        PlaceSources(answer: answer)
                    }
                } else {
                    Text(answer.summary)
                    PlaceSources(answer: answer)
                }
            } else {
                if !asking {
                    PlugNotice(title: "No current answer", unknown: true, message: "No current answer from people nearby.")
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
        failed = false
        failedWork = nil
        startKey = UUID().uuidString
    }

    private func load() async {
        await run {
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
                        if selection != nil && (saved.placeId != place || (choseTopic ? saved.topic != topic : !resumesRunningCheck)) {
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
        if fresh.status == .stopped { notice = "Stopped asking." }
    }

    private func run(_ work: @escaping () async throws -> Void) async {
        guard !working else { return }
        notice = ""
        failed = false
        failedWork = nil
        working = true
        defer { working = false }
        do { try await work() }
        catch let error as APIError {
            AuthenticationModel.report(error)
            failed = true
            failedWork = work
            if let wait = error.retryAfterSeconds, wait <= 86400 {
                notice = "Try again in \(max(1, (wait + 59) / 60)) min."
            } else { notice = Self.message(for: error) }
        } catch { failed = true; failedWork = work; notice = "Couldn’t connect. Please try again." }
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
    @State private var failed = false
    @State private var revision = 0
    @State private var availableUntil: Date?
    @State private var loaded = false
    @State private var neighborAvailable = true
    @State private var neighborLoaded = false
    @State private var neighborOn = false
    @State private var neighborAreaAt: Date?
    @State private var neighborWantsOn = false
    @State private var neighborAdult = false
    @State private var neighborBusy = false
    @State private var neighborNotice = ""
    @State private var neighborRetry: (() async -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var validInitials: Bool { initials.uppercased().wholeMatch(of: #/[A-Z]{1,3}/#) != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                Text("Answer questions nearby").plugText(.display).accessibilityAddTraits(.isHeader)
                if !notice.isEmpty {
                    if failed {
                        PlugNotice(message: notice, tone: .alert, actionTitle: "Try again", actionDisabled: working) {
                            Task { await refresh() }
                        }.accessibilityIdentifier("scout-notice")
                    } else {
                        Text(notice).plugText(.body).accessibilityIdentifier("scout-notice")
                    }
                }
                if working { ProgressView().accessibilityLabel("Updating") }
                PlaceAnswerClock(deadline: availableUntil) { now in
                    if let end = availableUntil, end > now {
                        activeScout(until: end)
                    } else if loaded {
                        enrollment
                    } else if !notice.isEmpty {
                        EmptyView()
                    } else {
                        ProgressView().accessibilityLabel("Checking availability")
                    }
                }
                if service.client.environment.neighborsEnabled && neighborAvailable { neighborSection }
            }
            .disabled(working)
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: .infinity, alignment: .leading).padding(PlugTokens.Space.s6)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Answer nearby").navigationBarTitleDisplayMode(.inline)
        .task { await loadNeighbor() }
        .onChange(of: location.fixedAt) { _, _ in Task { await saveNeighbor(); await refreshNeighborArea() } }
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
        if !failed {
            Button("Refresh questions") { Task { await refresh() } }
                .buttonStyle(PlugButtonStyle(kind: .outline))
        }
        Button("Stop answering") {
            Task { await run {
                try await service.scoutPreference(.init())
                tasks = []
                initials = ""
                availableUntil = nil
                notice = "You’re no longer answering."
            } }
        }.buttonStyle(PlugButtonStyle(kind: .secondary))
    }

    @ViewBuilder private var enrollment: some View {
        Text("Answer questions about public places near you. We use your approximate location once to find places. Your availability expires on its own.")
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
            Button("Answer questions nearby for a while") {
                Task { await run {
                    guard !location.isStale() else { notice = "Refresh your location first."; return }
                    try await service.scoutPreference(.init(initials: initials.uppercased(), location: fix))
                    availableUntil = try await service.scoutAvailability()
                    tasks = try await service.scoutTasks()
                } }
            }.buttonStyle(PlugButtonStyle(kind: .primary)).disabled(!validInitials)
        } else {
            Button("Use my location") { location.useDeviceLocation() }
                .buttonStyle(PlugButtonStyle(kind: .outline)).disabled(location.isWorking)
            if let error = location.errorMessage { PlugNotice(message: error, tone: .alert) }
            if location.accessOff { OpenSettingsButton() }
        }
    }

    private func question(_ task: ScoutTask) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            Text(task.placeName).plugText(.label)
            Text(task.topic.title).plugText(.title3)
            Text("Closes at \(task.expiresAt, style: .time)").plugText(.bodySmall)
            ForEach(task.topic.options, id: \.0) { option in
                Button(option.1) { submit(task, option.0) }.buttonStyle(PlugButtonStyle(kind: .outline))
                    .accessibilityHint("Answers “\(task.topic.title)” for \(task.placeName)")
            }
            Button("Skip") { submit(task, "skip") }.buttonStyle(PlugButtonStyle(kind: .secondary))
                .accessibilityHint("Skips the question about \(task.placeName)")
            PlugDivider()
        }
        .accessibilityElement(children: .contain)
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
            if failed { notice = ""; failed = false }
        } catch {
            AuthenticationModel.report(error)
            if current == revision && !Task.isCancelled { failed = true; notice = "Couldn’t refresh questions." }
        }
    }

    private func run(_ work: () async throws -> Void) async {
        guard !working else { return }
        revision += 1
        working = true
        notice = ""
        failed = false
        defer { working = false }
        do { try await work() }
        catch let error as APIError {
            AuthenticationModel.report(error)
            failed = true
            switch error.code {
            case "rate_limited": notice = "Too many tries. Wait, then try again."
            case "unauthenticated": notice = "Your session ended. Sign in again to continue."
            case "forbidden": notice = "You can’t do this right now."
            case "not_found": notice = "That question is no longer available."
            default: notice = "Couldn’t complete that. Please try again."
            }
        } catch { failed = true; notice = "Couldn’t connect. Please try again." }
    }

    private var neighborSection: some View {
        let helpBinding = Binding<Bool>(
            get: { neighborOn || neighborWantsOn },
            set: { on in
                neighborNotice = ""
                if on { neighborWantsOn = true }
                else {
                    neighborWantsOn = false
                    neighborAdult = false
                    if neighborOn { Task { await saveNeighbor(off: true) } }
                }
            })
        let adultBinding = Binding<Bool>(
            get: { neighborAdult },
            set: { neighborAdult = $0; Task { await saveNeighbor() } })
        return PlugSection {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                if !neighborNotice.isEmpty { 
                    PlugNotice(message: neighborNotice, tone: .alert, actionTitle: neighborRetry == nil ? nil : "Try again",
                               actionDisabled: neighborBusy) { Task { await neighborRetry?() } }
                        .accessibilityIdentifier("neighbor-notice")
                }
                if !neighborLoaded && neighborNotice.isEmpty {
                    ProgressView().accessibilityLabel("Checking neighbor help")
                } else {
                    Toggle("Help neighbors with small jobs", isOn: helpBinding)
                        .plugText(.title3).tint(PlugTokens.Color.brandGreen)
                        .frame(minHeight: PlugTokens.minTouchTarget)
                        .disabled(neighborBusy || !neighborLoaded)
                        .accessibilityIdentifier("neighbor-help-toggle")
                    Text("We keep your approximate area, about 1 km, to find asks near you. Turn this off to delete it.")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                    if neighborWantsOn && !neighborOn {
                        Toggle("I’m 18 or older", isOn: adultBinding)
                            .plugText(.body).tint(PlugTokens.Color.brandGreen)
                            .frame(minHeight: PlugTokens.minTouchTarget)
                            .disabled(neighborBusy)
                            .accessibilityIdentifier("neighbor-adult-toggle")
                        if neighborAdult && availableUntil != nil && !(location.location != nil && location.fixedAt != nil && !location.isStale()) {
                            Button("Share my area") { location.useDeviceLocation() }
                                .buttonStyle(PlugButtonStyle(kind: .outline)).disabled(location.isWorking)
                            if let error = location.errorMessage { PlugNotice(message: error, tone: .alert) }
                            if location.accessOff { OpenSettingsButton() }
                        }
                    }
                    if neighborOn && !neighborWantsOn {
                        NavigationLink { NeighborAsksView(service: service) } label: {
                            PlugRow(title: "Neighbor asks", subtitle: "See and answer asks near you.", showsChevron: true)
                        }
                        .buttonStyle(PlugPressStyle())
                        .accessibilityIdentifier("neighbor-asks-link")
                    }
                    if neighborBusy { ProgressView().accessibilityLabel("Saving") }
                }
            }
        }
    }

    private func loadNeighbor() async {
        guard service.client.environment.neighborsEnabled else { return }
        neighborNotice = ""
        neighborRetry = nil
        do {
            let saved = try await service.getNeighborPreference()
            neighborOn = saved.helpRequests
            neighborAreaAt = saved.areaUpdatedAt
            NotificationCenter.default.post(name: NeighborAskAlerts.preferenceChanged, object: saved.helpRequests)
            neighborLoaded = true
            await refreshNeighborArea()
        } catch let error as APIError {
            AuthenticationModel.report(error)
            if error.code == "not_found" || error.code == "forbidden" { neighborAvailable = false }
            else { neighborNotice = Self.neighborMessage(error); neighborRetry = loadNeighbor }
        } catch { neighborNotice = "Couldn’t connect. Please try again."; neighborRetry = loadNeighbor }
    }

    /// While on, the area is re-sent when it is missing or over 24 h old. Silent: only a lost session is shown.
    private func refreshNeighborArea() async {
        guard neighborOn, !neighborBusy, neighborAreaAt.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true,
              let fix = location.location, location.fixedAt != nil, !location.isStale() else { return }
        neighborBusy = true
        defer { neighborBusy = false }
        do {
            let saved = try await service.setNeighborPreference(.init(adultConfirmed: true, location: fix))
            neighborOn = saved.helpRequests
            neighborAreaAt = saved.areaUpdatedAt
            NotificationCenter.default.post(name: NeighborAskAlerts.preferenceChanged, object: saved.helpRequests)
        } catch let error as APIError where error.code == "unauthenticated" {
            AuthenticationModel.report(error)
            neighborRetry = nil
            neighborNotice = Self.neighborMessage(error)
        } catch {}
    }

    /// Sends the PUT only once the adult confirmation and a fresh fix are both present.
    private func saveNeighbor(off: Bool = false) async {
        guard !neighborBusy else { return }
        let update: NeighborPreferenceUpdate
        if off { update = .init() }
        else {
            guard neighborWantsOn, !neighborOn, neighborAdult, let fix = location.location,
                  location.fixedAt != nil, !location.isStale() else { return }
            update = .init(adultConfirmed: true, location: fix)
        }
        neighborBusy = true
        neighborNotice = ""
        neighborRetry = nil
        defer { neighborBusy = false }
        do {
            let saved = try await service.setNeighborPreference(update)
            neighborOn = saved.helpRequests
            neighborAreaAt = saved.areaUpdatedAt
            NotificationCenter.default.post(name: NeighborAskAlerts.preferenceChanged, object: saved.helpRequests)
            neighborWantsOn = false
            neighborAdult = false
        } catch let error as APIError {
            AuthenticationModel.report(error)
            neighborNotice = Self.neighborMessage(error)
            neighborRetry = { await saveNeighbor(off: off) }
        } catch {
            neighborNotice = "Couldn’t connect. Please try again."
            neighborRetry = { await saveNeighbor(off: off) }
        }
    }

    private static func neighborMessage(_ error: APIError) -> String {
        switch (error.code, error.fieldCode) {
        case ("rate_limited", "area_change_limited"): "You can change your area once a day, and by up to 50 km. Try again later."
        case ("rate_limited", _): "Too many tries. Wait, then try again."
        case ("unauthenticated", _): "Your session ended. Sign in again to continue."
        case ("forbidden", _): "You can’t do this right now."
        default: "Couldn’t complete that. Please try again."
        }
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

/// Where this phone remembers one account's running check. Deleting the account removes it.
enum LiveCheckRecovery {
    static func key(for userId: String, in environment: AppEnvironment) -> String {
        "live-check." + (environment.baseURL?.absoluteString ?? "") + "." + userId
    }
}
