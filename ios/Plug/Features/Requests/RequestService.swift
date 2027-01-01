import Foundation

@MainActor
protocol RequestServing {
    func create(_ body: CreateServiceRequest, key: String) async throws -> ServiceRequest
    func get(_ id: String) async throws -> ServiceRequest
    func answer(_ id: String, clarificationId: String, value: String, key: String) async throws -> ServiceRequest
    func offers(_ id: String) async throws -> ServiceOfferList
    func cancel(_ id: String, expected: ServiceRequest.Status) async throws -> ServiceRequest
    // Manual v4 §12A, §12B.
    func ask(_ body: AskBody, key: String) async throws -> AskResult
    func getAsk(_ id: String) async throws -> AskResult
    func answerAsk(_ id: String, clarificationId: String, value: String, key: String) async throws -> AskResult
    func proposeSkills(_ description: String) async throws -> SkillProposal
    func setProvider(_ setup: ProviderSetup) async throws -> ProviderProfile
    func providerProfile() async throws -> ProviderProfile?
    // Contract 0.7.0 booking and the provider inbox. Every one of these is 404 while the
    // server's provider_inbox flag is off.
    func select(_ id: String, offerId: String, key: String) async throws -> ServiceRequest
    func inbox() async throws -> ProviderInbox?
    func decline(_ matchId: String, reason: DeclineReason?) async throws -> InboxItem
    func sendOffer(_ requestId: String, _ body: ProviderOfferCreate, key: String) async throws -> ServiceOffer
    func answerReservation(_ matchId: String, _ answer: ReservationAnswer) async throws -> InboxItem
}

@MainActor
struct RequestService: RequestServing {
    let client: APIClient
    let sessions: SessionStore
    let userId: String

