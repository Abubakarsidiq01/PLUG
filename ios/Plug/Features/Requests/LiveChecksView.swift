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

struct LivePlace: Decodable, Equatable { let placeId: String; let name: String }

struct LiveContext: Decodable, Equatable {
    let topic: LiveTopic
    let places: [LivePlace]

    var isValid: Bool {
        places.count <= 10 && Set(places.map(\.placeId)).count == places.count
            && Set(places.map { $0.name.lowercased() }).count == places.count
            && places.allSatisfy {
                $0.placeId.wholeMatch(of: #/plc_[a-zA-Z0-9-]{1,60}/#) != nil
                    && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
    }
}

struct LiveSelection: Identifiable {
    let place: LivePlace
    let topic: LiveTopic
    var id: String { place.placeId + "." + topic.rawValue }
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
        guard checkId.wholeMatch(of: #/chk_[a-zA-Z0-9-]{1,60}/#) != nil,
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
    var selection: LiveSelection? = nil
    @Environment(\.scenePhase) private var phase
    @State private var places: [LivePlace] = []
    @State private var place = ""
    @State private var topic = LiveTopic.busy
    @State private var result: NowResult?
    @State private var check: LiveCheck?
    @State private var startKey = UUID().uuidString
    @State private var member = false
    @State private var working = false
    @State private var notice = ""
    @State private var loaded = false

    // Only the opaque check reference survives dismissal. Reauthorize every read.
    private var recoveryKey: String {
        "live-check." + (service.client.environment.baseURL?.absoluteString ?? "") + "." + service.userId
    }

    private var asking: Bool { check?.status == .asking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Live Checks").plugText(.display).accessibilityAddTraits(.isHeader)
                if !notice.isEmpty { Text(notice).plugText(.body).accessibilityIdentifier("live-notice") }
                if !loaded {
                    Button("Load places") { Task { await load() } }.buttonStyle(PlugButtonStyle(kind: .outline))
                } else if places.isEmpty && selection != nil {
                    Button("Check again") { Task { await load() } }.buttonStyle(PlugButtonStyle(kind: .outline))
                } else if places.isEmpty {
                    Text("No places are approved for Live Checks yet. You can still ask a regular place question.")
                } else {
                    requester
                }
                PlugDivider()
                if member {
                    NavigationLink {
                        ScoutView(service: service, location: location)
                    } label: {
                        Label("Scout nearby", systemImage: "location.circle")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
                    .accessibilityIdentifier("open-scout")
                } else if loaded {
                    Text("Sign in with a verified account to answer nearby questions as a Scout.").plugText(.bodySmall)
                }
                if working { ProgressView().accessibilityLabel("Updating") }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            .disabled(working)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Know before you go").navigationBarTitleDisplayMode(.inline)
        .task { if !loaded { await load() } }
        .onChange(of: check?.status) { _, status in
            if status == .closed || status == .stopped { UserDefaults.standard.removeObject(forKey: recoveryKey) }
        }
        .task(id: phase == .active && asking ? check?.checkId : nil) {
            guard let id = check?.checkId, phase == .active else { return }
            while !Task.isCancelled && asking {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard !working, check?.checkId == id, asking else { continue }
                do {
                    let fresh = try await service.loadCheck(id)
                    let latest: NowResult
                    if let final = fresh.result { latest = final } else { latest = try await serviceResult(fresh) }
                    guard !Task.isCancelled, !working, asking, check?.checkId == id else { return }
                    result = latest
                    check = fresh
                } catch {
                    if !Task.isCancelled { notice = "Couldn’t update this check. Tap Refresh to retry." }
                    return
                }
            }
        }
    }

    private func serviceResult(_ fresh: LiveCheck) async throws -> NowResult {
        try await service.nowResult(fresh.placeId, topic: fresh.topic)
    }

    @ViewBuilder private var requester: some View {
        VStack(alignment: .leading, spacing: 8) {
            if asking || selection != nil {
                Text(places.first { $0.placeId == place }?.name ?? "Selected place").plugText(.label)
                Text(topic.title).plugText(.title3)
            } else {
                Picker("Place", selection: $place) {
                    ForEach(places, id: \.placeId) { Text($0.name).tag($0.placeId) }
                }.pickerStyle(.menu).frame(minHeight: 44)
                Picker("Question", selection: $topic) {
                    ForEach(LiveTopic.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.menu).frame(minHeight: 44)
            }
        }
        .onChange(of: place) { old, _ in if !old.isEmpty && !asking && place != check?.placeId { reset() } }
        .onChange(of: topic) { _, _ in if selection == nil && !asking && topic != check?.topic { reset() } }
        PlugDivider()
        if let result {
            PlaceAnswerClock(deadline: result.answer?.expiresAt ?? result.webAnswer?.expiresAt) { now in
                if let answer = result.currentAnswer(at: now) {
                    Text(answer.value).plugText(.display)
                    TruthBadge(label: answer.truthLabel)
                    Text(answer.summary)
                    PlaceSources(answer: answer)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(asking ? "Waiting for replies" : "Unknown").plugText(.title3)
                        if !asking { Text("No current answer from people nearby.").plugText(.bodySmall) }
                    }
                    if !asking, let web = result.webAnswer, web.canDisplay(at: now) { WebAnswerCard(answer: web) }
                }
            }
        }
        if let check, asking {
            if result == nil { Text("Waiting for replies").plugText(.title3) }
            VStack(alignment: .leading, spacing: 8) {
                Text("\(check.progress.notified) invited · \(check.progress.answered) answered")
                Text("Closes at \(check.expiresAt, style: .time)").plugText(.bodySmall)
            }
            Button("Refresh") { Task { await run { try await refresh(check) } } }
                .buttonStyle(PlugButtonStyle(kind: .outline))
            Button("Stop Live Check") {
                Task { await run {
                    self.check = try await service.loadCheck(check.checkId, stopKey: UUID().uuidString)
                    result = self.check?.result
                    notice = self.check?.status == .stopped ? "Live Check stopped." : "Live Check closed."
                    startKey = UUID().uuidString
                } }
            }.buttonStyle(PlugButtonStyle(kind: .secondary))
        } else {
            Button(result == nil ? "See current answer" : "Refresh answer") {
                Task { await run {
                    if let check, check.status == .closed { try await refresh(check) }
                    else { result = try await service.nowResult(place, topic: topic) }
                } }
            }.buttonStyle(PlugButtonStyle(kind: result == nil ? .primary : .outline))
            if result != nil {
                Text("Invite up to 5 nearby Scouts for 5 minutes. You can start 4 checks per hour.").plugText(.bodySmall)
                Button("Start Live Check") {
                    Task { await run {
                        let started = try await service.startCheck(place, topic: topic, key: startKey)
                        UserDefaults.standard.set(started.checkId, forKey: recoveryKey)
                        check = started
                        result = started.result
                        startKey = UUID().uuidString
                    } }
                }.buttonStyle(PlugButtonStyle(kind: .primary))
            }
        }
    }

    private func reset() {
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
                topic = selection.topic
            } else {
                places = try await service.liveDirectory()
            }
            if let id = UserDefaults.standard.string(forKey: recoveryKey) {
                do {
                    let saved = try await service.loadCheck(id)
                    if saved.status == .asking {
                        if selection != nil && (saved.placeId != place || saved.topic != topic) {
                            notice = "You already have another Live Check running. Open Live Checks from Know before you go to manage it."
                            places = []
                            loaded = true
                            return
                        }
                        place = saved.placeId
                        topic = saved.topic
                        check = saved
                    } else {
                        if saved.status == .closed && (selection == nil || (saved.placeId == place && saved.topic == topic)),
                           places.contains(where: { $0.placeId == saved.placeId }) {
                            place = saved.placeId
                            topic = saved.topic
                            check = saved
                            result = saved.result
                        }
                        UserDefaults.standard.removeObject(forKey: recoveryKey)
                    }
                } catch let error as APIError where error.code == "not_found" {
                    UserDefaults.standard.removeObject(forKey: recoveryKey)
                }
            }
            if selection != nil && check == nil { result = try await service.nowResult(place, topic: topic) }
            if place.isEmpty { place = places.first?.placeId ?? "" }
            loaded = true
        }
    }

    private func refresh(_ check: LiveCheck) async throws {
        let fresh = try await service.loadCheck(check.checkId)
        if let final = fresh.result { result = final } else { result = try await serviceResult(fresh) }
        self.check = fresh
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
            .frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Live Checks").navigationBarTitleDisplayMode(.inline)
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
        Text("Answer questions about public places within 500 metres. We use your approximate location once to find places. Your availability expires after 10 minutes.").plugText(.body)
        Text("People see your initials and when you answered.").plugText(.bodySmall)
        TextField("Your initials", text: $initials).textInputAutocapitalization(.characters)
            .autocorrectionDisabled().textFieldStyle(.roundedBorder).frame(minHeight: 44)
            .accessibilityIdentifier("scout-initials")
        if !initials.isEmpty && !validInitials { Text("Enter 1 to 3 letters, A to Z.").plugText(.bodySmall) }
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
            tasks.removeAll { $0.taskId == task.taskId }
            notice = option == "skip" ? "Skipped." : credit == 1 ? "Answer sent. You earned 1 credit." : "Answer sent."
        } }
    }

}
