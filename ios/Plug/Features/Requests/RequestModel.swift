import Foundation

/// The last successful server snapshot is an account-scoped, memory-only cache. No query,
/// coordinates or offers are persisted to UserDefaults, logs, or shared URL caches.
@MainActor
final class RequestModel: ObservableObject {
    @Published var text = "" {
        didSet {
            guard text != oldValue else { return }
            draftRevision += 1
            guard draftError else { return }
            errorMessage = nil
            draftError = false
        }
    }
    // Editing must not dismiss consent, session, cooldown or uncertain-delivery notices.
    private var draftError = false
    private var draftRevision = 0
    private var submittedDraftRevision: Int?
    var openAnswer = false
    /// Set by the Places tab: the Ask screen sends the current text through its own ask() once.
    @Published var pendingSubmit = false

    /// submit() would drop a new ask now, so Places keeps the question on its own page instead.
    var isBusy: Bool { isWorking || hasActiveAsk }

    /// Why Places cannot send a question now; nil when it can.
    var placesHold: String? {
        switch request?.status {
        case .confirmed, .userSelected: return "\(statusTitle). Start another request from Activity."
        default: return isBusy ? "Your ask is running. You can send this when it ends." : nil
        }
    }

    /// A finished ask is cleared first: returning to Home refreshes a held one, and submit()
    /// drops a send while that refresh is in flight. With none held, nothing is reset, so
    /// resending the same question after a lost response keeps its idempotency key.
    @discardableResult
    func sendFromPlaces(_ question: String) -> Bool {
        guard !isBusy else { return false }
        if hasAsk { startAgain() }
        text = question
        pendingSubmit = true
        return true
    }

    var askedText: String { request?.text ?? placeQuestion?.text ?? text }

    var statusTitle: String {
        if askQuestion != nil || request?.clarification != nil { return "Needs your answer" }
        if let placeQuestion {
            switch placeQuestion.status {
            case .asking: return "Waiting for local replies"
            case .answered: return "Replies received"
            case .unknown: return "No verified answer"
            }
        }
        switch request?.status {
        case .confirmed: return "Booking confirmed"
        case .completed: return "Completed"
        case .userSelected: return "Waiting for confirmation"
        case .ranked: return offers.isEmpty ? "Review request" : "Review offers"
        case .canceled: return "Ask stopped"
        case .expired: return "Expired"
        case .blocked: return "Unavailable"
        default: return "Waiting for offers"
        }
    }
    @Published private(set) var request: ServiceRequest?
    /// Manual v4 §12A: one field, two kinds of ask. Exactly one of request, placeQuestion or
    /// askQuestion describes the current ask; the server decided which.
    @Published private(set) var askId: String?
    @Published private(set) var placeQuestion: PlaceQuestion?
    @Published private(set) var askQuestion: ServiceRequest.Clarification?
    var hasAsk: Bool { request != nil || placeQuestion != nil || askQuestion != nil }
    var hasActiveAsk: Bool { request?.status.canCancel == true || placeQuestion?.status == .asking }
    @Published private(set) var offers: [ServiceOffer] = []
    @Published private(set) var isWorking = false
    @Published private(set) var isCanceling = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isCached = false
    @Published private(set) var refreshedAt: Date?
    @Published private(set) var retryAfter: Date?
    /// The server answered select with 404: its provider_inbox flag is off, so choosing is hidden.
    @Published private(set) var bookingUnavailable = false
    @Published private(set) var requiresMemberUpgrade = false
    private enum Operation { case read, mutation, cancel }
    private var operation: Operation?
    private let service: RequestServing
    private let now: () -> Date
    private let sleep: (Int) async throws -> Void
    private var revision = UUID()
    private var cooldown: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    /// A retry resends the same body under the same key, so a slow network cannot create two asks.
    private var createAttempt: (body: AskBody, key: String)?
    private var answerAttempt: (id: String, value: String, key: String)?
    /// One key per choice: a retry of the same offer after a lost response replays, never double-selects.
    private var selectAttempt: (offerId: String, key: String)?
    private var active = true
    static let placePollSeconds = 5
    /// A ranked request can still gain offers from later waves: a gentle check, only while young.
    static let rankedPollSeconds = 15
    static let rankedRefreshWindow: TimeInterval = 10 * 60