    private func token() async throws -> String {
        let token: String
        do { token = try await sessions.validAccessToken() } catch { AuthenticationModel.report(error); throw error }
        guard await sessions.current()?.account.userId == userId else { throw APIError.signedOut() }
        return token
    }
    private func owned<Response: Decodable>(_ endpoint: Endpoint, as: Response.Type) async throws -> Response {
        let result: Response
        do { result = try await client.send(endpoint, as: Response.self) } catch { AuthenticationModel.report(error); throw error }
        try Task.checkCancellation()
        guard await sessions.current()?.account.userId == userId else { throw APIError.signedOut() }
        return result
    }
    private func path(_ id: String) throws -> String {
        guard id.range(of: "^req_[A-Za-z0-9-]+$", options: .regularExpression) != nil else {
            throw APIError.contractViolation(requestID: nil)
        }
        return "v1/requests/\(id)"
    }
    func create(_ body: CreateServiceRequest, key: String) async throws -> ServiceRequest {
        var endpoint = try Endpoint.post("v1/requests", body: body, accessToken: await token())
        endpoint.idempotencyKey = key
        return try await owned(endpoint, as: ServiceRequest.self).validated()
    }
    func get(_ id: String) async throws -> ServiceRequest {
        let result = try await owned(Endpoint.get(try path(id), accessToken: await token()), as: ServiceRequest.self).validated()
        guard result.requestId == id else { throw APIError.contractViolation(requestID: nil) }
        return result
    }
    func answer(_ id: String, clarificationId: String, value: String, key: String) async throws -> ServiceRequest {
        struct Answer: Encodable { let clarificationId: String; let value: String }
        var endpoint = try Endpoint.post(try path(id) + "/clarifications",
            body: Answer(clarificationId: clarificationId, value: value), accessToken: await token())
        endpoint.idempotencyKey = key
        let result = try await owned(endpoint, as: ServiceRequest.self).validated()
        guard result.requestId == id else { throw APIError.contractViolation(requestID: nil) }
        return result
    }
    func offers(_ id: String) async throws -> ServiceOfferList {
        var endpoint = Endpoint.get(try path(id) + "/offers", accessToken: try await token())
        // Twenty valid offers can exceed the identity API's original 16 KB bound.
        endpoint.maximumResponseBytes = 2_097_152
        return try await owned(endpoint, as: ServiceOfferList.self).validated(for: id)
    }
    func bookings(scope: BookingScope = .active, after cursor: String? = nil) async throws -> CustomerBookingList {
        var endpoint = Endpoint.get("v1/bookings", accessToken: try await token())
        endpoint.maximumResponseBytes = 2_097_152
        if scope != .active {
            endpoint.queryItems = [URLQueryItem(name: "scope", value: scope.rawValue)]
        }
        if let cursor { endpoint.queryItems.append(URLQueryItem(name: "cursor", value: cursor)) }
        let page = try await owned(endpoint, as: CustomerBookingList.self)
        _ = try page.validated(scope: scope, after: cursor)
        return page
    }
    func cancel(_ id: String, expected: ServiceRequest.Status) async throws -> ServiceRequest {
        var endpoint = Endpoint.post(try path(id) + "/cancel", accessToken: try await token())
        switch expected {
        case .confirmed: endpoint.expectedBookingState = "confirmed"
        case .userSelected: endpoint.expectedBookingState = "pending"
        default: endpoint.expectedBookingState = "none"
        }
        let result = try await owned(endpoint, as: ServiceRequest.self).validated()
        guard result.requestId == id, result.status == .canceled else { throw APIError.contractViolation(requestID: nil) }
        return result
    }
    private func askPath(_ id: String) throws -> String {
        guard id.range(of: "^ask_[A-Za-z0-9-]+$", options: .regularExpression) != nil else {
            throw APIError.contractViolation(requestID: nil)
        }
        return "v1/asks/\(id)"
    }
    func ask(_ body: AskBody, key: String) async throws -> AskResult {
        var endpoint = try Endpoint.post("v1/asks", body: body, accessToken: await token())
        endpoint.idempotencyKey = key
        return try await owned(endpoint, as: AskResult.self).validated()
    }
    func getAsk(_ id: String) async throws -> AskResult {
        let result = try await owned(Endpoint.get(try askPath(id), accessToken: await token()), as: AskResult.self).validated()
        guard result.askId == id else { throw APIError.contractViolation(requestID: nil) }
        return result
    }
    func asks(scope: BookingScope, after cursor: String? = nil) async throws -> AskList {
        var endpoint = Endpoint.get("v1/asks", accessToken: try await token())
        // Twenty asks of 500 four-byte characters exceed the default bound.
        endpoint.maximumResponseBytes = 65_536
        endpoint.queryItems = [URLQueryItem(name: "scope", value: scope.rawValue)]
        if let cursor { endpoint.queryItems.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await owned(endpoint, as: AskList.self).validated(scope: scope, after: cursor)
    }
    func answerAsk(_ id: String, clarificationId: String, value: String, key: String) async throws -> AskResult {
        struct Answer: Encodable { let clarificationId: String; let value: String }
        var endpoint = try Endpoint.post(try askPath(id) + "/clarifications",
            body: Answer(clarificationId: clarificationId, value: value), accessToken: await token())
        endpoint.idempotencyKey = key
        let result = try await owned(endpoint, as: AskResult.self).validated()
        guard result.askId == id else { throw APIError.contractViolation(requestID: nil) }
        return result
    }
    func proposeSkills(_ description: String) async throws -> SkillProposal {
        struct Body: Encodable { let description: String }
        return try await owned(try Endpoint.post("v1/providers/skills/propose", body: Body(description: description),
            accessToken: await token()), as: SkillProposal.self)
    }
    func setProvider(_ setup: ProviderSetup) async throws -> ProviderProfile {
        var endpoint = try Endpoint.post("v1/providers/skills", body: setup, accessToken: await token())
        endpoint.maximumResponseBytes = 98_304
        return try await owned(endpoint, as: ProviderProfile.self)
    }
    /// Nil when the caller has not offered a service yet (the server answers 404).
    func providerProfile() async throws -> ProviderProfile? {
        var endpoint = Endpoint.get("v1/providers/me", accessToken: try await token())
        endpoint.maximumResponseBytes = 98_304
        do { return try await owned(endpoint, as: ProviderProfile.self) }
        catch let error as APIError where error.code == "not_found" { return nil }
    }

    func select(_ id: String, offerId: String, key: String) async throws -> ServiceRequest {
        struct Selection: Encodable { let offerId: String }
        guard offerId.range(of: "^off_[A-Za-z0-9-]{1,60}$", options: .regularExpression) != nil else {
            throw APIError.contractViolation(requestID: nil)
        }
        var endpoint = try Endpoint.post(try path(id) + "/select", body: Selection(offerId: offerId), accessToken: await token())
        endpoint.idempotencyKey = key
        let result = try await owned(endpoint, as: ServiceRequest.self).validated()
        guard result.requestId == id, result.reservation?.offerId == offerId else { throw APIError.contractViolation(requestID: nil) }
        return result
    }
    private func matchPath(_ id: String) throws -> String {
        guard id.range(of: "^mat_[A-Za-z0-9-]{1,60}$", options: .regularExpression) != nil else {
            throw APIError.contractViolation(requestID: nil)
        }
        return "v1/providers/me/inbox/\(id)"
    }
    /// Nil when the inbox is not there for this caller: no provider profile, or the server's
    /// provider_inbox flag is off. Both answer 404, and the app then says inbox delivery is not on.
    func inbox() async throws -> ProviderInbox? {
        var endpoint = Endpoint.get("v1/providers/me/inbox", accessToken: try await token())
        // Fifty items, each with an offer that may carry a business photo.
        endpoint.maximumResponseBytes = 4_194_304
        do { return try await owned(endpoint, as: ProviderInbox.self).validated() }
        catch let error as APIError where error.code == "not_found" { return nil }
    }
    func decline(_ matchId: String, reason: DeclineReason?) async throws -> InboxItem {
        struct Body: Encodable { let reason: DeclineReason? }
        var endpoint = try Endpoint.post(try matchPath(matchId) + "/decline", body: Body(reason: reason), accessToken: await token())
        endpoint.maximumResponseBytes = 98_304
        return try await item(endpoint, matchId: matchId)
    }
    func sendOffer(_ requestId: String, _ body: ProviderOfferCreate, key: String) async throws -> ServiceOffer {
        var endpoint = try Endpoint.post(try path(requestId) + "/offers", body: body, accessToken: await token())
        endpoint.idempotencyKey = key
        endpoint.maximumResponseBytes = 98_304
        let offer = try await owned(endpoint, as: ServiceOffer.self)
        guard offer.isValid, offer.source == .portal else { throw APIError.contractViolation(requestID: nil) }
        return offer
    }
    func answerReservation(_ matchId: String, _ answer: ReservationAnswer) async throws -> InboxItem {
        struct Body: Encodable { let decision: ReservationAnswer }
        var endpoint = try Endpoint.post(try matchPath(matchId) + "/reservation", body: Body(decision: answer), accessToken: await token())
        endpoint.maximumResponseBytes = 98_304
        return try await item(endpoint, matchId: matchId)
    }
    private func item(_ endpoint: Endpoint, matchId: String) async throws -> InboxItem {
        let item = try await owned(endpoint, as: InboxItem.self)
        guard item.isValid, item.matchId == matchId else { throw APIError.contractViolation(requestID: nil) }
        return item
    }
}

extension RequestService {
    func liveDirectory() async throws -> [LivePlace] {
        struct Directory: Decodable { let places: [LivePlace] }
        let endpoint = Endpoint.get("v1/live-checks/places", accessToken: try await token())
        let places = try await owned(endpoint, as: Directory.self).places
        guard LivePlace.validList(places, limit: 50) else { throw APIError.contractViolation(requestID: nil) }
        return places
    }

    func trends(_ place: String, topic: LiveTopic) async throws -> [Int: Int] {
        var endpoint = Endpoint.get("v1/live-checks/trends", accessToken: try await token())
        endpoint.queryItems = [.init(name: "place_id", value: place), .init(name: "topic", value: topic.rawValue)]
        return try await owned(endpoint, as: PlaceTrends.self).levels(for: topic)
    }

    func nowResult(_ place: String, topic: LiveTopic) async throws -> NowResult {
        var endpoint = Endpoint.get("v1/now", accessToken: try await token())
        endpoint.queryItems = [.init(name: "place_id", value: place), .init(name: "topic", value: topic.rawValue)]
        return try await owned(endpoint, as: NowResult.self).validated()
    }

    func startCheck(_ place: String, topic: LiveTopic, key: String) async throws -> LiveCheck {
        struct Start: Encodable { let placeId: String; let topic: LiveTopic }
        var endpoint = try Endpoint.post("v1/live-checks", body: Start(placeId: place, topic: topic), accessToken: await token())
        endpoint.idempotencyKey = key
        let check = try await owned(endpoint, as: LiveCheck.self).validated()
        guard check.placeId == place, check.topic == topic else { throw APIError.contractViolation(requestID: nil) }
        return check
    }

    func loadCheck(_ id: String, stopKey: String? = nil) async throws -> LiveCheck {
        guard id.wholeMatch(of: #/chk_[a-zA-Z0-9-]{1,60}/#) != nil else { throw APIError.contractViolation(requestID: nil) }
        let path = "v1/live-checks/" + id
        let access = try await token()
        var endpoint = stopKey == nil ? Endpoint.get(path, accessToken: access) : Endpoint.post(path + "/stop", accessToken: access)
        endpoint.idempotencyKey = stopKey
        let check = try await owned(endpoint, as: LiveCheck.self).validated()
        guard check.checkId == id else { throw APIError.contractViolation(requestID: nil) }
        return check
    }

    func scoutAvailability() async throws -> Date? {
        struct Availability: Decodable { let availableUntil: Date? }
        let endpoint = Endpoint.get("v1/scout/preferences", accessToken: try await token())
        return try await owned(endpoint, as: Availability.self).availableUntil
    }

    func scoutPreference(_ presence: ScoutPresence) async throws {
        struct Saved: Decodable { let enabled: Bool }
        let endpoint = try Endpoint(method: "PUT", path: "v1/scout/preferences",
                                    body: PlugJSON.encoder.encode(presence), accessToken: await token())
        guard try await owned(endpoint, as: Saved.self).enabled == presence.enabled else {
            throw APIError.contractViolation(requestID: nil)
        }
    }

    func getNeighborPreference() async throws -> NeighborPreference {
        let endpoint = Endpoint.get("v1/neighbors/me/preferences", accessToken: try await token())
        return try await owned(endpoint, as: NeighborPreference.self)
    }

    func setNeighborPreference(_ update: NeighborPreferenceUpdate) async throws -> NeighborPreference {
        let endpoint = try Endpoint(method: "PUT", path: "v1/neighbors/me/preferences",
                                    body: PlugJSON.encoder.encode(update), accessToken: await token())
        let saved = try await owned(endpoint, as: NeighborPreference.self)
        guard saved.helpRequests == update.helpRequests else { throw APIError.contractViolation(requestID: nil) }
        return saved
    }

    func neighborAsks() async throws -> [NeighborAsk] {
        let endpoint = Endpoint.get("v1/neighbors/me/asks", accessToken: try await token())
        let list = try await owned(endpoint, as: NeighborAskList.self)
        guard list.items.count <= 20, list.items.allSatisfy(\.isValid) else { throw APIError.contractViolation(requestID: nil) }
        return list.items
    }

    func replyToNeighborAsk(_ askId: String, _ body: NeighborReplyBody, key: String) async throws -> NeighborReply {
        guard NeighborHelp.matches(askId, "^nbr_[A-Za-z0-9-]{1,60}$") else { throw APIError.contractViolation(requestID: nil) }
        var endpoint = try Endpoint.post("v1/neighbors/me/asks/\(askId)/reply", body: body, accessToken: await token())
        endpoint.idempotencyKey = key
        let reply = try await owned(endpoint, as: NeighborReply.self)
        guard reply.isValid, reply.priceCents == body.priceCents else { throw APIError.contractViolation(requestID: nil) }
        return reply
    }

    func neighborReplies(_ requestId: String) async throws -> [NeighborReply] {
        let endpoint = Endpoint.get(try path(requestId) + "/neighbor-replies", accessToken: try await token())
        let list = try await owned(endpoint, as: NeighborReplyList.self)
        guard list.items.count <= 5, list.items.allSatisfy(\.isValid) else { throw APIError.contractViolation(requestID: nil) }
        return list.items
    }

    func acceptNeighborReply(_ requestId: String, replyId: String, key: String) async throws -> NeighborReply {
        guard NeighborHelp.matches(replyId, "^nrp_[A-Za-z0-9-]{1,60}$") else { throw APIError.contractViolation(requestID: nil) }
        var endpoint = Endpoint.post(try path(requestId) + "/neighbor-replies/\(replyId)/accept", accessToken: try await token())
        endpoint.idempotencyKey = key
        let reply = try await owned(endpoint, as: NeighborReply.self)
        guard reply.isValid, reply.replyId == replyId, reply.accepted else { throw APIError.contractViolation(requestID: nil) }
        return reply
    }

    private func messagesPath(_ replyId: String) throws -> String {
        guard NeighborHelp.validReplyId(replyId) else { throw APIError.contractViolation(requestID: nil) }
        return "v1/neighbors/replies/\(replyId)/messages"
    }

    func neighborMessages(_ replyId: String, after: String?) async throws -> NeighborMessageList {
        var endpoint = Endpoint.get(try messagesPath(replyId), accessToken: try await token())
        if let after { endpoint.queryItems = [URLQueryItem(name: "after", value: after)] }
        let list = try await owned(endpoint, as: NeighborMessageList.self)
        guard list.items.count <= 100, list.items.allSatisfy(\.isValid) else { throw APIError.contractViolation(requestID: nil) }
        return list
    }

    func sendNeighborMessage(_ replyId: String, body: String, key: String) async throws -> NeighborMessage {
        var endpoint = try Endpoint.post(messagesPath(replyId), body: NeighborMessageBody(body: body), accessToken: await token())
        endpoint.idempotencyKey = key
        let message = try await owned(endpoint, as: NeighborMessage.self)
        guard message.isValid else { throw APIError.contractViolation(requestID: nil) }
        return message
    }

    func closeNeighborMessages(_ replyId: String) async throws {
        let endpoint = Endpoint.post(try messagesPath(replyId) + "/close", accessToken: try await token())
        try await client.sendExpectingNoContent(endpoint)
        guard await sessions.current()?.account.userId == userId else { throw APIError.signedOut() }
    }

    func scoutTasks() async throws -> [ScoutTask] {
        struct Inbox: Decodable { let tasks: [ScoutTask] }
        let endpoint = Endpoint.get("v1/scout/tasks", accessToken: try await token())
        return try await owned(endpoint, as: Inbox.self).tasks
    }

    func answerScoutTask(_ task: ScoutTask, option: String, key: String) async throws -> Int {
        struct Reply: Encodable { let topic: LiveTopic; let option: String }
        struct Receipt: Decodable { let taskId: String; let creditsAwarded: Int; let outcome: String }
        guard task.taskId.wholeMatch(of: #/tsk_[a-zA-Z0-9-]{1,60}/#) != nil,
              option == "skip" || task.topic.options.contains(where: { $0.0 == option })
        else { throw APIError.contractViolation(requestID: nil) }
        var endpoint = try Endpoint.post("v1/scout/tasks/" + task.taskId + "/answer",
                                         body: Reply(topic: task.topic, option: option), accessToken: await token())
        endpoint.idempotencyKey = key
        let receipt = try await owned(endpoint, as: Receipt.self)
        guard receipt.taskId == task.taskId, (0...1).contains(receipt.creditsAwarded),
              option == "skip" ? receipt.outcome == "skipped" && receipt.creditsAwarded == 0 : receipt.outcome == "accepted"
        else { throw APIError.contractViolation(requestID: nil) }
        return receipt.creditsAwarded
    }
}

struct JobRating: Encodable, Equatable {
    let score: Int
    let review: String?
}

struct RatingReceipt: Decodable, Equatable {
    enum Status: String, Decodable { case submitted, held, published, overturned }
    let ratingId: String
    let status: Status

    func validated() throws -> Self {
        guard ratingId.range(of: "^rat_[A-Za-z0-9-]{1,60}$", options: .regularExpression) != nil else {
            throw APIError.contractViolation(requestID: nil)
        }
        return self
    }
}

extension RequestService {
    func rating(_ id: String) async throws -> RatingReceipt? {
        let endpoint = try Endpoint.get(path(id) + "/rating", accessToken: await token())
        do { return try await owned(endpoint, as: RatingReceipt.self).validated() }
        catch let error as APIError where error.code == "not_found" { return nil }
    }

    func rate(_ id: String, body: JobRating, key: String) async throws -> RatingReceipt {
        var endpoint = try Endpoint.post(path(id) + "/rating", body: body, accessToken: await token())
        endpoint.idempotencyKey = key
        return try await owned(endpoint, as: RatingReceipt.self).validated()
    }

    func outcome(_ id: String) async throws -> BookingOutcome? {
        let endpoint = try Endpoint.get(path(id) + "/outcome", accessToken: await token())
        do { return try await owned(endpoint, as: BookingOutcome.self) }
        catch let error as APIError where error.code == "not_found" { return nil }
    }

    func submitOutcome(_ id: String, response: BookingOutcome.Choice) async throws -> BookingOutcome {
        let endpoint = try Endpoint.post(path(id) + "/outcome", body: BookingOutcomeSubmit(response: response), accessToken: await token())
        return try await owned(endpoint, as: BookingOutcome.self)
    }
}

struct BookingOutcome: Decodable, Equatable {
    enum State: String, Decodable { case scheduled, awaiting, working, disputed, completed }
    enum Choice: String, Codable, CaseIterable, Identifiable {
        case completed, working, noShow = "no_show", problem
        var id: String { rawValue }
        var title: String {
            switch self {
            case .completed: return "Completed"
            case .working: return "Still working"
            case .noShow: return "No-show"
            case .problem: return "Problem"
            }
        }
    }
    let state: State
    let response: Choice?
    let bothRequired: Bool
}

struct BookingOutcomeSubmit: Encodable {
    let response: BookingOutcome.Choice
}

struct ProviderReview: Identifiable, Decodable {
    let ratingId: String
    let score: Int
    let review: String?
    let status: RatingReceipt.Status
    let canDispute: Bool
    let submittedAt: Date
    var id: String { ratingId }
}

extension RequestService {
    func reputation() async throws -> ReputationV2 {
        let endpoint = Endpoint.get("v1/me/reputation/v2", accessToken: try await token())
        return try await owned(endpoint, as: ReputationV2.self).validated()
    }

    static let reviewPageSize = 10

    func providerReviews(after cursor: String? = nil) async throws -> [ProviderReview] {
        var endpoint = Endpoint.get("v1/providers/me/ratings", accessToken: try await token())
        // One lookahead row avoids an empty load-more action on exact page boundaries.
        endpoint.queryItems = [.init(name: "limit", value: String(Self.reviewPageSize + 1))]
        if let cursor { endpoint.queryItems.append(.init(name: "cursor", value: cursor)) }
        let reviews = try await owned(endpoint, as: [ProviderReview].self)
        guard reviews.count <= Self.reviewPageSize + 1, Set(reviews.map(\.id)).count == reviews.count,
              !reviews.contains(where: { $0.id == cursor }) else { throw APIError.contractViolation(requestID: nil) }
        for item in reviews {
            _ = try RatingReceipt(ratingId: item.id, status: item.status).validated()
            guard (0...100).contains(item.score), item.status != .submitted,
                  item.status == .published || (!item.canDispute && item.review == nil) else {
                throw APIError.contractViolation(requestID: nil)
            }
        }
        return reviews
    }

    func dispute(_ item: ProviderReview, reason: String, key: String) async throws {
        struct Reason: Encodable { let reason: String }
        struct Receipt: Decodable { let caseId: String; let status: String }
        _ = try RatingReceipt(ratingId: item.id, status: item.status).validated()
        guard item.canDispute, item.status == .published else { throw APIError.contractViolation(requestID: nil) }
        var endpoint = try Endpoint.post("v1/ratings/\(item.id)/disputes", body: Reason(reason: reason), accessToken: await token())
        endpoint.idempotencyKey = key
        let receipt = try await owned(endpoint, as: Receipt.self)
        guard receipt.caseId.hasPrefix("case_"), receipt.status == "received" else {
            throw APIError.contractViolation(requestID: nil)
        }
    }
}

struct AccountSession: Decodable, Identifiable {
    let sessionId: String
    let current: Bool
    let createdAt, lastUsedAt, expiresAt: Date
    var id: String { sessionId }

    var validID: Bool {
        sessionId.range(of: #"^ses_[A-Za-z0-9-]{1,60}\z"#, options: .regularExpression) != nil
    }
}

extension RequestService {
    func activeSessions() async throws -> [AccountSession] {
        struct ListResponse: Decodable { let sessions: [AccountSession] }
        let endpoint = Endpoint.get("v1/me/sessions", accessToken: try await token())
        let rows = try await owned(endpoint, as: ListResponse.self).sessions
        guard rows.count <= 50, rows.allSatisfy(\.validID),
              Set(rows.map(\.id)).count == rows.count, rows.filter(\.current).count <= 1 else {
            throw APIError.contractViolation(requestID: nil)
        }
        return rows
    }

    func revokeOtherSession(_ row: AccountSession) async throws {
        guard row.validID, !row.current else { throw APIError.contractViolation(requestID: nil) }
        let endpoint = Endpoint.delete("v1/me/sessions/\(row.id)", accessToken: try await token())
        try await client.sendExpectingNoContent(endpoint)
        guard await sessions.current()?.account.userId == userId else { throw APIError.signedOut() }
    }
}

struct PushPreferences: Codable, Equatable {
    var requestUpdates, providerMatches, scoutTasks: Bool
    let revision: Int
}

struct ListingPrivacy: Codable, Equatable {
    var profileVisible: Bool
    let revision: Int
}

struct InteractionBlock: Codable, Equatable {
    var blocked: Bool
    let revision: Int
}

struct SafetyReceipt: Decodable {
    let caseId, status: String
}

extension RequestService {
    static var safetyEnabled: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["PLUG_ACCOUNT_SAFETY_ENABLED"] != "NO"
        #else
        return true
        #endif
    }

    /// False only when the server answers 404: safety is off there, or nobody can be reported here.
    func offersSafety(_ reference: String) async -> Bool {
        do { _ = try await block(reference) } catch let error as APIError where error.code == "not_found" { return false } catch {}
        return true
    }

    private func setting<T: Codable>(_ resource: String, change: T?, key: String?) async throws -> T {
        let path = "v1/me/" + resource
        var endpoint = Endpoint.get(path, accessToken: try await token())
        if let change, let key {
            endpoint = Endpoint(method: "PUT", path: path, body: try PlugJSON.encoder.encode(change),
                                accessToken: endpoint.accessToken, idempotencyKey: key)
        }
        return try await owned(endpoint, as: T.self)
    }

    func notifications(_ change: PushPreferences? = nil, key: String? = nil) async throws -> PushPreferences {
        try await setting("notifications", change: change, key: key)
    }

    func privacy(_ change: ListingPrivacy? = nil, key: String? = nil) async throws -> ListingPrivacy {
        try await setting("privacy", change: change, key: key)
    }

    func block(_ reference: String, change: InteractionBlock? = nil, key: String? = nil) async throws -> InteractionBlock {
        guard reference.range(of: #"^(off|mat)_[A-Za-z0-9-]{1,60}\z"#, options: .regularExpression) != nil else {
            throw APIError.contractViolation(requestID: nil)
        }
        return try await setting("blocks/" + reference, change: change, key: key)
    }

    func report(_ reference: String, category: String, detail: String?, key: String) async throws -> SafetyReceipt {
        struct Report: Encodable {
            let subject = "interaction"
            let referenceId, category: String
            let detail: String?
        }
        let report = Report(referenceId: reference, category: category, detail: detail)
        var endpoint = try Endpoint.post("v1/reports", body: report, accessToken: await token())
        endpoint.idempotencyKey = key
        return try await owned(endpoint, as: SafetyReceipt.self)
    }

    func deleteAccount() async throws {
        let endpoint = Endpoint.delete("v1/me", accessToken: try await token())
        try await client.sendExpectingNoContent(endpoint)
        guard await sessions.current()?.account.userId == userId else { throw APIError.signedOut() }
    }

    func bookingMessages(_ id: String) async throws -> [BookingMessage] {
        var endpoint = Endpoint.get(try path(id) + "/messages", accessToken: try await token())
        // 100 messages of 500 four-byte characters, with their JSON.
        endpoint.maximumResponseBytes = 262_144
        return try await owned(endpoint, as: BookingMessageList.self).messages
    }

    func sendBookingMessage(_ id: String, kind: BookingMessage.Kind, body: String, key: String) async throws -> BookingMessage {
        var endpoint = try Endpoint.post(try path(id) + "/messages",
                                         body: BookingMessageCreate(kind: kind, body: body),
                                         accessToken: await token())
        endpoint.idempotencyKey = key
        return try await owned(endpoint, as: BookingMessage.self)
    }
}