    init(service: RequestServing, booking: CustomerBooking? = nil, now: @escaping () -> Date = Date.init,
         sleep: @escaping (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.service = service
        self.now = now
        self.sleep = sleep
        if let booking {
            request = booking.request
            offers = [booking.offer]
            isCached = true
        }
    }
    deinit { polling?.cancel(); cooldown?.cancel() }

    var textError: String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Type what you need, or tap an example." }
        if text.unicodeScalars.count > 500 { return "Keep it to 500 characters or fewer." }
        if text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) {
            return "Use plain text without control characters."
        }
        return nil
    }
    var canRetry: Bool { retryAfter.map { now() >= $0 } ?? true }
    var canCancel: Bool { !isCanceling && operation != .mutation && request?.status.canCancel == true }

    func submit(location: RequestLocation) async {
        guard !isWorking, canRetry, !hasActiveAsk else { return }
        guard textError == nil, location.isValid else {
            draftError = (textError != nil)
            errorMessage = textError ?? "Choose a valid search location."
            return
        }
        // Retry identity follows the encoded body, even if a new fix moves within one coarse cell.
        let body = AskBody(text: text.trimmingCharacters(in: .whitespacesAndNewlines), location: location.coarsened)
        if createAttempt?.body != body { createAttempt = (body, UUID().uuidString) }
        guard let attempt = createAttempt else { return }
        let sentDraft = draftRevision
        submittedDraftRevision = sentDraft
        let token = begin(operation: .mutation)
        do {
            let result = try await service.ask(attempt.body, key: attempt.key)
            guard revision == token else { return }
            try await accept(result, token: token, replacing: true)
        } catch { fail(error, token: token, creating: true) }
        finish(token)
    }

    func answer(_ value: String) async {
        if let askId, let question = askQuestion {
            await answerAsk(askId, question: question, value: value)
            return
        }
        guard !isWorking, canRetry, let request, let question = request.clarification,
              question.options.contains(where: { $0.value == value }) else { return }
        if answerAttempt?.id != question.clarificationId || answerAttempt?.value != value {
            answerAttempt = (question.clarificationId, value, UUID().uuidString)
        }
        guard let attempt = answerAttempt else { return }
        let token = begin()
        do {
            let result = try await service.answer(request.requestId, clarificationId: attempt.id,
                                                  value: attempt.value, key: attempt.key)
            guard revision == token else { return }
            try await accept(result, token: token)
        } catch { fail(error, token: token) }
        finish(token)
    }

    private func answerAsk(_ id: String, question: ServiceRequest.Clarification, value: String) async {
        guard !isWorking, canRetry, question.options.contains(where: { $0.value == value }) else { return }
        if answerAttempt?.id != question.clarificationId || answerAttempt?.value != value {
            answerAttempt = (question.clarificationId, value, UUID().uuidString)
        }
        guard let attempt = answerAttempt else { return }
        let token = begin()
        do {
            let result = try await service.answerAsk(id, clarificationId: attempt.id, value: attempt.value, key: attempt.key)
            guard revision == token else { return }
            try await accept(result, token: token)
        } catch { fail(error, token: token) }
        finish(token)
    }

    func refresh() async {
        if request == nil, let askId, !isWorking, canRetry {
            let token = begin(operation: .read)
            do {
                let result = try await service.getAsk(askId)
                guard revision == token else { return }
                try await accept(result, token: token)
            } catch { fail(error, token: token) }
            finish(token)
            return
        }
        guard !isWorking, canRetry, let request else { return }
        let token = begin(operation: .read)
        do {
            let result = try await service.get(request.requestId)
            guard revision == token else { return }
            try await accept(result, token: token)
        } catch { fail(error, token: token) }
        finish(token)
    }

    /// Asks the offer's provider to confirm. Nothing is booked here: the server moves the request
    /// to user_selected with a pending reservation, and only the provider can confirm it.
    func select(_ offer: ServiceOffer) async {
        guard !isWorking, canRetry, !bookingUnavailable, let request, request.status == .ranked,
              offer.source != .seed, offers.contains(where: { $0.offerId == offer.offerId }) else { return }
        if selectAttempt?.offerId != offer.offerId { selectAttempt = (offer.offerId, UUID().uuidString) }
        guard let attempt = selectAttempt else { return }
        let token = begin()
        do {
            let result = try await service.select(request.requestId, offerId: attempt.offerId, key: attempt.key)
            guard revision == token else { return }
            selectAttempt = nil
            try await accept(result, token: token)
        } catch let api as APIError where api.code == "not_found" {
            guard revision == token else { return }
            if api.fieldCode == "offer_not_found" || api.fieldCode == "expired" {
                selectAttempt = nil
                isWorking = false
                operation = nil
                await refresh()
                guard errorMessage == nil else { return }
                errorMessage = api.fieldCode == "expired"
                    ? "That offer expired. These are the current offers."
                    : "That offer is no longer available. These are the current offers."
                isCached = false
                return
            }
            if api.fieldCode == "feature_disabled" || api.fieldCode == "not_found"
                || (api.fieldCode == nil && api.requestID == nil && api.message == "Something went wrong. Please try again.") {
                bookingUnavailable = true
            } else {
                do {
                    let current = try await service.get(request.requestId)
                    guard revision == token else { return }
                    if current.status == .ranked {
                        bookingUnavailable = true
                    } else {
                        selectAttempt = nil
                        try await accept(current, token: token)
                    }
                } catch { fail(error, token: token) }
            }
        } catch let api as APIError where api.code == "conflict" {
            // Someone else's choice, an expired offer or a changed request: show the server's state.
            guard revision == token else { return }
            // Still being handled: keep the key so a retry replays the first choice, never a second one.
            if api.fieldCode != "request_in_progress" { selectAttempt = nil }
            isWorking = false
            operation = nil
            await refresh()
            guard errorMessage == nil else { return }
            switch api.fieldCode {
            case "already_selected": errorMessage = "An offer was already chosen for this request. This is its current state."
            case "request_in_progress": errorMessage = "Your choice is still being sent. Wait, then try again."
            default: errorMessage = "That offer can't be chosen any more. These are the current offers."
            }
            isCached = false
            return
        } catch { fail(error, token: token) }
        finish(token)
    }

    /// Cancellation supersedes a GET already in flight. A late GET cannot replace the
    /// authoritative cancellation response, even if the transport ignores cancellation.
    func cancel() async {
        guard canCancel, let request, request.status.canCancel else { return }
        let token = begin(operation: .cancel, keepCooldown: true)
        do {
            let result = try await service.cancel(request.requestId, expected: request.status)
            guard revision == token else { return }
            try await accept(result, token: token)
        } catch let api as APIError where api.code == "conflict" && api.fieldCode == "booking_changed" {
            guard revision == token else { return }
            // Re-read, never replay the cancellation against a different booking state.
            do {
                let current = try await service.get(request.requestId)
                guard revision == token else { return }
                try await accept(current, token: token)
                guard revision == token else { return }
                errorMessage = "Your booking changed. Nothing was canceled. Review its current status before deciding."
            } catch { fail(error, token: token) }
        } catch { fail(error, token: token) }
        finish(token)
    }

    func startAgain() {
        guard !isWorking, !hasActiveAsk else { return }
        resetComposer()
    }

    func prepareRetweak(text: String) {
        startAgain()
        guard !isWorking, !hasActiveAsk else { return }
        self.text = text
    }

    /// Only detach a booking once Activity has verified it can reopen the server record.
    func leaveBookingForNewRequest() {
        guard !isWorking, request?.status == .confirmed || request?.status == .userSelected else { return }
        resetComposer()
    }

    private func resetComposer() {
        openAnswer = false
        text = ""
        bookingUnavailable = false
        requiresMemberUpgrade = false
        polling?.cancel()
        revision = UUID()
        request = nil
        askId = nil
        placeQuestion = nil
        askQuestion = nil
        offers = []
        if retryAfter == nil { errorMessage = nil }
        isCached = false
        refreshedAt = nil
        createAttempt = nil
        submittedDraftRevision = nil
        answerAttempt = nil
        selectAttempt = nil
    }

    func setActive(_ active: Bool) {
        self.active = active
        polling?.cancel()
        if active {
            if let deadline = retryAfter, now() >= deadline {
                cooldown?.cancel()
                cooldown = nil
                retryAfter = nil
                if errorMessage?.hasPrefix("Too many requests.") == true { errorMessage = nil }
            }
            schedulePolling()
        }
        else if hasAsk { isCached = true }
    }

    private func begin(operation: Operation = .mutation, keepCooldown: Bool = false) -> UUID {
        polling?.cancel()
        revision = UUID()
        isWorking = true
        self.operation = operation
        isCanceling = (operation == .cancel)
        requiresMemberUpgrade = false
        if !keepCooldown || (retryAfter.map { now() >= $0 } ?? false) {
            cooldown?.cancel()
            cooldown = nil
            retryAfter = nil
        }
        draftError = false
        if retryAfter == nil { errorMessage = nil }
        return revision
    }
    private func accept(_ result: AskResult, token: UUID, replacing: Bool = false) async throws {
        _ = try result.validated()
        if replacing {
            createAttempt = nil
            bookingUnavailable = false
            selectAttempt = nil
            answerAttempt = nil
        }
        askId = result.askId
        placeQuestion = result.placeQuestion
        askQuestion = result.clarification
        refreshedAt = now()
        isCached = !active
        if let request = result.request { try await accept(request, token: token) }
        else { request = nil; offers = [] }
    }
    private func accept(_ result: ServiceRequest, token: UUID) async throws {
        _ = try result.validated()
        if request?.requestId != result.requestId { offers = [] }
        request = result
        refreshedAt = now()
        isCached = !active
        // The offers endpoint lists only open offers. The accepted terms still belong
        // to this reservation, even after the offer stops being available for selection.
        if let booking = result.reservation, [.pending, .confirmed].contains(booking.status) {
            offers = offers.filter { $0.offerId == booking.offerId }
        } else if [.chooseOffer, .showResult].contains(result.nextAction)
            || (result.nextAction == .waitForOffers && result.progress.offersReady > 0) {
            let received = try await service.offers(result.requestId).validated(for: result.requestId)
            guard revision == token else { return }
            offers = received.offers
        } else {
            offers = []
        }
    }
    private func finish(_ token: UUID) {
        guard revision == token else { return }
        isWorking = false
        isCanceling = false
        operation = nil
        if errorMessage == nil { schedulePolling() }
    }
    private func schedulePolling() {
        guard active, !isWorking, errorMessage == nil else { return }
        let interval: Int
        if let request, [.waitForOffers, .awaitSupplierConfirmation].contains(request.nextAction),
           let serverInterval = request.pollAfterSeconds {
            interval = serverInterval
        } else if let request, request.nextAction == .chooseOffer,
                  now().timeIntervalSince(request.createdAt) < Self.rankedRefreshWindow {
            interval = Self.rankedPollSeconds
        } else if request == nil, placeQuestion?.status == .asking {
            // Place questions carry no poll interval; check at the same cadence as requests.
            interval = Self.placePollSeconds
        } else { return }
        let token = revision
        let sleep = self.sleep
        polling = Task { [weak self] in
            do {
                try await sleep(interval)
                try Task.checkCancellation()
                guard let self, self.revision == token else { return }
                // The next refresh owns a new task; it must not cancel its own caller.
                self.polling = nil
                await self.refresh()
            } catch { /* Suspension and navigation never become user-facing failures. */ }
        }
    }
    private func fail(_ error: Error, token: UUID, creating: Bool = false) {
        guard revision == token else { return }
        if creating, let api = error as? APIError,
           api.fieldCode != "consent_required",
           api.code == "restricted_intent" || api.code == "validation_failed",
           submittedDraftRevision != draftRevision {
            return
        }
        isCached = hasAsk
        if let api = error as? APIError {
            if api.code == "rate_limited" {
                let delay = max(1, min(api.retryAfterSeconds ?? 60, 3600))
                let deadline = now().addingTimeInterval(TimeInterval(delay))
                retryAfter = deadline
                errorMessage = "Too many requests. Try again at \(deadline.formatted(date: .omitted, time: .standard))."
                cooldown?.cancel()
                let sleep = self.sleep
                cooldown = Task { [weak self] in
                    do { try await sleep(delay) } catch { return }
                    guard !Task.isCancelled, let self, self.retryAfter == deadline else { return }
                    self.retryAfter = nil
                    if self.errorMessage?.hasPrefix("Too many requests.") == true {
                        self.errorMessage = nil
                    }
                    self.schedulePolling()
                }
            } else if api.fieldCode == "consent_required" {
                errorMessage = "Accept the current terms in your account before making a request. Nothing was created."
            } else if api.code == "forbidden" {
                requiresMemberUpgrade = true
                errorMessage = api.message
            } else if api.code == "restricted_intent" || api.code == "validation_failed" {
                if creating { draftError = true }
                if api.code == "restricted_intent" {
                    errorMessage = "PLUG cannot help with this request. Nobody was contacted."
                } else {
                    errorMessage = api.fieldCode == "out_of_range"
                        ? "Use a positive budget in dollars and cents and a distance up to about 30 miles. Nothing was created."
                        : "Check your request and location. Nothing was created."
                }
            } else if api.code == "unauthenticated" {
                cooldown?.cancel()
                cooldown = nil
                retryAfter = nil
                // A revoked or switched account must never keep displaying the previous account's snapshot.
                request = nil
                askId = nil
                placeQuestion = nil
                askQuestion = nil
                offers = []
                isCached = false
                errorMessage = "Your session ended. Sign in again to continue."
            } else if api.code == "not_found" {
                cooldown?.cancel()
                cooldown = nil
                retryAfter = nil
                request = nil
                askId = nil
                placeQuestion = nil
                askQuestion = nil
                offers = []
                isCached = false
                // A background or pull refresh of an ask the server dropped is not the user's doing: clear it quietly.
                // Callers of fail() run inside begin(), so operation is still the one that failed.
                errorMessage = operation == .read ? nil : "This ask has ended."
            } else if api.code == "conflict" {
                errorMessage = "This request changed on the server. Refresh to see its current state."
            } else {
                errorMessage = creating
                    ? "We could not confirm whether your request was saved. Retry the same request safely."
                    : "We could not update this request. Refresh to check the server's current state."
            }
        } else {
            errorMessage = creating
                ? "Unable to connect. Your input is kept here. Retry the same request safely when you are online."
                : "Unable to connect. Showing the last server update. Refresh when you are online."
        }
    }
}
