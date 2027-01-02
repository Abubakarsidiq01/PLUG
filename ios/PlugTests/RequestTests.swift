import CoreLocation
import Combine
import XCTest
@testable import Plug

@MainActor
final class RequestTests: XCTestCase {
    private let location = RequestLocation(latitude: 32.528, longitude: -92.714, precision: .coarse)

    override func tearDown() { TestTransport.handler = nil; super.tearDown() }

    func testHomeMapReceivesOnlyARoundedCentre() {
        let center = PlugMapHero.center(of: RequestLocation(latitude: 32.52849, longitude: -92.71451, precision: .coarse))
        XCTAssertEqual(center.latitude, 32.53, accuracy: 0.000_001)
        XCTAssertEqual(center.longitude, -92.71, accuracy: 0.000_001)
    }

    func testStreetSkyBands() {
        XCTAssertEqual([4, 5, 9, 10, 16, 17].map(PlugStreetScene.sky(hour:)),
                       [PlugTokens.Scene.skyEvening, PlugTokens.Scene.skyMorning, PlugTokens.Scene.skyMorning,
                        PlugTokens.Scene.skyDay, PlugTokens.Scene.skyDay, PlugTokens.Scene.skyEvening])
    }

    func testSessionListAndRemoteSignOut() async throws {
        let service = try await liveService()
        let row = #"{"session_id":"ses_remote","created_at":"2026-12-01T00:00:00Z","last_used_at":"2026-12-02T00:00:00Z","expires_at":"2026-12-31T00:00:00Z","current":false}"#
        let here = row.replacingOccurrences(of: "ses_remote", with: "ses_here").replacingOccurrences(of: "false", with: "true")
        TestTransport.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pat_test")
            let url = try XCTUnwrap(request.url)
            if request.httpMethod == "GET" {
                XCTAssertEqual(url.path, "/v1/me/sessions")
                return (try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"])), Data(#"{"sessions":[\#(here),\#(row)]}"#.utf8))
            }
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(url.path, "/v1/me/sessions/ses_remote")
            return (try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)), Data())
        }
        let list = try await service.activeSessions()
        XCTAssertEqual(list.map(\.current), [true, false])
        try await service.revokeOtherSession(try XCTUnwrap(list.last))
        TestTransport.handler = { _ in XCTFail("Invalid target must not reach the server"); throw CancellationError() }
        let invalid = try PlugJSON.decoder.decode(AccountSession.self,
            from: Data(row.replacingOccurrences(of: "ses_remote", with: "ses_../invalid").utf8))
        for target in [try XCTUnwrap(list.first), invalid] {
            do {
                try await service.revokeOtherSession(target)
                XCTFail("Unexpected sign-out")
            } catch is APIError {}
        }
    }

    func testTopicBelongsToQuestionNotVenue() throws {
        let gym = LivePlace(placeId: "plc_gym", name: "Campus Gym")
        let park = LivePlace(placeId: "plc_park", name: "City Park")
        let cases: [(String, LiveTopic?)] = [
            ("Campus Gym", nil), ("Is Campus Gym open?", .open), ("Parking spots at Campus Gym", .parking),
            ("Any open parking spots at Campus Gym?", .parking),
            ("When is Campus Gym quiet?", .busy), ("Line at Campus Gym", .line),
            ("Crowds and parking at Campus Gym", nil), ("Is City Park crowded?", .busy)
        ]
        for (query, expected) in cases {
            let match = try XCTUnwrap(LiveSelection.matches(query, in: [gym, park]).first)
            XCTAssertEqual(match.topic, expected, query)
        }
    }

    func testAlertConditionsRequireCurrentMatchingHumanEvidence() throws {
        let now = Date()
        func report(_ text: String, _ label: ServiceOffer.TruthLabel = .recent) -> PlaceAnswer {
            PlaceAnswer(value: text, summary: "", truthLabel: label, sources: [.init(initials: "AA", answeredAt: now)],
                        expiresAt: now.addingTimeInterval(30))
        }
        for topic in LiveTopic.allCases {
            for goal in WatchGoal.choices(for: topic) {
                let answer = report(topic.options.first { $0.0 == goal.option }?.1 ?? "Limited")
                XCTAssertTrue(goal.matches(answer, at: now))
                XCTAssertFalse(goal.matches(answer, at: now.addingTimeInterval(31)))
                XCTAssertFalse(goal.matches(report(answer.value, .estimated), at: now))
                XCTAssertFalse(goal.matches(nil, at: now))
            }
        }
        let goals = WatchGoal.choices(for: .line)
        XCTAssertTrue(goals[2].matches(report("1–5 min"), at: now))
        XCTAssertFalse(goals[1].matches(report("6–10 min"), at: now))
        XCTAssertFalse(goals[5].matches(report("No wait"), at: now))
        let available = WatchGoal.choices(for: .parking)[0]
        XCTAssertFalse(available.matches(report("Quiet"), at: now))
        XCTAssertFalse(available.matches(report("Full"), at: now))
        XCTAssertTrue(available.matches(report("Easy"), at: now))
    }

    func testHourlyTrendsRejectWrongTopicDuplicateAndInvalidHours() throws {
        func decode(_ json: String) throws -> [Int: Int] {
            try PlugJSON.decoder.decode(PlaceTrends.self, from: Data(json.utf8)).levels(for: .line)
        }
        XCTAssertEqual(try decode(#"{"hours":[{"hour_utc":11,"option":"1-5"}]}"#), [11: 1])
        XCTAssertThrowsError(try decode(#"{"hours":[{"hour_utc":11,"option":"quiet"}]}"#))
        XCTAssertThrowsError(try decode(#"{"hours":[{"hour_utc":24,"option":"none"}]}"#))
        XCTAssertThrowsError(try decode(#"{"hours":[{"hour_utc":1,"option":"none"},{"hour_utc":1,"option":"31+"}]}"#))
    }

    func testFeaturedReportsBoundConcurrencyAndKeepIndependentResults() async {
        let places = (1...4).map { LivePlace(placeId: "plc_\($0)", name: "Gym \($0)") }
        var active = 0
        var peak = 0
        var succeeded = Set<String>()
        var failed = Set<String>()
        await FeaturedReports.load(places) { place in
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(150))
            if place.placeId == "plc_2" { throw URLError(.timedOut) }
            return NowResult(status: .unknown, answer: nil, webAnswer: nil)
        } receive: { id, report in
            if report == nil { failed.insert(id) } else { succeeded.insert(id) }
        }
        XCTAssertEqual(peak, 3)
        XCTAssertEqual(succeeded, ["plc_1", "plc_3"])
        XCTAssertEqual(failed, ["plc_2"])
    }

    func testFeaturedReportsDiscardCanceledResultsAndSkipHiddenRows() async {
        await FeaturedReports.load([]) { _ in
            XCTFail("No visible place")
            throw URLError(.cancelled)
        } receive: { _, _ in XCTFail("Unexpected report") }
        let started = expectation(description: "Report started")
        let task = Task {
            await FeaturedReports.load([LivePlace(placeId: "plc_A", name: "Market")]) { _ in
                started.fulfill()
                try? await Task.sleep(for: .seconds(5))
                return NowResult(status: .unknown, answer: nil, webAnswer: nil)
            } receive: { _, _ in XCTFail("Canceled report was published") }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await task.value
    }

    func testPlaceArtworkUsesCategoriesWithoutClaimingABranch() {
        XCTAssertEqual(PlaceKind.resolve("Campus gym"), .gym)
        XCTAssertEqual(PlaceKind.resolve("Planet Fitness").topic, .busy)
        XCTAssertEqual(PlaceKind.resolve("Market Square").topic, .line)
        XCTAssertEqual(PlaceKind.resolve("University dining hall"), .restaurant)
        XCTAssertEqual(PlaceKind.resolve("Market Street", category: "Gym"), .gym)
        XCTAssertEqual(PlaceKind.resolve("Post office"), .post)
        XCTAssertEqual(PlaceKind.resolve("Somewhere"), .place)
        XCTAssertEqual(PlaceKind.resolve("Walmart Supercenter"), .market)
        XCTAssertEqual(PlaceKind.resolve("Parish Café"), .cafe)
        XCTAssertEqual(PlaceKind.resolve("Uber office"), .office)
        XCTAssertEqual(PlaceKind.resolve("Marketing office"), .office)
    }

    func testLiveDirectoryRejectsAmbiguousBranchesAndInvalidReferences() {
        let first = LivePlace(placeId: "plc_first", name: "Market on Main")
        let second = LivePlace(placeId: "plc_second", name: "Market on Oak")
        XCTAssertTrue(LivePlace.validList([first, second], limit: 50))
        XCTAssertFalse(LivePlace.validList([first, second], limit: 1))
        for invalid in [
            LivePlace(placeId: first.placeId, name: second.name),
            LivePlace(placeId: second.placeId, name: " MARKET ON MAIN "),
            LivePlace(placeId: "plc_../", name: "Market"),
            LivePlace(placeId: second.placeId, name: " "),
            LivePlace(placeId: second.placeId, name: String(repeating: "a", count: 121))
        ] {
            XCTAssertFalse(LivePlace.validList([first, invalid], limit: 50))
            XCTAssertFalse(LiveContext(topic: .busy, places: [first, invalid]).isValid)
        }
    }

    func testNowEvidenceAndExplicitWebFlag() throws {
        func read(_ json: String) throws -> NowResult {
            try PlugJSON.decoder.decode(NowResult.self, from: Data(json.utf8)).validated()
        }
        let human = #"{"status":"answered","web_answer":null,"answer":{"value":"6–10 min","summary":"Two people reported a wait of 6 to 10 minutes.","truth_label":"confirmed","expires_at":"2026-12-13T12:03:30Z","sources":[{"initials":"AB","answered_at":"2026-12-13T12:01:00Z"},{"initials":"CD","answered_at":"2026-12-13T12:01:30Z"}]}}"#
        let web = #"{"status":"unknown","answer":null,"web_answer":{"headline":"Usually quiet","summary":"The published pattern describes quieter mornings.","source_name":"Demo market guide","retrieved_at":"2026-12-13T12:00:00Z","verified":false,"truth_label":"not_verified"}}"#
        let result = try read(human)
        let expiry = try XCTUnwrap(result.answer?.expiresAt)
        XCTAssertEqual(result.currentAnswer(at: expiry.addingTimeInterval(-1))?.value, "6–10 min")
        XCTAssertNil(result.currentAnswer(at: expiry))
        XCTAssertNil(result.currentAnswer(at: expiry.addingTimeInterval(-121)))
        XCTAssertEqual(try read(web).webAnswer?.verified, false)
        XCTAssertThrowsError(try read(web.replacingOccurrences(of: "false", with: "true")))
        XCTAssertThrowsError(try read(web.replacingOccurrences(of: #""verified":false,"#, with: "")))
        XCTAssertThrowsError(try read(human.replacingOccurrences(of: "confirmed", with: "not_verified")))
    }

    func testEverySharedRequestFixtureDecodesAndSatisfiesStateInvariants() throws {
        var checked = 0
        for folder in ["requests.create", "requests.get", "requests.clarify", "requests.cancel", "requests.offers"] {
            let directory = try XCTUnwrap(Bundle(for: Self.self).resourceURL?.appendingPathComponent(folder))
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
                let data = try Data(contentsOf: url)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                if json["error"] != nil { continue }
                if folder == "requests.offers" {
                    let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: data)
                    _ = try offers.validated(for: offers.requestId)
                } else {
                    _ = try PlugJSON.decoder.decode(ServiceRequest.self, from: data).validated()
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 26)
    }

    func testEveryAskAndProviderFixtureDecodesAndValidates() throws {
        var checked = 0
        for folder in ["asks.create", "asks.get", "asks.clarify", "providers.propose", "providers.skills", "providers.me"] {
            let directory = try XCTUnwrap(Bundle(for: Self.self).resourceURL?.appendingPathComponent(folder))
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
                let data = try Data(contentsOf: url)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                if json["error"] != nil { continue }
                switch folder {
                case "providers.propose": _ = try PlugJSON.decoder.decode(SkillProposal.self, from: data)
                case "providers.skills", "providers.me":
                    let profile = try PlugJSON.decoder.decode(ProviderProfile.self, from: data)
                    XCTAssertTrue(profile.score.isValid)
                default: _ = try PlugJSON.decoder.decode(AskResult.self, from: data).validated()
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 9)
    }

    func testExistingLiveEvidenceNeedsOneUnambiguousApprovedPlace() throws {
        var json = try object("asks.get", "answered")
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        let name = try XCTUnwrap(place["place_name"] as? String)
        let branch = ["place_id": "plc_demo", "name": name]
        func decode(_ matches: [[String: String]]) throws -> AskResult {
            place["live_context"] = ["topic": "line", "places": matches]
            place["progress"] = ["answered": 0, "notified": 0, "opened": 0]
            json["place_question"] = place
            return try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json)).validated()
        }
        XCTAssertEqual(try decode([branch]).placeQuestion?.answer?.sources.count, 3)
        XCTAssertThrowsError(try decode([]))
        XCTAssertThrowsError(try decode([branch, branch]))
        XCTAssertThrowsError(try decode([["place_id": "plc_other", "name": "Other"]]))
        XCTAssertThrowsError(try decode([["place_id": "../bad", "name": name]]))
    }

    func testPlaceAnswerExpiresAtTheServerDeadline() throws {
        let result = try PlugJSON.decoder.decode(AskResult.self, from: fixture("asks.get", "answered")).validated()
        let place = try XCTUnwrap(result.placeQuestion)
        let deadline = try XCTUnwrap(place.answer?.expiresAt)
        XCTAssertEqual(place.currentAnswer(at: deadline.addingTimeInterval(-1))?.truthLabel, .confirmed)
        XCTAssertNil(place.currentAnswer(at: deadline))
        XCTAssertNil(place.currentAnswer(at: deadline.addingTimeInterval(1)))
    }

    func testOnlySupportedHumanReportsCanBeShown() throws {
        var json = try object("asks.get", "answered")
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        let original = try XCTUnwrap(place["answer"] as? [String: Any])
        for (key, invalid) in [("truth_label", "not_verified" as Any), ("truth_label", "unknown"), ("sources", [] as [Any])] {
            var answer = original
            answer[key] = invalid
            place["answer"] = answer
            json["place_question"] = place
            let result = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertThrowsError(try result.validated())
        }
    }

    func testWebReportHasAClosedDisplayWindowAndRequiresFalse() throws {
        let fetched = Date(timeIntervalSince1970: 1797150000)
        for flag: Bool? in [nil, true, false] {
            let web = WebAnswer(headline: "Garage", summary: "Published guide", sourceName: "Guide",
                                retrievedAt: fetched, verified: flag, truthLabel: .notVerified)
            XCTAssertFalse(web.canDisplay(at: fetched.addingTimeInterval(-1)))
            XCTAssertEqual(web.canDisplay(at: fetched), flag == false)
            XCTAssertEqual(web.canDisplay(at: fetched.addingTimeInterval(86399)), flag == false)
            XCTAssertFalse(web.canDisplay(at: fetched.addingTimeInterval(86400)))
        }
    }

    func testWebAnswerCannotBePromotedAboveNotVerified() throws {
        var json = try object("asks.create", "place-question")
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        place["web_answer"] = ["headline": "Usually busy", "summary": "Pattern", "source_name": "Example",
                               "retrieved_at": "2026-05-01T12:00:00Z", "truth_label": "confirmed"]
        json["place_question"] = place
        let result = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try result.validated())
    }

    func testWebVerificationFlagAndSourceCannotOverrideUnknown() throws {
        var json = try object("asks.create", "place-question")
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        for (verified, source, status) in [(true, "Guide", "unknown"), (false, " ", "unknown"),
                                           (false, "Guide", "asking"), (false, "Guide", "unknown")] {
            place["status"] = status
            place["web_answer"] = ["headline": "Quiet", "summary": "Pattern", "source_name": source,
                                   "verified": verified, "retrieved_at": "2026-05-01T12:00:00Z", "truth_label": "not_verified"]
            json["place_question"] = place
            let result = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
            if !verified && source == "Guide" && status == "unknown" {
                XCTAssertNoThrow(try result.validated())
            } else {
                XCTAssertThrowsError(try result.validated())
            }
        }
    }

    func testDeviceFixGoesStaleAfterTenMinutesButATypedAddressDoesNot() {
        let now = Date()
        XCTAssertFalse(RequestLocationModel.isStale(fixedAt: nil, now: now))
        XCTAssertFalse(RequestLocationModel.isStale(fixedAt: now.addingTimeInterval(-9 * 60), now: now))
        XCTAssertTrue(RequestLocationModel.isStale(fixedAt: now.addingTimeInterval(-11 * 60), now: now))
        XCTAssertFalse(RequestLocationModel().isStale())
    }

    func testLeavingDuringALocationRequestEndsIt() {
        let manager = NoFixLocationManager()
        let location = RequestLocationModel(manager: manager)
        location.useDeviceLocation()
        XCTAssertTrue(location.isWorking)
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        location.pauseFollowing()
        XCTAssertFalse(location.isWorking)
        XCTAssertNotNil(location.errorMessage)
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(manager.distanceFilter, 500)
    }

    func testKnowBeforeQuestionsAreExactAndStayWithinTheAskLimit() throws {
        let place = KnowBefore.placeName("H-E-B", street: "South Congress Avenue")
        XCTAssertEqual(place, "H-E-B on South Congress Avenue")
        XCTAssertEqual(KnowBefore.placeName("Main Street Cafe", street: "Main Street"), "Main Street Cafe")
        XCTAssertEqual(KnowBefore.question(.line, place: place), "How long is the line at H-E-B on South Congress Avenue right now?")
        XCTAssertEqual(KnowBefore.question(.busy, place: " Walmart "), "How busy is Walmart right now?")
        XCTAssertEqual(KnowBefore.question(.open, place: "the DMV"), "Is it open right now at the DMV?")
        XCTAssertEqual(KnowBefore.question(.parking, place: "Zilker Park"), "Is parking easy at Zilker Park right now?")
        XCTAssertEqual(KnowBefore.question(.other, place: "Jo's", other: "Is there seating outside?"), "At Jo's: Is there seating outside?")
        XCTAssertNil(KnowBefore.question(.other, place: "Jo's", other: "  "))
        XCTAssertNil(KnowBefore.question(.busy, place: "  "))
        // The longest place and free text together still pass the composer's own check.
        let longest = try XCTUnwrap(KnowBefore.question(.other, place: String(repeating: "p", count: 400),
                                                        other: String(repeating: "q", count: 900)))
        let model = RequestModel(service: StubRequests())
        model.text = longest
        XCTAssertNil(model.textError)
        for topic in KnowBefore.Topic.allCases where topic != .other {
            model.text = try XCTUnwrap(KnowBefore.question(topic, place: String(repeating: "p", count: 400)))
            XCTAssertNil(model.textError)
        }
        // A family emoji is one character but five unicode scalars; the limits count scalars like the send check.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        XCTAssertEqual(family.count, 1)
        XCTAssertEqual(family.unicodeScalars.count, 5)
        XCTAssertEqual(KnowBefore.limited(family + family, to: 5), family)
        XCTAssertEqual(KnowBefore.limited(String(repeating: family, count: 200), to: 500).unicodeScalars.count, 500)
        let emoji = try XCTUnwrap(KnowBefore.question(.other, place: String(repeating: family, count: 400),
                                                      other: String(repeating: family, count: 400)))
        // Only the length is checked: the send check rejects the joiner (U+200D) as a control character.
        XCTAssertLessThanOrEqual(emoji.unicodeScalars.count, 500)
    }

    func testNearbyPlacesDropAnythingFartherThanTenKilometres() {
        func place(_ name: String, _ metres: Double?) -> NearbyPlace {
            NearbyPlace(name: name, label: name, category: nil, street: nil, metres: metres)
        }
        let kept = PlaceSearch.nearbyOnly([place("near", 400), place("edge", 10_000), place("far", 10_001),
                                           place("other city", 1_200_000), place("no distance", nil)])
        XCTAssertEqual(kept.map(\.name), ["near", "edge"])
        XCTAssertEqual(PlaceSearch.maxMetres, 10_000)
    }

    func testPlaceSearchSendsOnlyARoundedCentre() {
        let centre = PlaceSearch.searchCentre(RequestLocation(latitude: 32.5284912, longitude: -92.7148234, precision: .coarse))
        XCTAssertEqual(centre.latitude, 32.528, accuracy: 1e-9)
        XCTAssertEqual(centre.longitude, -92.715, accuracy: 1e-9)
    }

    func testAskingPlaceQuestionPollsWithoutInventingAnswers() async throws {
        let service = StubRequests()
        var json = try object("asks.create", "place-question")
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        place["status"] = "asking"
        place["answer"] = NSNull()
        json["place_question"] = place
        let asking = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
        service.onAsk = { _, _ in asking }
        var interval: Int?
        let model = RequestModel(service: service, sleep: { value in interval = value; throw CancellationError() })
        model.text = "How long is the line at Walmart right now?"
        await model.submit(location: location)
        while interval == nil { await Task.yield() }
        XCTAssertEqual(interval, RequestModel.placePollSeconds)
        XCTAssertNil(model.request)
        XCTAssertNil(model.placeQuestion?.answer)
        model.setActive(false)
    }

    func testActivePlaceAskSurvivesBackAndCannotBeReplaced() async throws {
        let service = StubRequests()
        var json = try object("asks.create", "place-question")
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        place["status"] = "asking"
        place["answer"] = NSNull()
        json["place_question"] = place
        let result = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
        var submissions = 0
        service.onAsk = { _, _ in submissions += 1; return result }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Is the DMV busy?"
        await model.submit(location: location)
        XCTAssertTrue(model.hasActiveAsk)
        model.leaveBookingForNewRequest()
        model.startAgain()
        XCTAssertEqual(model.askId, result.askId)
        model.text = "A different ask"
        await model.submit(location: location)
        XCTAssertEqual(submissions, 1)
        await model.refresh() // Offline place reads must label the saved snapshot.
        XCTAssertTrue(model.isCached)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.placeQuestion, result.placeQuestion)
    }

    func testPlacesQuestionIsNeverDroppedByAnEarlierAsk() async throws {
        for status in ["asking", "unknown"] {
            let service = StubRequests()
            var json = try object("asks.create", "place-question")
            var place = try XCTUnwrap(json["place_question"] as? [String: Any])
            place["status"] = status
            place["answer"] = NSNull()
            json["place_question"] = place
            let result = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
            var sent: [String] = []
            service.onAsk = { body, _ in sent.append(body.text); return result }
            let model = RequestModel(service: service)
            model.setActive(false)
            model.text = "Is the DMV busy?"
            await model.submit(location: location)
            XCTAssertEqual(model.hasActiveAsk, status == "asking")

            model.sendFromPlaces("How long is the line?")
            if status == "asking" {
                // Refused up front: the Places page keeps the question and says why.
                XCTAssertTrue(model.isBusy)
                XCTAssertFalse(model.pendingSubmit)
                XCTAssertEqual(model.text, "Is the DMV busy?")
            } else {
                // Nothing is left for the Home tab to refresh, so the send is not dropped.
                XCTAssertTrue(model.pendingSubmit)
                XCTAssertFalse(model.hasAsk)
                await model.submit(location: location)
                XCTAssertEqual(sent, ["Is the DMV busy?", "How long is the line?"])
            }
        }
    }

    func testPlacesHoldNamesABookingApartFromARunningAsk() async throws {
        XCTAssertNil(RequestModel(service: StubRequests()).placesHold)
        for (state, hold) in [("success", "Your ask is running. You can send this when it ends."),
                              ("reservation-pending", "Waiting for confirmation. Start another request from Activity."),
                              ("confirmed", "Booking confirmed. Start another request from Activity.")] {
            let service = StubRequests()
            let request = try resource("requests.get", state)
            let offers = try offerList()
            service.onCreate = { _, _ in request }
            service.onOffers = { _ in offers }
            let model = RequestModel(service: service)
            model.setActive(false)
            model.text = "Barber"
            await model.submit(location: location)
            XCTAssertEqual(model.placesHold, hold, state)
        }
    }

    func testAskAgainFillsAnEmptyBoxAndNeverADraftOrARunningAsk() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        service.onCreate = { _, _ in submitted }
        let model = RequestModel(service: service)
        model.askAgain("Fix my sink")
        XCTAssertEqual(model.text, "Fix my sink")
        XCTAssertFalse(model.pendingSubmit)
        XCTAssertFalse(model.hasAsk)
        model.askAgain("Walk my dog")
        XCTAssertEqual(model.text, "Fix my sink")
        XCTAssertNil(model.notice)
        await model.submit(location: location)
        XCTAssertTrue(model.hasActiveAsk)
        model.askAgain("Walk my dog")
        XCTAssertEqual(model.notice, "Your ask is running. You can ask again when it ends.")
        XCTAssertTrue(model.hasActiveAsk)
    }

    func testPlacesResendAfterLostResponseKeepsItsKey() async {
        let service = StubRequests()
        var keys: [String] = []
        service.onAsk = { _, key in keys.append(key); throw URLError(.networkConnectionLost) }
        let model = RequestModel(service: service)
        for question in ["How long is the line?", "How long is the line?", "Is it open right now?"] {
            model.sendFromPlaces(question)
            XCTAssertTrue(model.pendingSubmit)
            XCTAssertEqual(model.text, question)
            await model.submit(location: location)
        }
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(keys[0], keys[1], "The server may hold the first ask, so a resend must replay it")
        XCTAssertNotEqual(keys[1], keys[2])
    }

    func testMalformedPlaceProgressCannotBecomeVisible() throws {
        for counts in [["notified": 2, "opened": -1, "answered": 0],
                       ["notified": 2, "opened": 1, "answered": -1],
                       ["notified": 2, "opened": 1, "answered": 3]] {
            var json = try object("asks.create", "place-question")
            var place = try XCTUnwrap(json["place_question"] as? [String: Any])
            place["progress"] = counts
            json["place_question"] = place
            let result = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertThrowsError(try result.validated())
        }
    }

    func testAskServicePostsToAsksWithIdempotencyHeader() async throws {
        let data = try fixture("asks.create", "service-request")
        TestTransport.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/asks")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "ask-key")
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 201,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        let result = try await service.ask(AskBody(text: "Barber", location: location), key: "ask-key")
        XCTAssertEqual(result.askType, .serviceRequest)
    }

    func testMissingProviderProfileIsNotAnError() async throws {
        let data = try fixture("providers.me", "not-a-provider")
        TestTransport.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/providers/me")
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 404,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        let profile = try await service.providerProfile()
        XCTAssertNil(profile)
    }

    func testMalformedServerProgressAndNextActionFailClosed() throws {
        var json = try object("requests.get", "submitted")
        json["progress"] = ["contacted": 1, "replied": 2, "offers_ready": 1]
        XCTAssertThrowsError(try decode(json).validated())
        json = try object("requests.get", "submitted")
        json["next_action"] = "choose_offer"
        XCTAssertThrowsError(try decode(json).validated())
        json["next_action"] = "future_action"
        XCTAssertThrowsError(try decode(json))
    }

    func testSeedCannotBePromotedToConfirmed() throws {
        var json = try object("requests.offers", "success")
        var offers = try XCTUnwrap(json["offers"] as? [[String: Any]])
        offers[0]["truth_label"] = "confirmed"
        json["offers"] = offers
        let decoded = try PlugJSON.decoder.decode(ServiceOfferList.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try decoded.validated(for: decoded.requestId))
    }

    func testOnlyDraftErrorsClearWhenEditing() async throws {
        let service = StubRequests()
        let model = RequestModel(service: service)
        let rejection = APIError(status: 422, body: try fixture("asks.create", "restricted-intent"), requestID: nil)
        service.onAsk = { _, _ in throw rejection }
        model.text = "Restricted draft"
        await model.submit(location: location)
        XCTAssertEqual(model.errorMessage, "PLUG cannot help with this request. Nobody was contacted.")
        model.text = ""
        XCTAssertNil(model.errorMessage)
        model.text = "New draft"
        service.onAsk = { _, _ in throw URLError(.networkConnectionLost) }
        await model.submit(location: location)
        let uncertain = try XCTUnwrap(model.errorMessage)
        model.text = "Different wording"
        XCTAssertEqual(model.errorMessage, uncertain)

        service.onAsk = { _, _ in throw APIError(status: 401, body: Data(), requestID: nil) }
        await model.submit(location: location)
        model.text = ""
        XCTAssertEqual(model.errorMessage, "Your session ended. Sign in again to continue.")
    }

    func testLateRejectionCannotAttachToNewDraft() async throws {
        let service = StubRequests()
        let model = RequestModel(service: service)
        let rejection = APIError(status: 422, body: try fixture("asks.create", "restricted-intent"), requestID: nil)
        service.onAsk = { [weak model] _, _ in
            model?.text = "How long is the line?"
            throw rejection
        }
        model.text = "Rejected draft"
        await model.submit(location: location)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(model.text, "How long is the line?")
    }

    func testLateRejectionIgnoredEvenIfTextReverted() async throws {
        let service = StubRequests()
        let model = RequestModel(service: service)
        let rejection = APIError(status: 422, body: try fixture("asks.create", "restricted-intent"), requestID: nil)
        let wasCached = model.isCached
        service.onAsk = { [weak model] _, _ in
            model?.text = "Something else"
            model?.text = "Rejected draft"
            throw rejection
        }
        model.text = "Rejected draft"
        await model.submit(location: location)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.isCached, wasCached)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(model.text, "Rejected draft")
    }

    func testRateLimitExpiresAndKeepsTheSameRetryKey() async throws {
        let service = StubRequests()
        let limited = APIError(status: 429, body: try fixture("asks.create", "rate-limited"), requestID: nil)
        let submitted = try resource("requests.get", "submitted")
        var keys: [String] = []
        service.onCreate = { _, key in
            keys.append(key)
            if keys.count == 1 { throw limited }
            return submitted
        }
        let start = Date()
        var now = start
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        let model = RequestModel(service: service, now: { now }, sleep: { seconds in
            XCTAssertEqual(seconds, 30)
            for await _ in ticks { break }
        })
        model.setActive(false)
        let expired = expectation(description: "Deadline clears automatically")
        let observer = model.$retryAfter.dropFirst().filter { $0 == nil }.first().sink { _ in expired.fulfill() }
        model.text = "Barber"
        await model.submit(location: location)
        XCTAssertFalse(model.canRetry)
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(30))
        model.text = "Another draft"
        XCTAssertEqual(model.errorMessage, "PLUG couldn't take this right now. Nothing was sent. Try again later.")
        model.text = "Barber"
        await model.submit(location: location)
        XCTAssertEqual(keys.count, 1)
        now = start.addingTimeInterval(30)
        clock.yield(())
        clock.finish()
        await fulfillment(of: [expired], timeout: 2)
        observer.cancel()
        XCTAssertTrue(model.canRetry)
        XCTAssertNil(model.errorMessage)
        await model.submit(location: location)
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.first, keys.last)
    }

    func testRetryAfterLostCreateResponseReusesIdenticalBodyAndKey() async throws {
        let service = StubRequests()
        var bodies: [CreateServiceRequest] = []
        var keys: [String] = []
        let result = try resource("requests.create", "success")
        service.onCreate = { body, key in
            bodies.append(body); keys.append(key)
            if keys.count == 1 { throw URLError(.networkConnectionLost) }
            return result
        }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber under $35"
        await model.submit(location: location)
        XCTAssertNil(model.request)
        XCTAssertEqual(model.text, "Barber under $35")
        XCTAssertNotNil(model.errorMessage)
        await model.submit(location: location)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0], bodies[1])
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertEqual(model.request?.requestId, result.requestId)
    }

    func testChangedInputGetsNewIdempotencyKey() async throws {
        let service = StubRequests()
        var keys: [String] = []
        service.onCreate = { _, key in keys.append(key); throw URLError(.notConnectedToInternet) }
        let model = RequestModel(service: service)
        model.text = "Barber"
        await model.submit(location: location)
        model.text = "Beauty"
        await model.submit(location: location)
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func testSameWordsAfterStoppingCreateANewAsk() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        let canceled = try resource("requests.get", "canceled")
        var keys: [String] = []
        service.onCreate = { _, key in keys.append(key); return submitted }
        service.onCancel = { _ in canceled }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.cancel()
        XCTAssertFalse(model.hasActiveAsk)
        await model.submit(location: location)
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys.first, keys.last)
        XCTAssertTrue(model.hasActiveAsk)
    }

    func testBusinessDetailsRoundTripAndUnsafeLinksStayInert() throws {
        let business = BusinessProfile(name: "Studio B", about: "Cuts", links: [
            BusinessLink(label: "Website", url: "https://example.com/work")])
        let data = try PlugJSON.encoder.encode(business)
        XCTAssertEqual(try PlugJSON.decoder.decode(BusinessProfile.self, from: data), business)
        XCTAssertNil(BusinessLink(label: "Bad", url: "javascript:alert(1)").destination)
        XCTAssertNil(BusinessLink(label: "Bad", url: "https://user:secret@example.com").destination)
        XCTAssertNotNil(business.links?.first?.destination)
    }

    func testLatePollCannotUndoCancellation() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        let canceled = try resource("requests.get", "canceled")
        service.onCreate = { _, _ in submitted }
        service.onCancel = { _ in canceled }
        var continuation: CheckedContinuation<ServiceRequest, Error>?
        service.onGet = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        let refresh = Task { await model.refresh() }
        while continuation == nil { await Task.yield() }
        await model.cancel()
        continuation?.resume(returning: submitted)
        await refresh.value
        XCTAssertEqual(model.request?.status, .canceled)
        XCTAssertEqual(model.request?.nextAction, ServiceRequest.NextAction.none)
        XCTAssertFalse(model.isWorking)
    }

    func testCancellationFailureKeepsCanonicalState() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        service.onCreate = { _, _ in submitted }
        service.onCancel = { _ in throw URLError(.notConnectedToInternet) }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.cancel()
        XCTAssertEqual(model.request?.status, .submitted)
        XCTAssertTrue(model.isCached)
        XCTAssertNotNil(model.errorMessage)
    }

    func testOfflineRefreshRetainsOffersAndMarksSnapshotCached() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let offers = try offerList()
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        service.onGet = { _ in throw URLError(.notConnectedToInternet) }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.refresh()
        XCTAssertEqual(model.offers, offers.offers)
        XCTAssertTrue(model.isCached)
    }

    func testSessionRevocationClearsPrivateSnapshot() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        service.onCreate = { _, _ in submitted }
        service.onGet = { _ in throw APIError.signedOut() }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.refresh()
        XCTAssertNil(model.request)
        XCTAssertTrue(model.offers.isEmpty)
    }

    func testClarificationRetriesSameOptionWithSameKey() async throws {
        let service = StubRequests()
        let draft = try resource("requests.get", "draft")
        service.onCreate = { _, _ in draft }
        var keys: [String] = []
        service.onAnswer = { _, _, _, key in keys.append(key); throw URLError(.networkConnectionLost) }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Fresh cut and nails"
        await model.submit(location: location)
        await model.answer("barber")
        await model.answer("barber")
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.first, keys.last)
        XCTAssertEqual(model.request?.clarification, draft.clarification)
    }

    func testPollingUsesServerIntervalWithoutInventingProgress() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        service.onCreate = { _, _ in submitted }
        var interval: Int?
        let model = RequestModel(service: service, sleep: { value in interval = value; throw CancellationError() })
        model.text = "Barber"
        await model.submit(location: location)
        while interval == nil { await Task.yield() }
        XCTAssertEqual(interval, submitted.pollAfterSeconds)
        XCTAssertEqual(model.request?.progress, submitted.progress)
        model.setActive(false)
    }

    func testPollingStopsWhileHiddenAndRefreshesOnceOnResume() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        service.onCreate = { _, _ in submitted }
        var reads = 0
        service.onGet = { _ in reads += 1; return submitted }
        var sleeps = 0
        let model = RequestModel(service: service, sleep: { _ in
            sleeps += 1
            try await Task.sleep(for: .seconds(60))
        })
        model.text = "Barber"
        await model.submit(location: location)
        while sleeps == 0 { await Task.yield() }
        model.setActive(false)
        await Task.yield()
        XCTAssertTrue(model.isCached)
        XCTAssertEqual(reads, 0)
        model.setActive(true)
        await model.refresh()
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(model.isCached)
        model.setActive(false)
    }

    func testClientValidationStopsWhitespaceOversizeAndInvalidLocation() async {
        let service = StubRequests()
        service.onCreate = { _, _ in XCTFail("Invalid input must not reach transport"); throw CancellationError() }
        let model = RequestModel(service: service)
        model.text = " \n "
        await model.submit(location: location)
        XCTAssertNotNil(model.textError)
        model.text = String(repeating: "a", count: 501)
        await model.submit(location: location)
        XCTAssertNotNil(model.textError)
        model.text = "Barber"
        await model.submit(location: RequestLocation(latitude: .nan, longitude: 0, precision: .coarse))
        XCTAssertNotNil(model.errorMessage)
    }

    func testInvalidLocationErrorDoesNotClearWhenEditingText() async throws {
        let service = StubRequests()
        service.onAsk = { _, _ in XCTFail("Invalid location must not reach transport"); throw CancellationError() }
        let model = RequestModel(service: service)
        model.text = "Barber"
        await model.submit(location: RequestLocation(latitude: .nan, longitude: 0, precision: .coarse))
        let locationError = try XCTUnwrap(model.errorMessage)
        model.text = "Haircut"
        XCTAssertEqual(model.errorMessage, locationError)
    }

    func testRequestServiceSendsAuthenticationAndIdempotencyHeader() async throws {
        let data = try fixture("requests.create", "success")
        TestTransport.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/requests")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "stable-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pat_test")
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 201,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        _ = try await service.create(CreateServiceRequest(text: "Barber", location: location), key: "stable-key")
    }

    func testServiceRefusesDifferentAccountBeforeNetworkCall() async throws {
        let service = try await liveService(userId: "usr_someone-else")
        TestTransport.handler = { _ in XCTFail("Must not send another account's token"); throw CancellationError() }
        do {
            _ = try await service.create(CreateServiceRequest(text: "Barber", location: location), key: "key")
            XCTFail("Should reject changed account")
        } catch let error as APIError { XCTAssertEqual(error.code, "unauthenticated") }
    }

    func testOfferPayloadMayExceedIdentityResponseBoundButRemainsBounded() async throws {
        var json = try object("requests.offers", "success")
        let original = try XCTUnwrap((json["offers"] as? [[String: Any]])?.first)
        json["offers"] = (0..<20).map { index -> [String: Any] in
            var offer = original
            offer["offer_id"] = "off_\(index)"
            var place = (offer["place"] as? [String: Any]) ?? [:]
            place["address"] = String(repeating: "A", count: 200)
            place["name"] = String(repeating: "B", count: 120)
            offer["place"] = place
            offer["service_name"] = String(repeating: "C", count: 80)
            return offer
        }
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted])
        XCTAssertGreaterThan(data.count, 16_384)
        TestTransport.handler = { request in
            (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        let list = try await service.offers(try XCTUnwrap(json["request_id"] as? String))
        XCTAssertEqual(list.offers.count, 20)
    }

    // MARK: P3.S7 booking (contract 0.7.0 select and reservation)

    func testBookingAnnouncementsOnlyDescribeChangesToThePendingBooking() throws {
        let pending = try resource("requests.get", "reservation-pending").validated()
        let confirmed = try resource("requests.get", "confirmed").validated()
        let released = try resource("requests.get", "reservation-released").validated()
        let expired = try resource("requests.get", "not-confirmed").validated()
        XCTAssertNil(confirmed.bookingAnnouncement(after: nil))
        XCTAssertNil(pending.bookingAnnouncement(after: pending.reservation))
        XCTAssertNil(confirmed.bookingAnnouncement(after: confirmed.reservation))
        XCTAssertEqual(confirmed.bookingAnnouncement(after: pending.reservation), "Your provider confirmed the booking.")
        XCTAssertEqual(released.bookingAnnouncement(after: pending.reservation), "Nothing was booked. You can choose another offer.")
        XCTAssertEqual(expired.bookingAnnouncement(after: pending.reservation), "The provider didn’t confirm. Nothing was booked.")
    }

    func testReservationFixturesValidateAndMalformedReservationsFailClosed() throws {
        XCTAssertEqual(try resource("requests.get", "reservation-pending").validated().reservation?.status, .pending)
        XCTAssertTrue(try resource("requests.get", "reservation-released").validated().isRecovering)
        XCTAssertEqual(try resource("requests.get", "confirmed").validated().reservation?.bookingRef, "K7QM")
        XCTAssertEqual(try resource("requests.get", "not-confirmed").validated().reservation?.status, .timedOut)
        XCTAssertEqual(try resource("requests.select", "success").validated().nextAction, .awaitSupplierConfirmation)
        func mutated(_ name: String, _ change: (inout [String: Any]) -> Void) throws -> ServiceRequest {
            var json = try object("requests.get", name)
            var reservation = (json["reservation"] as? [String: Any]) ?? [:]
            change(&reservation)
            json["reservation"] = reservation
            return try decode(json)
        }
        let pendingReservation = try XCTUnwrap(object("requests.get", "reservation-pending")["reservation"] as? [String: Any])
        let bad: [ServiceRequest] = [
            try mutated("reservation-pending") { $0["status"] = "confirmed" },          // status pair, and no confirmed_at
            try mutated("reservation-pending") { $0["confirmed_at"] = "2026-10-01T20:03:41Z" },
            try mutated("reservation-pending") { $0["booking_ref"] = "K0OI" },
            try mutated("reservation-pending") { $0["confirm_by"] = "2026-10-01T19:00:00Z" },
            try mutated("reservation-released") { $0.removeValue(forKey: "ended_at") },
            try mutated("reservation-released") { $0["status"] = "pending"; $0.removeValue(forKey: "ended_at") },
            try mutated("confirmed") { $0["status"] = "pending"; $0.removeValue(forKey: "confirmed_at") },
            try mutated("not-confirmed") { $0["status"] = "pending"; $0.removeValue(forKey: "ended_at") },
            try mutated("submitted") { $0 = pendingReservation }
        ]
        for request in bad { XCTAssertThrowsError(try request.validated()) }
        var missing = try object("requests.get", "reservation-pending")
        missing.removeValue(forKey: "reservation")
        XCTAssertThrowsError(try decode(missing).validated())
    }

    func testSelectRetriesSameOfferWithSameKeyAndShowsPendingReservation() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let pending = try resource("requests.get", "reservation-pending")
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        var keys: [String] = []
        service.onSelect = { _, offerId, key in
            keys.append(key)
            XCTAssertEqual(offerId, offers.offers[0].offerId)
            if keys.count == 1 { throw URLError(.networkConnectionLost) }
            return pending
        }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.select(offers.offers[0])
        XCTAssertEqual(model.request?.status, .ranked)
        XCTAssertNotNil(model.errorMessage)
        await model.select(offers.offers[0])
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertEqual(model.request?.status, .userSelected)
        XCTAssertEqual(model.request?.reservation?.bookingRef, "K7QM")
        XCTAssertNotEqual(model.request?.status, .confirmed) // Only a provider event confirms.
    }

    func testSelectionConflictReloadsServerStateAndSeedOffersAreNeverSelected() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let seed = try offerList()
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        var served = seed
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in served }
        var selections = 0
        service.onSelect = { _, _, _ in
            selections += 1
            throw APIError(status: 409, body: try self.fixture("requests.select", "offer-unavailable"), requestID: nil)
        }
        var reloads = 0
        service.onGet = { _ in reloads += 1; return ranked }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.select(seed.offers[0])
        XCTAssertEqual(selections, 0)
        served = offers
        await model.refresh()
        reloads = 0
        await model.select(offers.offers[0])
        XCTAssertEqual(selections, 1)
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(model.request?.status, .ranked)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isWorking)
    }

    func testSelectStillInProgressKeepsTheKeySoARetryReplays() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        let pending = try resource("requests.select", "success")
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        service.onGet = { _ in ranked }
        let inProgress = Data(#"{"error":{"code":"conflict","message":"Still working.","request_id":"req_x","details":[{"field":"Idempotency-Key","code":"request_in_progress"}]}}"#.utf8)
        var keys: [String] = []
        service.onSelect = { _, _, key in
            keys.append(key)
            if keys.count == 1 { throw APIError(status: 409, body: inProgress, requestID: nil) }
            return pending
        }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        let chosen = try XCTUnwrap(offers.offers.first { $0.offerId == pending.reservation?.offerId })
        await model.select(chosen)
        XCTAssertEqual(model.errorMessage, "Your choice is still being sent. Wait, then try again.")
        await model.select(chosen)
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[0], keys[1], "A retry after request_in_progress replays the same choice")
        XCTAssertEqual(model.request?.status, .userSelected)
    }

    func testSelectNotFoundMeansBookingIsOffAndNothingChanges() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        service.onSelect = { _, _, _ in throw APIError(status: 404, body: Data(), requestID: nil) }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.select(offers.offers[1])
        XCTAssertTrue(model.bookingUnavailable)
        XCTAssertEqual(model.request, ranked)
        XCTAssertNil(model.errorMessage)

        let canceled = try resource("requests.get", "canceled")
        service.onCancel = { _ in canceled }
        await model.cancel()
        model.startAgain()
        XCTAssertFalse(model.bookingUnavailable)
        XCTAssertTrue(model.text.isEmpty)
        let pending = try resource("requests.get", "reservation-pending")
        service.onSelect = { _, _, _ in pending }
        model.text = "Another haircut"
        await model.submit(location: location)
        await model.select(offers.offers[0])
        XCTAssertEqual(model.request?.status, .userSelected)
    }

    func testRecoveredBookingPreservesTermsUntilAccountAccessEnds() async throws {
        let service = StubRequests()
        let pending = try resource("requests.get", "reservation-pending")
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        let chosen = try XCTUnwrap(offers.offers.first { $0.offerId == pending.reservation?.offerId })
        let model = RequestModel(service: service, booking: CustomerBooking(request: pending, offer: chosen))
        XCTAssertTrue(model.isCached)
        XCTAssertTrue(model.hasActiveAsk)
        XCTAssertEqual(model.request, pending)
        XCTAssertEqual(model.offers, [chosen])
        service.onGet = { _ in throw URLError(.notConnectedToInternet) }
        await model.refresh()
        XCTAssertTrue(model.isCached)
        XCTAssertEqual(model.offers, [chosen])
        service.onGet = { _ in throw APIError(status: 401, body: Data(), requestID: nil) }
        await model.refresh()
        XCTAssertNil(model.request)
        XCTAssertTrue(model.offers.isEmpty)
    }

    func testBookingChangeDuringCancellationReloadsWithoutCancelingAgain() async throws {
        let service = StubRequests()
        let pending = try resource("requests.get", "reservation-pending")
        let confirmed = try resource("requests.get", "confirmed")
        service.onCreate = { _, _ in pending }
        var attempts = 0
        var expectedStates: [ServiceRequest.Status] = []
        service.onCancelExpected = { _, expected in
            attempts += 1
            expectedStates.append(expected)
            let body = #"{"error":{"code":"conflict","message":"Changed","details":[{"field":"request_id","code":"booking_changed"}]}}"#
            throw APIError(status: 409, body: Data(body.utf8), requestID: nil)
        }
        service.onGet = { _ in confirmed }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.cancel()
        XCTAssertEqual(expectedStates, [.userSelected])
        XCTAssertEqual(model.request?.status, .confirmed)
        XCTAssertTrue(model.errorMessage?.contains("Nothing was canceled") == true)
        await model.refresh()
        XCTAssertEqual(model.request?.status, .confirmed)
        XCTAssertEqual(attempts, 1)
        model.leaveBookingForNewRequest()
        XCTAssertFalse(model.hasAsk)
        XCTAssertEqual(attempts, 1)
    }

    func testBookingChangeWhenReloadFailsOffline() async throws {
        let service = StubRequests()
        let pending = try resource("requests.get", "reservation-pending")
        service.onCreate = { _, _ in pending }
        var attempts = 0
        var expectedStates: [ServiceRequest.Status] = []
        service.onCancelExpected = { _, expected in
            attempts += 1
            expectedStates.append(expected)
            let body = #"{"error":{"code":"conflict","message":"Changed","details":[{"field":"request_id","code":"booking_changed"}]}}"#
            throw APIError(status: 409, body: Data(body.utf8), requestID: nil)
        }
        service.onGet = { _ in throw URLError(.notConnectedToInternet) }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.cancel()
        XCTAssertEqual(expectedStates, [.userSelected])
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(model.request?.status, .userSelected)
        XCTAssertTrue(model.isCached)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isCanceling)
        XCTAssertFalse(model.isWorking)
    }

    func testCancelPassesExpectedBookingState() async throws {
        let cases: [(ServiceRequest, ServiceRequest.Status)] = [
            (try resource("requests.get", "confirmed"), .confirmed),
            (try resource("requests.get", "reservation-pending"), .userSelected),
            (try resource("requests.get", "success"), .ranked),
        ]
        let offers = try offerList()
        let canceled = try resource("requests.get", "canceled")
        for (initial, expectedStatus) in cases {
            let service = StubRequests()
            service.onCreate = { _, _ in initial }
            service.onOffers = { _ in offers }
            var received: [ServiceRequest.Status] = []
            service.onCancelExpected = { id, expected in
                XCTAssertEqual(id, initial.requestId)
                received.append(expected)
                return canceled
            }
            let model = RequestModel(service: service)
            model.setActive(false)
            model.text = "Barber"
            await model.submit(location: location)
            XCTAssertEqual(model.request?.status, expectedStatus)
            await model.cancel()
            XCTAssertEqual(received, [expectedStatus])
            XCTAssertEqual(model.request?.status, .canceled)
        }
    }

    func testCancelServiceSendsIfBookingStateHeader() async throws {
        let data = try fixture("requests.get", "canceled")
        let requestId = "req_01J9Z6Q3V8M2K4P7R5T1W0XY3B"
        var receivedHeaders: [String?] = []
        TestTransport.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/requests/\(requestId)/cancel")
            receivedHeaders.append(request.value(forHTTPHeaderField: "If-Booking-State"))
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        for expected in [ServiceRequest.Status.confirmed, .userSelected, .ranked] {
            let result = try await service.cancel(requestId, expected: expected)
            XCTAssertEqual(result.status, .canceled)
        }
        XCTAssertEqual(receivedHeaders, ["confirmed", "pending", "none"])
    }

    func testDoubleTapCancelSendsOneRequest() async throws {
        let service = StubRequests()
        let pending = try resource("requests.get", "reservation-pending")
        let canceled = try resource("requests.get", "canceled")
        service.onCreate = { _, _ in pending }
        var attempts = 0
        var continuation: CheckedContinuation<ServiceRequest, Error>?
        service.onCancelExpected = { _, _ in
            attempts += 1
            return try await withCheckedThrowingContinuation { continuation = $0 }
        }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        let first = Task { await model.cancel() }
        while continuation == nil { await Task.yield() }
        XCTAssertTrue(model.isCanceling)
        let second = Task { await model.cancel() }
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(model.isCanceling)
        continuation?.resume(returning: canceled)
        await first.value
        await second.value
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(model.isCanceling)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(model.request?.status, .canceled)
    }

    func testCancelSucceedsDuringRateLimitCooldown() async throws {
        let service = StubRequests()
        let pending = try resource("requests.get", "reservation-pending")
        let canceled = try resource("requests.get", "canceled")
        let limited = APIError(status: 429, body: try fixture("asks.create", "rate-limited"), requestID: nil)
        service.onCreate = { _, _ in pending }
        service.onGet = { _ in throw limited }
        var cancelCalls: [(String, ServiceRequest.Status)] = []
        service.onCancelExpected = { id, expected in
            cancelCalls.append((id, expected))
            return canceled
        }
        let start = Date()
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        defer { clock.finish() }
        let model = RequestModel(service: service, now: { start }, sleep: { _ in
            for await _ in ticks { break }
        })
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.refresh()
        XCTAssertFalse(model.canRetry)
        XCTAssertTrue(model.canCancel)
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(30))
        await model.cancel()
        XCTAssertEqual(cancelCalls.count, 1)
        XCTAssertEqual(cancelCalls.first?.0, pending.requestId)
        XCTAssertEqual(cancelCalls.first?.1, .userSelected)
        XCTAssertEqual(model.request?.status, .canceled)
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(30))
        XCTAssertFalse(model.canRetry)
        XCTAssertFalse(model.isCanceling)
        XCTAssertFalse(model.isWorking)
    }

    func testBookingsSendOnlyRequestedHistoryScope() async throws {
        var queries: [String?] = []
        TestTransport.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/bookings")
            queries.append(request.url?.query)
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), Data(#"{"items":[]}"#.utf8))
        }
        let service = try await liveService()
        _ = try await service.bookings()
        _ = try await service.bookings(scope: .past)
        _ = try await service.bookings(scope: .canceled)
        _ = try await service.bookings(scope: .past, after: "rsv_abc-123")
        _ = try await service.bookings(after: "rsv_ABC")
        XCTAssertEqual(queries, [nil, "scope=past", "scope=canceled", "scope=past&cursor=rsv_abc-123", "cursor=rsv_ABC"])
    }

    func testBookingHistoryChecksRequestAndReservationStatusTogether() throws {
        let choices = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        let offer = try XCTUnwrap(choices.offers.first)
        var completed = try object("requests.get", "confirmed")
        completed["status"] = "completed"
        let completedList = CustomerBookingList(items: [CustomerBooking(request: try decode(completed), offer: offer)])
        XCTAssertTrue(completedList.items[0].opensInDetail, "A completed booking can still be rated")
        XCTAssertNoThrow(try completedList.validated(scope: .past))
        XCTAssertThrowsError(try completedList.validated())
        XCTAssertThrowsError(try completedList.validated(scope: .canceled))

        var expired = try object("requests.get", "not-confirmed")
        var reservation = try XCTUnwrap(expired["reservation"] as? [String: Any])
        var canceled = try object("requests.get", "canceled")
        for outcome in ["released", "timed_out", "canceled"] {
            reservation["status"] = outcome
            canceled["reservation"] = reservation
            let stopped = CustomerBookingList(items: [CustomerBooking(request: try decode(canceled), offer: offer)])
            XCTAssertFalse(stopped.items[0].opensInDetail)
            XCTAssertNoThrow(try stopped.validated(scope: .canceled))
            XCTAssertThrowsError(try stopped.validated(scope: .past))
            XCTAssertThrowsError(try stopped.validated())
            expired["reservation"] = reservation
            for reason in ["not_confirmed", "no_offers", "no_coverage"] {
                expired["no_result_reason"] = reason
                let past = CustomerBookingList(items: [CustomerBooking(request: try decode(expired), offer: offer)])
                XCTAssertFalse(past.items[0].opensInDetail)
                XCTAssertTrue(RequestModel(service: StubRequests(), booking: past.items[0]).canAskAgain)
                if outcome == "canceled" || reason == "no_coverage" {
                    XCTAssertThrowsError(try past.validated(scope: .past))
                } else {
                    XCTAssertNoThrow(try past.validated(scope: .past))
                }
            }
        }
        let stoppedSearch = try resource("requests.get", "canceled")
        let noBooking = CustomerBookingList(items: [CustomerBooking(request: stoppedSearch, offer: offer)])
        XCTAssertThrowsError(try noBooking.validated(scope: .canceled))
    }

    func testCustomerBookingListValidation() throws {
        let confirmedJSON = try object("requests.get", "confirmed")
        let pendingJSON = try object("requests.get", "reservation-pending")
        let offersJSON = try object("requests.offers", "sms-and-app")
        let rawOffers = try XCTUnwrap(offersJSON["offers"] as? [[String: Any]])
        let smsOfferJSON = rawOffers[0]
        let portalOfferJSON = rawOffers[1]

        func makeBooking(request: [String: Any], offer: [String: Any]) throws -> CustomerBooking {
            let data = try JSONSerialization.data(withJSONObject: ["request": request, "offer": offer])
            return try PlugJSON.decoder.decode(CustomerBooking.self, from: data)
        }

        // Valid booking whose offer expired in the past is accepted.
        var pastOfferJSON = smsOfferJSON
        pastOfferJSON["observed_at"] = "2020-01-01T09:59:00Z"
        pastOfferJSON["available_at"] = "2020-01-01T10:00:00Z"
        pastOfferJSON["expires_at"] = "2020-01-01T10:30:00Z"
        let pastBooking = try makeBooking(request: confirmedJSON, offer: pastOfferJSON)
        XCTAssertLessThan(pastBooking.offer.expiresAt, Date())
        XCTAssertEqual(try CustomerBookingList(items: [pastBooking]).validated(), [pastBooking])

        let cursor = try XCTUnwrap(pastBooking.request.reservation?.reservationId)
        let pageData = try JSONSerialization.data(withJSONObject: [
            "items": [["request": confirmedJSON, "offer": pastOfferJSON]], "next_cursor": cursor
        ])
        let page = try PlugJSON.decoder.decode(CustomerBookingList.self, from: pageData)
        XCTAssertEqual(page.nextCursor, cursor)
        XCTAssertEqual(try page.validated(), [pastBooking])
        XCTAssertThrowsError(try page.validated(after: cursor))
        XCTAssertThrowsError(try CustomerBookingList(items: [pastBooking], nextCursor: "rsv_wrong").validated())
        XCTAssertThrowsError(try CustomerBookingList(items: [], nextCursor: cursor).validated())

        // Rejects seed offers.
        var seedOfferJSON = smsOfferJSON
        seedOfferJSON["source"] = "seed"
        seedOfferJSON["truth_label"] = "estimated"
        let seedBooking = try makeBooking(request: confirmedJSON, offer: seedOfferJSON)
        XCTAssertTrue(seedBooking.offer.isValid)
        XCTAssertThrowsError(try CustomerBookingList(items: [seedBooking]).validated())

        // Rejects > 20 items.
        let twentyOne = try (1...21).map { index -> CustomerBooking in
            var req = confirmedJSON
            req["request_id"] = String(format: "req_01J9Z6Q3V8M2K4P7R5T1W%05d", index)
            return try makeBooking(request: req, offer: smsOfferJSON)
        }
        XCTAssertNoThrow(try CustomerBookingList(items: Array(twentyOne.prefix(20))).validated())
        XCTAssertThrowsError(try CustomerBookingList(items: twentyOne).validated())

        // Rejects duplicate request IDs.
        let validBooking = try makeBooking(request: pendingJSON, offer: smsOfferJSON)
        XCTAssertThrowsError(try CustomerBookingList(items: [validBooking, validBooking]).validated())

        // Rejects non-booking status (.ranked).
        let rankedJSON = try object("requests.get", "success")
        let rankedWithoutReservation = try makeBooking(request: rankedJSON, offer: smsOfferJSON)
        XCTAssertThrowsError(try CustomerBookingList(items: [rankedWithoutReservation]).validated())
        var rankedWithReleased = rankedJSON
        rankedWithReleased["reservation"] = [
            "reservation_id": "rsv_01JA3P1K7QM5Z8C2E6G0J4L8N2",
            "offer_id": "off_01JA3P0SMS4K7QM2V8X1Z5B9C3",
            "status": "released",
            "booking_ref": "K7QM",
            "confirm_by": "2026-10-01T20:15:00Z",
            "ended_at": "2026-10-01T20:05:00Z",
            "created_at": "2026-10-01T20:00:09Z"
        ]
        let rankedBooking = try makeBooking(request: rankedWithReleased, offer: smsOfferJSON)
        XCTAssertNoThrow(try rankedBooking.request.validated())
        XCTAssertThrowsError(try CustomerBookingList(items: [rankedBooking]).validated())

        // Rejects mismatched offerId.
        let mismatched = try makeBooking(request: pendingJSON, offer: portalOfferJSON)
        XCTAssertThrowsError(try CustomerBookingList(items: [mismatched]).validated())
    }

    func testLeaveBookingForNewRequestGuards() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let confirmed = try resource("requests.get", "confirmed")
        let offers = try offerList()
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        XCTAssertEqual(model.request?.status, .ranked)
        model.leaveBookingForNewRequest()
        XCTAssertEqual(model.request?.status, .ranked)
        XCTAssertEqual(model.offers, offers.offers)

        let bookingService = StubRequests()
        bookingService.onCreate = { _, _ in confirmed }
        var continuation: CheckedContinuation<ServiceRequest, Error>?
        bookingService.onGet = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let bookingModel = RequestModel(service: bookingService)
        bookingModel.setActive(false)
        bookingModel.text = "Barber"
        await bookingModel.submit(location: location)
        XCTAssertEqual(bookingModel.request?.status, .confirmed)
        let refresh = Task { await bookingModel.refresh() }
        while continuation == nil { await Task.yield() }
        XCTAssertTrue(bookingModel.isWorking)
        bookingModel.leaveBookingForNewRequest()
        XCTAssertTrue(bookingModel.hasAsk)
        XCTAssertEqual(bookingModel.request?.status, .confirmed)
        continuation?.resume(returning: confirmed)
        await refresh.value
        XCTAssertFalse(bookingModel.isWorking)
        XCTAssertEqual(bookingModel.request?.status, .confirmed)
    }

    /// Three canceled bookings pause choosing for days; asking and reading must go on.
    func testALimitOnChoosingPausesOnlyChoosing() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let list = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        service.onCreate = { _, _ in ranked }
        service.onGet = { _ in ranked }
        service.onOffers = { _ in list }
        var choices = 0
        service.onSelect = { _, _, _ in
            choices += 1
            throw APIError(status: 429, body: Data(#"{"error":{"code":"rate_limited","message":"x","retry_after_seconds":259200}}"#.utf8), requestID: nil)
        }
        var now = Date()
        let model = RequestModel(service: service, now: { now })
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        let offer = try XCTUnwrap(model.offers.first { $0.source != .seed })
        await model.select(offer)
        await model.select(offer)
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(model.choosePause, "Too many requests. Try again at \(moment(now.addingTimeInterval(259_200), includeTimeZone: true)).")
        XCTAssertNil(model.retryAfter)
        XCTAssertTrue(model.canRetry, "A new ask is not a new booking")
        now.addTimeInterval(259_201)
        XCTAssertNil(model.choosePause)
    }

    func testChoosingDuringABackgroundRefreshIsSent() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let pending = try resource("requests.get", "reservation-pending")
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        let (gate, release) = AsyncStream<Void>.makeStream()
        var reading = false
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        service.onGet = { _ in reading = true; for await _ in gate { break }; return ranked }
        service.onSelect = { _, _, _ in pending }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        let refresh = Task { await model.refresh() }
        while !reading { await Task.yield() }
        XCTAssertFalse(model.isSending)
        await model.select(offers.offers[0])
        XCTAssertEqual(model.request?.status, .userSelected)
        release.finish()
        await refresh.value
        XCTAssertEqual(model.request?.status, .userSelected, "The late read must not undo the choice")
        XCTAssertFalse(model.isWorking)
    }

    func testACompletedBookingKeepsItsOffer() async throws {
        let service = StubRequests()
        var json = try object("requests.get", "confirmed")
        let confirmed = try decode(json)
        json["status"] = "completed"
        let completed = try decode(json)
        let chosen = try XCTUnwrap(confirmed.reservation?.offerId)
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app")).offers
        let offer = try XCTUnwrap(offers.first { $0.offerId == chosen })
        service.onGet = { _ in completed }
        let model = RequestModel(service: service, booking: CustomerBooking(request: confirmed, offer: offer))
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.request?.status, .completed)
        XCTAssertEqual(model.offers, [offer])
        XCTAssertFalse(model.canCancel)
    }

    func testTheStartEndsTheTimeToConfirm() throws {
        let reservation = try XCTUnwrap(resource("requests.get", "reservation-pending").reservation)
        let early = reservation.confirmBy.addingTimeInterval(-60)
        XCTAssertEqual(reservation.deadline(startsAt: early), early)
        XCTAssertEqual(reservation.deadline(startsAt: reservation.confirmBy.addingTimeInterval(60)), reservation.confirmBy)
        XCTAssertEqual(reservation.deadline(startsAt: nil), reservation.confirmBy)
        var offer = try XCTUnwrap(offerList().offers.first)
        offer.estimatedDurationM = nil
        XCTAssertFalse(CalendarEventFile(reservation: reservation, offer: offer, name: "A").icsString.contains("DTEND"))
        offer.estimatedDurationM = 45
        XCTAssertTrue(CalendarEventFile(reservation: reservation, offer: offer, name: "A").icsString.contains("DTEND"))
    }

    func testBookingMessageLimitCountsTheTrimmedText() {
        XCTAssertTrue(BookingCoordinationCard.canSend(" " + String(repeating: "a", count: 500) + "\n"))
        XCTAssertFalse(BookingCoordinationCard.canSend(String(repeating: "a", count: 501)))
        XCTAssertFalse(BookingCoordinationCard.canSend("  \n"))
    }

    func testRefusedSessionsAndTermsReachTheSignInFlow() async throws {
        var posted = 0
        let observer = NotificationCenter.default.addObserver(forName: AuthenticationModel.sessionDoubted, object: nil, queue: nil) { _ in posted += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        let service = try await liveService()
        for (status, body, expected) in [
            (401, #"{"error":{"code":"unauthenticated","message":"x"}}"#, 1),
            (403, #"{"error":{"code":"forbidden","message":"x","request_id":"req_x","details":[{"field":"consent","code":"consent_required"}]}}"#, 2),
            (403, #"{"error":{"code":"forbidden","message":"x"}}"#, 2)] {
            TestTransport.handler = { request in
                (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"])), Data(body.utf8))
            }
            _ = try? await service.get("req_test")
            XCTAssertEqual(posted, expected)
        }
    }

    /// A daily limit on sending can last hours. It must not freeze the ask already on screen.
    func testALimitOnSendingPausesOnlySending() async throws {
        let service = StubRequests()
        let draft = try resource("requests.get", "draft")
        let submitted = try resource("requests.get", "submitted")
        func limited(_ seconds: Int) -> APIError {
            APIError(status: 429, body: Data(#"{"error":{"code":"rate_limited","message":"x","retry_after_seconds":\#(seconds)}}"#.utf8), requestID: nil)
        }
        var answers = 0
        var reads = 0
        var readLimited = false
        service.onCreate = { _, _ in draft }
        service.onAnswer = { _, _, _, _ in answers += 1; throw limited(90_000) }
        service.onGet = { _ in reads += 1; if readLimited { throw limited(60) }; return submitted }
        let start = Date()
        var now = start
        var sleeps: [Int] = []
        let model = RequestModel(service: service, now: { now }, sleep: { seconds in
            sleeps.append(seconds)
            try await Task.sleep(for: .seconds(600))
        })
        model.text = "Something"
        await model.submit(location: location)
        let choice = try XCTUnwrap(draft.clarification?.options.first?.value)
        await model.answer(choice)
        XCTAssertFalse(model.canRetry)
        XCTAssertTrue(model.canRefresh)

        // Reading goes on, by hand and by itself; the sending limit and its message stay.
        await model.refresh()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.request?.status, .submitted)
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(90_000))
        XCTAssertEqual(model.errorMessage, "PLUG couldn't take this right now. Nothing was sent. Try again later.")
        let poll = try XCTUnwrap(submitted.pollAfterSeconds)
        for _ in 0..<100 where !sleeps.contains(poll) { await Task.yield() }
        XCTAssertTrue(sleeps.contains(poll))
        await model.answer(choice)
        XCTAssertEqual(answers, 1)

        // The server's own limit on reading still stops reading, and does not shorten the other one.
        readLimited = true
        await model.refresh()
        XCTAssertFalse(model.canRefresh)
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(90_000))
        await model.refresh()
        XCTAssertEqual(reads, 2)
        for _ in 0..<100 where !sleeps.contains(60) { await Task.yield() }
        XCTAssertTrue(sleeps.contains(60))
        now = start.addingTimeInterval(60)
        readLimited = false
        await model.refresh()
        XCTAssertEqual(reads, 3)
        XCTAssertFalse(model.canRetry)
    }

    func testALimitOnReadingShowsItsRealTime() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        service.onCreate = { _, _ in submitted }
        service.onGet = { _ in
            throw APIError(status: 429, body: Data(#"{"error":{"code":"rate_limited","message":"x","retry_after_seconds":172800}}"#.utf8), requestID: nil)
        }
        let start = Date()
        let model = RequestModel(service: service, now: { start }, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.refresh()
        XCTAssertEqual(model.errorMessage, "Too many requests. Try again at \(moment(start.addingTimeInterval(172_800), includeTimeZone: true)).")
    }

    func testAConfirmedBookingIsCheckedUntilTheServerEndsIt() async throws {
        let service = StubRequests()
        let confirmed = try resource("requests.get", "confirmed")
        var json = try object("requests.get", "canceled")
        json["request_id"] = confirmed.requestId
        let ended = try decode(json)
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app")).offers
        let offer = try XCTUnwrap(offers.first { $0.offerId == confirmed.reservation?.offerId })
        var current = confirmed
        service.onGet = { _ in current }
        var sleeps: [Int] = []
        let model = RequestModel(service: service, booking: CustomerBooking(request: confirmed, offer: offer), sleep: { seconds in
            sleeps.append(seconds)
            try await Task.sleep(for: .seconds(600))
        })
        await model.refresh()
        for _ in 0..<100 where sleeps.isEmpty { await Task.yield() }
        XCTAssertEqual(sleeps, [RequestModel.bookingPollSeconds])
        XCTAssertFalse(model.bookingEnded)
        service.onGet = { _ in throw URLError(.notConnectedToInternet) }
        await model.refresh()
        XCTAssertFalse(model.bookingEnded, "A failed check says nothing about the booking")
        current = ended
        service.onGet = { _ in current }
        await model.refresh()
        XCTAssertTrue(model.bookingEnded)

        // Hidden pages stop checking, and the person's own cancellation is not news to them.
        sleeps = []
        service.onGet = { _ in confirmed }
        service.onCancel = { _ in ended }
        let own = RequestModel(service: service, booking: CustomerBooking(request: confirmed, offer: offer), sleep: { sleeps.append($0) })
        own.setActive(false)
        await own.refresh()
        await own.cancel()
        XCTAssertEqual(own.request?.status, .canceled)
        XCTAssertFalse(own.bookingEnded)
        XCTAssertTrue(sleeps.isEmpty)
    }

    func testOnlyAnUnsentPlaceQuestionSaysNobodyWasAsked() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("asks.get", "answered")) as? [String: Any])
        var place = try XCTUnwrap(json["place_question"] as? [String: Any])
        place["answer"] = nil
        for (status, notified, expected) in [("unknown", 0, true), ("unknown", 4, false), ("asking", 0, false)] {
            place["status"] = status
            place["progress"] = ["answered": 0, "notified": notified, "opened": 0]
            json["place_question"] = place
            let ask = try PlugJSON.decoder.decode(AskResult.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(ask.placeQuestion?.nobodyAsked, expected, "\(status), \(notified)")
        }
    }

    func testReportAndBlockHideOnlyWhenTheServerHasNone() async throws {
        XCTAssertTrue(RequestService.safetyEnabled)
        let service = try await liveService()
        for (status, body, expected) in [
            (200, #"{"blocked":false,"revision":1}"#, true),
            (404, #"{"error":{"code":"not_found","message":"x"}}"#, false),
            (500, #"{"error":{"code":"internal_error","message":"x"}}"#, true)] {
            TestTransport.handler = { request in
                (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"])), Data(body.utf8))
            }
            let offered = await service.offersSafety("off_test")
            XCTAssertEqual(offered, expected, "\(status)")
        }
    }

    func testAnEndedBookingIsNoticedInTheInbox() async throws {
        let service = StubRequests()
        let inbox = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        let item = try bookedItem(.confirmed)
        var items = [item]
        service.onInbox = { ProviderInbox(items: items, notificationsPerHour: inbox.notificationsPerHour) }
        let model = InboxModel(service: service)
        await model.load()
        XCTAssertTrue(model.follows(item.matchId, accepting: false), "An open booking keeps checking")
        XCTAssertTrue(model.follows(nil, accepting: false))
        XCTAssertTrue(model.endedBookings.isEmpty)
        items = [try bookedItem(.closed)]
        await model.load()
        XCTAssertEqual(model.endedBookings, [item.matchId])
        XCTAssertFalse(model.follows(item.matchId, accepting: true))
        items = [try bookedItem(.selected)]
        await model.load()
        XCTAssertFalse(model.follows(item.matchId, accepting: true), "Never interrupts a confirmation")
    }

    func testARefusedConfirmationExplainsTheTimeOnlyWhileItStillWaits() async throws {
        let service = StubRequests()
        let inbox = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        let chosen = try bookedItem(.selected)
        var items = [chosen]
        service.onInbox = { ProviderInbox(items: items, notificationsPerHour: inbox.notificationsPerHour) }
        service.onAnswerReservation = { _, _ in
            throw APIError(status: 409, body: try self.fixture("providers.reservation", "reservation-closed"), requestID: nil)
        }
        let model = InboxModel(service: service)
        await model.load()
        await model.answer(chosen, .confirm)
        XCTAssertEqual(model.errorMessage, "Couldn’t confirm. It may overlap another booking, or the start time has passed. If you can’t go, tap Can’t make it.")
        await model.answer(chosen, .release)
        XCTAssertTrue(model.errorMessage?.hasPrefix("This booking can no longer be answered.") == true)
        items = [try bookedItem(.closed)]
        await model.answer(chosen, .confirm)
        XCTAssertTrue(model.errorMessage?.hasPrefix("This booking can no longer be answered.") == true)
    }

    func testASilentBookingIsNotVerifiedNeverConfirmedOrCompleted() async throws {
        let confirmed = try resource("requests.get", "confirmed")
        let pending = try resource("requests.get", "reservation-pending")
        var offer = try XCTUnwrap(PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
            .offers.first { $0.offerId == confirmed.reservation?.offerId })
        offer.estimatedDurationM = 60
        let booking = CustomerBooking(request: confirmed, offer: offer)
        XCTAssertEqual(try CustomerBookingList(items: [booking]).validated(scope: .past), [booking])
        XCTAssertThrowsError(try CustomerBookingList(items: [CustomerBooking(request: pending, offer: offer)]).validated(scope: .past))
        XCTAssertTrue(booking.isNotVerified(in: .past))
        XCTAssertFalse(booking.isNotVerified(in: .active))

        let closes = offer.availableAt.addingTimeInterval(49 * 3600)
        var now = closes.addingTimeInterval(-1)
        let model = RequestModel(service: StubRequests(), booking: booking, now: { now })
        XCTAssertEqual(model.statusTitle, "Booking confirmed")
        now = closes
        XCTAssertEqual(model.statusTitle, "Not verified")
        offer.estimatedDurationM = nil
        XCTAssertFalse(offer.answersClosed(at: .distantFuture), "Without a length the server sets no deadline")

        // The inbox needs the outcome too, because completed jobs also read confirmed there.
        var item = try object("providers.reservation", "confirmed")
        var old = try XCTUnwrap(item["offer"] as? [String: Any])
        old["estimated_duration_m"] = 60
        old["observed_at"] = "2020-01-01T09:59:00Z"
        old["available_at"] = "2020-01-01T10:00:00Z"
        old["expires_at"] = "2020-01-01T10:15:00Z"
        item["offer"] = old
        let closed = try PlugJSON.decoder.decode(InboxItem.self, from: JSONSerialization.data(withJSONObject: item))
        let inbox = InboxModel(service: StubRequests())
        XCTAssertFalse(inbox.isNotVerified(closed))
        inbox.note(BookingOutcome(state: .awaiting, response: nil, bothRequired: true), for: closed.requestId)
        XCTAssertTrue(inbox.isNotVerified(closed))
        inbox.note(BookingOutcome(state: .completed, response: .completed, bothRequired: true), for: closed.requestId)
        XCTAssertFalse(inbox.isNotVerified(closed))
    }

    func testStartAgainPreservesActiveCooldown() async throws {
        let service = StubRequests()
        let limited = APIError(status: 429, body: try fixture("asks.create", "rate-limited"), requestID: nil)
        service.onCreate = { _, _ in throw limited }
        let start = Date()
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        defer { clock.finish() }
        let model = RequestModel(service: service, now: { start }, sleep: { _ in
            for await _ in ticks { break }
        })
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        XCTAssertFalse(model.hasActiveAsk)
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(30))
        XCTAssertNotNil(model.errorMessage)
        model.startAgain()
        XCTAssertEqual(model.retryAfter, start.addingTimeInterval(30))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.canRetry)
    }

    func testSelectedTermsSurvivePendingAndConfirmedRefreshes() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let pending = try resource("requests.get", "reservation-pending")
        let confirmed = try resource("requests.get", "confirmed")
        let choices = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        let chosen = try XCTUnwrap(choices.offers.first { $0.offerId == pending.reservation?.offerId })
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in choices }
        service.onSelect = { _, _, _ in pending }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        service.onOffers = { id in ServiceOfferList(requestId: id, offers: []) }
        await model.select(chosen)
        XCTAssertEqual(model.offers, [chosen])
        for state in [pending, confirmed] {
            service.onGet = { _ in state }
            await model.refresh()
            XCTAssertEqual(model.request?.status, state.status)
            XCTAssertEqual(model.offers, [chosen])
        }
    }

    func testPollingContinuesWhileAwaitingSupplierConfirmation() async throws {
        let service = StubRequests()
        let pending = try resource("requests.get", "reservation-pending")
        service.onCreate = { _, _ in pending }
        service.onOffers = { _ in try self.offerList() }
        var interval: Int?
        let model = RequestModel(service: service, sleep: { value in interval = value; throw CancellationError() })
        model.text = "Barber"
        await model.submit(location: location)
        while interval == nil { await Task.yield() }
        XCTAssertEqual(interval, pending.pollAfterSeconds)
        model.setActive(false)
    }

    func testYoungRankedRequestIsCheckedGentlyThenLeftAlone() async throws {
        let ranked = try resource("requests.get", "success")
        for (age, expected) in [(TimeInterval(60), Optional(RequestModel.rankedPollSeconds)), (11 * 60, nil)] {
            let service = StubRequests()
            service.onCreate = { _, _ in ranked }
            service.onOffers = { _ in try self.offerList() }
            var interval: Int?
            let model = RequestModel(service: service, now: { ranked.createdAt.addingTimeInterval(age) },
                                     sleep: { value in interval = value; throw CancellationError() })
            model.text = "Barber"
            await model.submit(location: location)
            for _ in 0..<50 where interval == nil { await Task.yield() }
            XCTAssertEqual(interval, expected)
            model.setActive(false)
        }
    }

    func testSelectServicePostsOfferWithIdempotencyKey() async throws {
        let data = try fixture("requests.select", "success")
        TestTransport.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/requests/req_01J9Z6Q3V8M2K4P7R5T1W0XY3B/select")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "select-key-0000001")
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        let result = try await service.select("req_01J9Z6Q3V8M2K4P7R5T1W0XY3B", offerId: "off_01JA3P0SMS4K7QM2V8X1Z5B9C3",
                                              key: "select-key-0000001")
        XCTAssertEqual(result.reservation?.status, .pending)
    }

    func testCoarseEncodingMatchesJavaHalfStepsAndRejectsOutOfRangeValues() throws {
        let data = Data(#"{"latitude":12.0625,"longitude":-92.0625,"precision":"coarse"}"#.utf8)
        let fix = try PlugJSON.decoder.decode(RequestLocation.self, from: data)
        XCTAssertEqual(fix.longitude, -92.0625)
        let body = try PlugJSON.encoder.encode(AskBody(text: "Barber", location: fix))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let encoded = try XCTUnwrap(json["location"] as? [String: Any])
        XCTAssertEqual(encoded["latitude"] as? Double, 12.063)
        XCTAssertEqual(encoded["longitude"] as? Double, -92.062)
        let invalid = RequestLocation(latitude: 90.00001, longitude: -180, precision: .coarse)
        XCTAssertThrowsError(try PlugJSON.encoder.encode(invalid))
    }

    func testRetryUsesEncodedLocationForIdempotencyAfterStopping() async throws {
        let service = StubRequests()
        let submitted = try resource("requests.get", "submitted")
        let canceled = try resource("requests.get", "canceled")
        var keys: [String] = []
        service.onCreate = { _, key in
            keys.append(key)
            if keys.count == 2 { throw URLError(.networkConnectionLost) }
            return submitted
        }
        service.onCancel = { _ in canceled }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        await model.cancel()
        await model.submit(location: location)
        await model.submit(location: RequestLocation(latitude: 32.52801, longitude: -92.71401, precision: .coarse))
        XCTAssertEqual(keys.count, 3)
        XCTAssertNotEqual(keys.first, keys.last)
        XCTAssertEqual(Set(keys.suffix(2)).count, 1)
    }

    func testCoarseLocationRoundsBeforeEncoding() throws {
        let coarse = RequestLocation(latitude: 32.5284912, longitude: -92.7148234, precision: .coarse)
        let coarseData = try PlugJSON.encoder.encode(coarse)
        let coarseJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: coarseData) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(coarseJSON["latitude"] as? Double), 32.528, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(coarseJSON["longitude"] as? Double), -92.715, accuracy: 1e-9)
        XCTAssertEqual(coarseJSON["precision"] as? String, "coarse")

        let fine = RequestLocation(latitude: 32.5284912, longitude: -92.7148234, precision: .fine)
        let fineData = try PlugJSON.encoder.encode(fine)
        let fineJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: fineData) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(fineJSON["latitude"] as? Double), 32.5284912, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(fineJSON["longitude"] as? Double), -92.7148234, accuracy: 1e-9)
        XCTAssertEqual(fineJSON["precision"] as? String, "fine")
    }

    func testRefreshOfVanishedAskClearsItQuietly() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let gone = Data(#"{"error":{"code":"not_found","message":"Not found.","request_id":"req_x"}}"#.utf8)
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in ServiceOfferList(requestId: ranked.requestId, offers: []) }
        service.onGet = { _ in throw APIError(status: 404, body: gone, requestID: nil) }
        service.onCancel = { _ in throw APIError(status: 404, body: gone, requestID: nil) }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)
        XCTAssertNotNil(model.askId)

        await model.cancel()
        XCTAssertEqual(model.errorMessage, "This ask has ended.")
        XCTAssertNil(model.request)

        model.text = "Barber"
        await model.submit(location: location)
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.request)
        XCTAssertNil(model.askId)
    }

    func testSelectOfferNotFoundDoesNotLockBookingUnavailable() async throws {
        let service = StubRequests()
        let ranked = try resource("requests.get", "success")
        let offers = try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "sms-and-app"))
        let offerNotFound = Data(#"{"error":{"code":"not_found","message":"Offer not found.","request_id":"req_x","details":[{"field":"offer_id","code":"offer_not_found"}]}}"#.utf8)
        let featureDisabled = Data(#"{"error":{"code":"not_found","message":"Feature disabled.","request_id":"req_x","details":[{"field":"feature","code":"feature_disabled"}]}}"#.utf8)
        service.onCreate = { _, _ in ranked }
        service.onOffers = { _ in offers }
        var refreshes = 0
        service.onGet = { _ in refreshes += 1; return ranked }
        service.onSelect = { _, _, _ in
            throw APIError(status: 404, body: offerNotFound, requestID: nil)
        }
        let model = RequestModel(service: service)
        model.setActive(false)
        model.text = "Barber"
        await model.submit(location: location)

        await model.select(offers.offers[1])
        XCTAssertEqual(refreshes, 1)
        XCTAssertFalse(model.bookingUnavailable)
        XCTAssertEqual(model.errorMessage, "That offer is no longer available. These are the current offers.")
        XCTAssertFalse(model.isCached)
        XCTAssertFalse(model.isWorking)

        service.onSelect = { _, _, _ in
            throw APIError(status: 404, body: featureDisabled, requestID: nil)
        }
        await model.select(offers.offers[1])
        XCTAssertTrue(model.bookingUnavailable)
        XCTAssertFalse(model.isWorking)
    }

    // MARK: P3.S16 provider inbox

    func testEveryInboxFixtureDecodesAndValidates() throws {
        var checked = 0
        for folder in ["providers.inbox", "providers.decline", "providers.reservation", "requests.send-offer"] {
            let directory = try XCTUnwrap(Bundle(for: Self.self).resourceURL?.appendingPathComponent(folder))
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
                let data = try Data(contentsOf: url)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                if json["error"] != nil { continue }
                switch folder {
                case "providers.inbox": _ = try PlugJSON.decoder.decode(ProviderInbox.self, from: data).validated()
                case "requests.send-offer":
                    let offer = try PlugJSON.decoder.decode(ServiceOffer.self, from: data)
                    XCTAssertTrue(offer.isValid && offer.source == .portal)
                default: XCTAssertTrue(try PlugJSON.decoder.decode(InboxItem.self, from: data).isValid, url.lastPathComponent)
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 8)
    }

    func testMalformedInboxItemsFailClosed() throws {
        let inbox = try object("providers.inbox", "success")
        let item = try XCTUnwrap((inbox["items"] as? [[String: Any]])?.first)
        let selected = try object("providers.reservation", "confirmed")
        let cases: [[String: Any]] = [
            item.merging(["distance_m": 950]) { $1 },
            item.merging(["skill_tags": []]) { $1 },
            item.merging(["budget_cents": 0]) { $1 },
            item.merging(["status": "offered"]) { $1 },               // offered with no offer
            selected.merging(["status": "selected"]) { $1 },          // selected with a confirmed reservation
            item.merging(["respond_by": item["notified_at"] as Any]) { $1 }
        ]
        for json in cases {
            let decoded = try PlugJSON.decoder.decode(InboxItem.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertFalse(decoded.isValid)
        }
    }

    func testInboxNotFoundMeansInboxIsOff() async throws {
        let data = try fixture("providers.inbox", "not-a-provider")
        TestTransport.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/providers/me/inbox")
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 404,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        let inbox = try await service.inbox()
        XCTAssertNil(inbox)
        let stub = StubRequests()
        stub.onInbox = { nil }
        let model = InboxModel(service: stub)
        await model.load()
        XCTAssertEqual(model.availability, .unavailable)
        XCTAssertTrue(model.items.isEmpty)
    }

    func testUnchangedInboxDoesNotPublishRowsAgain() async throws {
        let service = StubRequests()
        let snapshot = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        service.onInbox = { snapshot }
        let model = InboxModel(service: service)
        var changes = 0
        let subscription = model.$items.dropFirst().sink { _ in changes += 1 }
        defer { subscription.cancel() }
        await model.load()
        await model.load()
        XCTAssertEqual(changes, 1)
        service.onInbox = { nil }
        await model.load()
        XCTAssertEqual(changes, 2)
        XCTAssertTrue(model.items.isEmpty)
    }

    func testForegroundInboxRefreshStopsAfterAnErrorOrDisabledInbox() async throws {
        let service = StubRequests()
        let snapshot = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        var loads = 0
        service.onInbox = {
            loads += 1
            if loads == 1 { return snapshot }
            if loads == 2 { throw URLError(.notConnectedToInternet) }
            return nil
        }
        let model = InboxModel(service: service)
        await model.load()
        await model.followChanges(wait: {})
        XCTAssertEqual(loads, 2)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.items, snapshot.items)
        await model.followChanges { XCTFail("Wait for a manual retry after a failure") }
        await model.load()
        XCTAssertEqual(model.availability, .unavailable)
        await model.followChanges { XCTFail("The inbox is off") }
        XCTAssertEqual(loads, 3)
    }

    func testComposerChecksMirrorTheServer() throws {
        let item = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success")).items[0]
        let now = item.notifiedAt
        var draft = OfferDraft(price: "28", start: OfferDraft.earliestStart(now: now))
        XCTAssertTrue(draft.errors(for: item, now: now).isEmpty)
        XCTAssertEqual(draft.body()?.priceCents, 2800)
        draft.price = "28.50"
        XCTAssertEqual(draft.priceCents, 2850)
        for price in ["", "abc", "0", "1$2", "1,00", "28.555", "-5"] {
            draft.price = price
            XCTAssertNotNil(draft.errors(for: item, now: now)[.price], price)
        }
        for price in ["0.01", "4", "35", "40", "500", "500.01", "21474836.47"] {
            draft.price = price
            XCTAssertNil(draft.errors(for: item, now: now)[.price])
        }
        draft.price = "$12,500.01"
        XCTAssertEqual(draft.priceCents, 1250001)
        draft.price = "21474836.48"
        XCTAssertNotNil(draft.errors(for: item, now: now)[.price])
        draft.price = "30"
        draft.start = now.addingTimeInterval(10 * 60)
        XCTAssertEqual(draft.errors(for: item, now: now)[.start], OfferDraft.windowError, "The server refuses a start within 10 minutes")
        draft.start = try XCTUnwrap(item.neededBy).addingTimeInterval(60)
        XCTAssertNotNil(draft.errors(for: item, now: now)[.start])
        let noDeadline = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success")).items[1]
        draft.start = now.addingTimeInterval(8 * 24 * 3600)
        XCTAssertNotNil(draft.errors(for: noDeadline, now: now)[.start])
        draft.start = OfferDraft.earliestStart(now: now)
        draft.note = String(repeating: "n", count: 141)
        XCTAssertNotNil(draft.errors(for: item, now: now)[.note])
        draft.note = "   "
        XCTAssertNil(draft.body()?.note)
    }

    func testOfferRetryReusesKeyAndServerErrorsBecomeInlineErrors() async throws {
        let service = StubRequests()
        let inbox = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        let offer = try PlugJSON.decoder.decode(ServiceOffer.self, from: fixture("requests.send-offer", "success"))
        service.onInbox = { inbox }
        var keys: [String] = []
        service.onSendOffer = { requestId, _, key in
            keys.append(key)
            XCTAssertEqual(requestId, inbox.items[0].requestId)
            switch keys.count {
            case 1: throw URLError(.networkConnectionLost)
            case 2: throw APIError(status: 400, body: try self.fixture("requests.send-offer", "contact-in-note"), requestID: nil)
            default: return offer
            }
        }
        let model = InboxModel(service: service)
        await model.load()
        let body = ProviderOfferCreate(priceCents: 2800, availableAt: Date().addingTimeInterval(600), note: "Call me")
        let first = await model.send(inbox.items[0], body: body)
        XCTAssertFalse(first)
        XCTAssertNotNil(model.errorMessage)
        let second = await model.send(inbox.items[0], body: body)
        XCTAssertFalse(second)
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertNotNil(model.fieldErrors[.note])
        let third = await model.send(inbox.items[0], body: ProviderOfferCreate(priceCents: 2800, availableAt: body.availableAt))
        XCTAssertTrue(third)
        XCTAssertNotEqual(keys[2], keys[1])
    }

    func testOfferStillInProgressKeepsKeyAndGoneOrSignedOutFailsClosed() async throws {
        let service = StubRequests()
        let inbox = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        var loads = 0
        service.onInbox = { loads += 1; return inbox }
        let inProgress = Data(#"{"error":{"code":"conflict","message":"Still working.","request_id":"req_x","details":[{"field":"Idempotency-Key","code":"request_in_progress"}]}}"#.utf8)
        var keys: [String] = []
        service.onSendOffer = { _, _, key in
            keys.append(key)
            switch keys.count {
            case 1: throw APIError(status: 409, body: inProgress, requestID: nil)
            case 2: throw APIError(status: 404, body: try self.fixture("requests.send-offer", "never-matched"), requestID: nil)
            default: throw APIError(status: 401, body: try self.fixture("requests.send-offer", "auth-error"), requestID: nil)
            }
        }
        let model = InboxModel(service: service)
        await model.load()
        let body = ProviderOfferCreate(priceCents: 2800, availableAt: Date().addingTimeInterval(600))
        let first = await model.send(inbox.items[0], body: body)
        XCTAssertFalse(first)
        XCTAssertEqual(loads, 1, "An offer still being handled is not a closed request")
        let second = await model.send(inbox.items[0], body: body)
        XCTAssertFalse(second)
        XCTAssertEqual(keys[0], keys[1], "A retry after request_in_progress replays the same offer")
        XCTAssertEqual(loads, 2, "A 404 reloads the inbox so the screen shows the server's state")
        XCTAssertEqual(model.errorMessage, "This request is no longer in your inbox.")
        _ = await model.send(inbox.items[0], body: body)
        XCTAssertTrue(model.items.isEmpty, "A signed-out caller sees nothing of the inbox")
        XCTAssertEqual(model.availability, .unknown)
    }

    func testDeclineOrConfirmOnAClosedRequestShowsTheServersState() async throws {
        let service = StubRequests()
        let inbox = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        var loads = 0
        service.onInbox = { loads += 1; return inbox }
        service.onDecline = { _, _ in
            throw APIError(status: 409, body: try self.fixture("providers.decline", "request-closed"), requestID: nil)
        }
        service.onAnswerReservation = { _, _ in
            throw APIError(status: 429, body: try self.fixture("providers.reservation", "rate-limited"), requestID: nil)
        }
        let model = InboxModel(service: service)
        await model.load()
        await model.decline(inbox.items[0], reason: nil)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(model.errorMessage, "This request has closed. This is where it stands now.")
        XCTAssertEqual(model.item(inbox.items[0].matchId)?.status, .open, "Only the server moves a match")
        await model.answer(inbox.items[0], .confirm)
        XCTAssertEqual(model.errorMessage, "Too many tries. Wait, then try again.")
    }

    func testDeclineAndReservationAnswersReplaceTheItemWithTheServers() async throws {
        let service = StubRequests()
        let inbox = try PlugJSON.decoder.decode(ProviderInbox.self, from: fixture("providers.inbox", "success"))
        service.onInbox = { inbox }
        let declined = try PlugJSON.decoder.decode(InboxItem.self, from: fixture("providers.decline", "success"))
        var reason: DeclineReason?
        service.onDecline = { _, value in reason = value; return declined }
        let model = InboxModel(service: service)
        await model.load()
        await model.decline(inbox.items[0], reason: .tooFar)
        XCTAssertEqual(reason, .tooFar)
        XCTAssertEqual(model.item(inbox.items[0].matchId)?.status, .declined)
        service.onAnswerReservation = { _, _ in
            throw APIError(status: 409, body: try self.fixture("providers.reservation", "reservation-closed"), requestID: nil)
        }
        await model.answer(declined, .confirm)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNotEqual(model.item(declined.matchId)?.status, .confirmed)
    }

    func testDeclineBodyCarriesOnlyTheOptionalReason() async throws {
        let data = try fixture("providers.decline", "success")
        var bodies: [String] = []
        TestTransport.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/providers/me/inbox/mat_01JA3P2B6D0F4H8K2M6P0R4T8V/decline")
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 256)
                let count = stream.read(&buffer, maxLength: 256)
                body = Data(buffer.prefix(max(count, 0)))
            }
            bodies.append(String(decoding: body, as: UTF8.self))
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])), data)
        }
        let service = try await liveService()
        _ = try await service.decline("mat_01JA3P2B6D0F4H8K2M6P0R4T8V", reason: .notMySkill)
        _ = try await service.decline("mat_01JA3P2B6D0F4H8K2M6P0R4T8V", reason: nil)
        XCTAssertEqual(bodies, ["{\"reason\":\"not_my_skill\"}", "{}"])
    }

    private func liveService(userId: String? = nil) async throws -> RequestService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestTransport.self]
        let client = APIClient(environment: .local, session: URLSession(configuration: configuration))
        let sessions = SessionStore(client: client, credentials: InMemoryCredentialStore())
        let session = TestSessions.make(accessExpiresIn: 900, refreshExpiresIn: 86_400)
        try await sessions.adopt(session)
        return RequestService(client: client, sessions: sessions, userId: userId ?? session.account.userId)
    }
    private func fixture(_ folder: String, _ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json", subdirectory: folder)))
    }
    private func resource(_ folder: String, _ name: String) throws -> ServiceRequest {
        try PlugJSON.decoder.decode(ServiceRequest.self, from: fixture(folder, name))
    }
    private func object(_ folder: String, _ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: fixture(folder, name)) as? [String: Any])
    }
    private func decode(_ json: [String: Any]) throws -> ServiceRequest {
        try PlugJSON.decoder.decode(ServiceRequest.self, from: JSONSerialization.data(withJSONObject: json))
    }
    /// The confirmed provider item, as the server would show it in another state.
    private func bookedItem(_ status: InboxItem.Status) throws -> InboxItem {
        var json = try object("providers.reservation", "confirmed")
        json["status"] = status.rawValue
        return try PlugJSON.decoder.decode(InboxItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    private func offerList() throws -> ServiceOfferList {
        try PlugJSON.decoder.decode(ServiceOfferList.self, from: fixture("requests.offers", "success"))
    }

    func testNeighborPreferenceEncodingAndDecoding() throws {
        func json(_ update: NeighborPreferenceUpdate) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: PlugJSON.encoder.encode(update)) as? [String: Any])
        }
        let on = try json(.init(adultConfirmed: true, location: .init(latitude: 40.7128, longitude: -74.006, precision: .fine)))
        XCTAssertEqual(on["help_requests"] as? Bool, true)
        XCTAssertEqual(on["adult_confirmed"] as? Bool, true)
        XCTAssertEqual(on["latitude"] as? Double, 40.7128)
        XCTAssertEqual(on["longitude"] as? Double, -74.006)
        XCTAssertEqual(Set(try json(.init()).keys), ["help_requests"])
        XCTAssertEqual(try json(.init())["help_requests"] as? Bool, false)

        let body = Data(#"{"help_requests":true,"area_updated_at":"2026-12-27T10:00:00Z","latitude":40.71,"longitude":-74.0}"#.utf8)
        let saved = try PlugJSON.decoder.decode(NeighborPreference.self, from: body)
        XCTAssertTrue(saved.helpRequests)
        XCTAssertNotNil(saved.areaUpdatedAt)
        XCTAssertEqual(saved.latitude, 40.71)
        let off = try PlugJSON.decoder.decode(NeighborPreference.self, from: Data(#"{"help_requests":false,"area_updated_at":null}"#.utf8))
        XCTAssertFalse(off.helpRequests)
        XCTAssertNil(off.latitude)
    }

    func testNeighborModelsAndReplyEncoding() throws {
        func json(_ body: NeighborReplyBody) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: PlugJSON.encoder.encode(body)) as? [String: Any])
        }
        let free = try json(NeighborReplyBody(priceCents: nil, note: ""))
        XCTAssertEqual(Set(free.keys), ["price_cents"])
        XCTAssertTrue(free["price_cents"] is NSNull)
        let paid = try json(NeighborReplyBody(priceCents: 4500, note: "Can come now."))
        XCTAssertEqual(paid["price_cents"] as? Int, 4500)
        XCTAssertEqual(paid["note"] as? String, "Can come now.")

        let asks = try PlugJSON.decoder.decode(NeighborAskList.self, from: Data(#"""
        {"items":[{"ask_id":"nbr_01J9Z6Q3V8M2K4P7R5T1W0XY3B","service_name":"Pipe repair","category":"plumbing_minor","distance_m":500,"expires_at":"2026-12-27T20:00:00Z","replied":false}]}
        """#.utf8))
        XCTAssertTrue(asks.items[0].isValid)
        XCTAssertFalse(try PlugJSON.decoder.decode(NeighborAsk.self, from: Data(#"""
        {"ask_id":"req_1","service_name":"x","category":"errands","distance_m":700,"expires_at":"2026-12-27T20:00:00Z","replied":false}
        """#.utf8)).isValid)

        let replies = try PlugJSON.decoder.decode(NeighborReplyList.self, from: Data(#"""
        {"items":[{"reply_id":"nrp_01J9Z6Q3V8M2K4P7R5T1W0XY3E","distance_m":1500,"price_cents":null,"currency":"USD","replied_at":"2026-12-27T18:00:00Z","accepted":false},
        {"reply_id":"nrp_01J9Z6Q3V8M2K4P7R5T1W0XY3D","initials":"AB","distance_m":500,"price_cents":4500,"currency":"USD","note":"Wrench.","replied_at":"2026-12-27T18:00:00Z","accepted":true}]}
        """#.utf8))
        XCTAssertTrue(replies.items.allSatisfy(\.isValid))
        XCTAssertNil(replies.items[0].initials)
        XCTAssertEqual(NeighborHelp.priceText(replies.items[0]), "Free")
        XCTAssertEqual(NeighborHelp.priceText(replies.items[1]), "$45")
    }

    func testNeighborMessageModelsAndBodyEncoding() throws {
        let list = try PlugJSON.decoder.decode(NeighborMessageList.self, from: Data(#"""
        {"items":[{"message_id":"nmg_01J9Z6Q3V8M2K4P7R5T1W0XY4A","sender_role":"asker","body":"Thanks for helping. Could you come by around 3?","created_at":"2026-12-27T18:10:00Z"},
        {"message_id":"nmg_01J9Z6Q3V8M2K4P7R5T1W0XY4B","sender_role":"helper","body":"Yes, 3 works. I will bring my tools.","created_at":"2026-12-27T18:12:00Z"}],"closed":false}
        """#.utf8))
        XCTAssertEqual(list.items.map(\.senderRole), [.asker, .helper])
        XCTAssertTrue(list.items.allSatisfy(\.isValid))
        XCTAssertFalse(list.closed)
        XCTAssertFalse(try PlugJSON.decoder.decode(NeighborMessage.self, from: Data(#"""
        {"message_id":"msg_1","sender_role":"helper","body":"Hi","created_at":"2026-12-27T18:12:00Z"}
        """#.utf8)).isValid)
        XCTAssertThrowsError(try PlugJSON.decoder.decode(NeighborMessage.self, from: Data(#"""
        {"message_id":"nmg_1","sender_role":"provider","body":"Hi","created_at":"2026-12-27T18:12:00Z"}
        """#.utf8)))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: PlugJSON.encoder.encode(NeighborMessageBody(body: "See you at 3"))) as? [String: Any])
        XCTAssertEqual(body as? [String: String], ["body": "See you at 3"])

        let accepted = try PlugJSON.decoder.decode(NeighborAsk.self, from: Data(#"""
        {"ask_id":"nbr_01J9Z6Q3V8M2K4P7R5T1W0XY3E","service_name":"Assemble a bookshelf","category":"handyman","distance_m":1000,"expires_at":"2026-12-27T17:00:00Z","replied":true,"reply_id":"nrp_01J9Z6Q3V8M2K4P7R5T1W0XY3D","accepted":true}
        """#.utf8))
        XCTAssertTrue(accepted.isValid)
        XCTAssertEqual(accepted.threadReplyId, "nrp_01J9Z6Q3V8M2K4P7R5T1W0XY3D")
        let older = try PlugJSON.decoder.decode(NeighborAsk.self, from: Data(#"""
        {"ask_id":"nbr_01J9Z6Q3V8M2K4P7R5T1W0XY3B","service_name":"Pipe repair","category":"plumbing_minor","distance_m":500,"expires_at":"2026-12-27T20:00:00Z","replied":true}
        """#.utf8))
        XCTAssertNil(older.threadReplyId)
        XCTAssertFalse(try PlugJSON.decoder.decode(NeighborAsk.self, from: Data(#"""
        {"ask_id":"nbr_1","service_name":"x","category":"errands","distance_m":500,"expires_at":"2026-12-27T20:00:00Z","replied":true,"reply_id":"bad","accepted":true}
        """#.utf8)).isValid)
    }

    func testNeighborMessageBodyValidationAndErrors() throws {
        XCTAssertNil(NeighborHelp.sendable(""))
        XCTAssertNil(NeighborHelp.sendable("   \n "))
        XCTAssertEqual(NeighborHelp.sendable("  See you at 3 "), "See you at 3")
        XCTAssertNotNil(NeighborHelp.sendable(String(repeating: "a", count: 500)))
        XCTAssertNil(NeighborHelp.sendable(String(repeating: "a", count: 501)))

        func error(_ status: Int, _ json: String) -> APIError { APIError(status: status, body: Data(json.utf8), requestID: nil) }
        XCTAssertEqual(NeighborHelp.messageError(for: error(400, #"{"error":{"code":"validation_failed","message":"x","details":[{"field":"body","code":"contact_details"}]}}"#)),
                       "Phone numbers, links and handles aren’t allowed in messages.")
        XCTAssertEqual(NeighborHelp.messageError(for: error(400, #"{"error":{"code":"validation_failed","message":"x","details":[{"field":"body","code":"invalid"}]}}"#)),
                       "Couldn’t send. Please try again.")
        XCTAssertEqual(NeighborHelp.messageError(for: error(429, #"{"error":{"code":"rate_limited","message":"x","retry_after_seconds":30}}"#)),
                       "You’re sending too fast. Try again in a minute.")
        XCTAssertEqual(NeighborHelp.messageError(for: error(409, #"{"error":{"code":"conflict","message":"x","details":[{"field":"reply_id","code":"messages_closed"}]}}"#)),
                       "This chat is closed.")
        XCTAssertEqual(NeighborHelp.messageError(for: error(500, "")), "Couldn’t send. Please try again.")
    }

    func testNeighborMessagePollUsesCursorHonorsRetryAfterAndStopsOn404() async throws {
        func message(_ id: String) -> NeighborMessage {
            NeighborMessage(messageId: id, senderRole: .helper, body: "Hi", createdAt: Date())
        }
        let limited = APIError(status: 429, body: Data(#"{"error":{"code":"rate_limited","message":"x","retry_after_seconds":30}}"#.utf8), requestID: nil)
        let missing = APIError(status: 404, body: Data(#"{"error":{"code":"not_found","message":"x"}}"#.utf8), requestID: nil)
        var results: [Result<NeighborMessageList, Error>] = [
            .success(NeighborMessageList(items: [message("nmg_a"), message("nmg_b")], closed: false)),
            .failure(limited),
            .failure(URLError(.notConnectedToInternet)),
            .success(NeighborMessageList(items: [message("nmg_c")], closed: false)),
            .failure(missing),
        ]
        var held: [NeighborMessage] = []
        var cursors: [String?] = []
        var waits: [Int] = []
        var stop: APIError?
        await NeighborHelp.pollMessages(cursor: { held.last?.messageId },
                                        fetch: { cursors.append($0); return try results.removeFirst().get() },
                                        received: { held += $0.items },
                                        stopped: { stop = $0 },
                                        sleep: { waits.append($0) })
        XCTAssertEqual(cursors, [nil, "nmg_b", "nmg_b", "nmg_b", "nmg_c"])
        XCTAssertEqual(waits, [10, 30, 10, 10])
        XCTAssertEqual(held.map(\.messageId), ["nmg_a", "nmg_b", "nmg_c"])
        XCTAssertEqual(stop?.code, "not_found")
        XCTAssertTrue(results.isEmpty)
    }

    func testNeighborMessageLineBreaksBecomeSingleSpaces() {
        XCTAssertEqual(NeighborHelp.oneLine("a\r\nb\nc\rd\u{2028}e\u{2029}f"), "a b c d e f")
        XCTAssertEqual(NeighborHelp.sendable("\n See you\nat 3 \r\n"), "See you at 3")
        XCTAssertNil(NeighborHelp.sendable("\n\r\n\u{2028}"))
        // Each break counts as one character, like the space the server will see.
        XCTAssertNotNil(NeighborHelp.sendable(String(repeating: "a\r\n", count: 250)))
        XCTAssertNil(NeighborHelp.sendable(String(repeating: "a\r\n", count: 251)))
    }

    func testNeighborMessageTabBecomesOneSpace() {
        XCTAssertEqual(NeighborHelp.oneLine("a\tb"), "a b")
        XCTAssertEqual(NeighborHelp.sendable("\tSee you\tat 3\t"), "See you at 3")
    }

    func testNeighborMessageIsNormalizedBeforeCounting() {
        XCTAssertEqual(NeighborHelp.sendable("Wait…"), "Wait...")
        // 500 code points as typed, 502 once "…" becomes "...".
        XCTAssertNil(NeighborHelp.sendable(String(repeating: "a", count: 499) + "…"))
    }

    func testNeighborThreadPollCursorIgnoresLocalSendsAndDeduplicates() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func message(_ id: String, _ role: NeighborMessage.Role, _ seconds: TimeInterval) -> NeighborMessage {
            NeighborMessage(messageId: id, senderRole: role, body: "Hi", createdAt: start.addingTimeInterval(seconds))
        }
        var thread = NeighborThread()
        thread.received(NeighborMessageList(items: [message("nmg_a", .helper, 0)], closed: false))
        XCTAssertEqual(thread.cursor, "nmg_a")
        // The helper wrote nmg_b just before my nmg_c reached the server.
        thread.sent(message("nmg_c", .asker, 20))
        XCTAssertEqual(thread.cursor, "nmg_a")
        thread.received(NeighborMessageList(items: [message("nmg_b", .helper, 10), message("nmg_c", .asker, 20)], closed: false))
        XCTAssertEqual(thread.messages.map(\.messageId), ["nmg_a", "nmg_b", "nmg_c"])
        XCTAssertEqual(thread.cursor, "nmg_c")
        thread.received(NeighborMessageList(items: [], closed: false))
        XCTAssertEqual(thread.cursor, "nmg_c")
        thread.sent(message("nmg_c", .asker, 20))
        XCTAssertEqual(thread.messages.count, 3)
    }

    func testNeighborNoteAndPriceValidation() {
        XCTAssertNil(NeighborHelp.noteError("I have a pipe wrench and can come now."))
        XCTAssertNil(NeighborHelp.noteError("About 2 hours, 15 minutes."))
        XCTAssertNotNil(NeighborHelp.noteError("Call 512 555 1234"))
        XCTAssertNotNil(NeighborHelp.noteError("5125551234"))
        XCTAssertNotNil(NeighborHelp.noteError("see https://example.com"))
        XCTAssertNotNil(NeighborHelp.noteError("visit example.com"))
        XCTAssertNotNil(NeighborHelp.noteError("find me @handle"))
        XCTAssertNotNil(NeighborHelp.noteError("me at a@b.co"))
        XCTAssertNil(NeighborHelp.noteError(String(repeating: "a", count: 200)))
        XCTAssertNotNil(NeighborHelp.noteError(String(repeating: "a", count: 201)))

        XCTAssertEqual(NeighborHelp.price(""), .free)
        XCTAssertEqual(NeighborHelp.price("  "), .free)
        XCTAssertEqual(NeighborHelp.price("45"), .cents(4500))
        XCTAssertEqual(NeighborHelp.price("$20.5"), .cents(2050))
        XCTAssertEqual(NeighborHelp.price("0.01"), .cents(1))
        XCTAssertEqual(NeighborHelp.price("5000"), .cents(500_000))
        for bad in ["0", "0.00", "5000.01", "-3", "abc", "1,5", "1.234", "99999"] {
            guard case .invalid = NeighborHelp.price(bad) else { return XCTFail("\(bad) should be invalid") }
        }
    }

    @MainActor
    func testNeighborAlertSelectionAndBackoff() throws {
        func ask(_ id: String, replied: Bool, expires: TimeInterval) -> NeighborAsk {
            NeighborAsk(askId: id, serviceName: "Lawn mowing", category: "lawn_care", distanceM: 1000,
                        expiresAt: Date(timeIntervalSince1970: expires), replied: replied)
        }
        let now = Date(timeIntervalSince1970: 1_000)
        let fresh = NeighborAskAlerts.fresh([
            ask("nbr_a", replied: false, expires: 2_000), ask("nbr_b", replied: true, expires: 2_000),
            ask("nbr_c", replied: false, expires: 500), ask("nbr_d", replied: false, expires: 2_000),
        ], seen: ["nbr_d"], now: now)
        XCTAssertEqual(fresh.map(\.askId), ["nbr_a"])
        XCTAssertEqual(NeighborAskAlerts.payload(for: fresh[0]).categoryIdentifier, "neighbor_ask")
        // No service name or distance on the lock screen.
        XCTAssertEqual(NeighborAskAlerts.payload(for: fresh[0]).title, "Neighbor ask nearby")
        XCTAssertEqual(NeighborAskAlerts.payload(for: fresh[0]).body, "A neighbor needs help. Tap to see and reply.")

        XCTAssertEqual(NeighborAskAlerts.nextDelay(after: 60, limited: false, retryAfter: nil), 60)
        XCTAssertEqual(NeighborAskAlerts.nextDelay(after: 60, limited: true, retryAfter: nil), 120)
        XCTAssertEqual(NeighborAskAlerts.nextDelay(after: 60, limited: true, retryAfter: 300), 300)
        XCTAssertEqual(NeighborAskAlerts.nextDelay(after: 480, limited: true, retryAfter: nil), 600)
        XCTAssertEqual(NeighborAskAlerts.nextDelay(after: 600, limited: true, retryAfter: 9_000), 600)
    }

    @MainActor
    func testNeighborPollStopsWhenPreferenceIsOff() async {
        let alerts = NeighborAskAlerts()
        var fetched = 0
        await alerts.run(userId: "u1", preference: { false }, asks: { fetched += 1; return [] })
        XCTAssertEqual(fetched, 0)  // off: the loop returns before any ask fetch
        var first = 0
        let task = Task { await alerts.run(userId: "u1", preference: { true }, asks: { fetched += 1; return [] },
                                           firstSeen: { _ in first += 1 }) }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await task.value
        XCTAssertEqual(fetched, 1)
        XCTAssertEqual(first, 1)
    }
}

/// Location is allowed, but no fix ever arrives.
private final class NoFixLocationManager: CLLocationManager {
    override var authorizationStatus: CLAuthorizationStatus { .authorizedWhenInUse }
    override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    override var location: CLLocation? { nil }
    override func startUpdatingLocation() {}
    override func stopUpdatingLocation() {}
}

@MainActor
private final class StubRequests: RequestServing {
    var onCreate: ((CreateServiceRequest, String) async throws -> ServiceRequest)?
    var onGet: ((String) async throws -> ServiceRequest)?
    var onAnswer: ((String, String, String, String) async throws -> ServiceRequest)?
    var onOffers: ((String) async throws -> ServiceOfferList)?
    var onCancel: ((String) async throws -> ServiceRequest)?
    var onCancelExpected: ((String, ServiceRequest.Status) async throws -> ServiceRequest)?
    func create(_ body: CreateServiceRequest, key: String) async throws -> ServiceRequest { try await XCTUnwrap(onCreate)(body, key) }
    func get(_ id: String) async throws -> ServiceRequest { try await XCTUnwrap(onGet)(id) }
    func answer(_ id: String, clarificationId: String, value: String, key: String) async throws -> ServiceRequest {
        try await XCTUnwrap(onAnswer)(id, clarificationId, value, key)
    }
    func offers(_ id: String) async throws -> ServiceOfferList { try await XCTUnwrap(onOffers)(id) }
    func cancel(_ id: String, expected: ServiceRequest.Status) async throws -> ServiceRequest {
        if let onCancelExpected { return try await onCancelExpected(id, expected) }
        return try await XCTUnwrap(onCancel)(id)
    }

    var onAsk: ((AskBody, String) async throws -> AskResult)?
    /// Without onAsk, an ask is routed through onCreate, so a request test reads as before.
    func ask(_ body: AskBody, key: String) async throws -> AskResult {
        if let onAsk { return try await onAsk(body, key) }
        let request = try await XCTUnwrap(onCreate)(CreateServiceRequest(text: body.text, location: body.location), key)
        return AskResult(askId: "ask_test", askType: .serviceRequest, request: request, placeQuestion: nil,
                         clarification: nil, createdAt: request.createdAt)
    }
    func getAsk(_ id: String) async throws -> AskResult { throw URLError(.notConnectedToInternet) }
    func answerAsk(_ id: String, clarificationId: String, value: String, key: String) async throws -> AskResult {
        throw URLError(.notConnectedToInternet)
    }
    func proposeSkills(_ description: String) async throws -> SkillProposal { SkillProposal(skills: [], unmatched: []) }
    func setProvider(_ setup: ProviderSetup) async throws -> ProviderProfile { throw URLError(.notConnectedToInternet) }
    func providerProfile() async throws -> ProviderProfile? { nil }

    var onSelect: ((String, String, String) async throws -> ServiceRequest)?
    var onInbox: (() async throws -> ProviderInbox?)?
    var onSendOffer: ((String, ProviderOfferCreate, String) async throws -> ServiceOffer)?
    var onDecline: ((String, DeclineReason?) async throws -> InboxItem)?
    var onAnswerReservation: ((String, ReservationAnswer) async throws -> InboxItem)?
    func select(_ id: String, offerId: String, key: String) async throws -> ServiceRequest {
        try await XCTUnwrap(onSelect)(id, offerId, key)
    }
    func inbox() async throws -> ProviderInbox? { try await XCTUnwrap(onInbox)() }
    func decline(_ matchId: String, reason: DeclineReason?) async throws -> InboxItem { try await XCTUnwrap(onDecline)(matchId, reason) }
    func sendOffer(_ requestId: String, _ body: ProviderOfferCreate, key: String) async throws -> ServiceOffer {
        try await XCTUnwrap(onSendOffer)(requestId, body, key)
    }
    func answerReservation(_ matchId: String, _ answer: ReservationAnswer) async throws -> InboxItem {
        try await XCTUnwrap(onAnswerReservation)(matchId, answer)
    }
}

extension RequestTests {
    func testReputationKeepsNewSkillsSeparateAndRejectsInvalidBadges() throws {
        func read(_ text: String) throws -> ReputationV2 {
            try PlugJSON.decoder.decode(ReputationV2.self, from: Data(text.utf8)).validated()
        }
        let sample = """
        {"version":"v2","updated_at":"2026-12-13T00:00:00Z","verified":true,
         "overall":{"state":"scored","completed_jobs":25,"value":85},
         "skills":{"hair_care":{"state":"too_new","completed_jobs":4,"value":null}}}
        """
        XCTAssertEqual(try read(sample).skills["hair_care"]?.state, .tooNew)
        for (from, to) in [("85", "84"), ("25", "24"), ("too_new", "new"),
                           ("null", "0"), ("v2", "v1"), (#","value":null"#, "")] {
            XCTAssertThrowsError(try read(sample.replacingOccurrences(of: from, with: to)))
        }
    }
}

extension RequestTests {
    func testJobRatingUsesTheBookingAndRecoversTheReceipt() async throws {
        let service = try await liveService()
        let key = UUID().uuidString
        TestTransport.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/requests/req_demo/rating")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), request.httpMethod == "POST" ? key : nil)
            return (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])),
                Data(#"{"rating_id":"rat_demo","status":"submitted"}"#.utf8))
        }
        let submitted = try await service.rate("req_demo", body: JobRating(score: 0, review: nil), key: key)
        let recovered = try await service.rating("req_demo")
        XCTAssertEqual(submitted, recovered)
        XCTAssertThrowsError(try RatingReceipt(ratingId: "usr_fake", status: .submitted).validated())
    }
}

extension RequestTests {
    func testOlderReviewsUseTheLastDisplayedRatingAndRejectRepeats() async throws {
        let client = try await liveService()
        TestTransport.handler = { request in
            let url = try XCTUnwrap(request.url)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first { $0.name == "limit" }?.value, "11")
            XCTAssertEqual(items.first { $0.name == "cursor" }?.value, "rat_last")
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]))
            return (response, Data(#"[{"rating_id":"rat_last","score":55,"status":"published","can_dispute":true,"submitted_at":"2026-12-13T00:00:00Z"}]"#.utf8))
        }
        do {
            _ = try await client.providerReviews(after: "rat_last")
            XCTFail("A page cannot repeat its cursor")
        } catch let error as APIError { XCTAssertEqual(error.code, "internal_error") }
    }

    func testProviderCanDisputeOnlyPublishedRatings() async throws {
        let client = try await liveService()
        let key = UUID().uuidString
        TestTransport.handler = { request in
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"]))
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url?.path, "/v1/ratings/rat_demo/disputes")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), key)
                return (response, Data(#"{"case_id":"case_test","status":"received"}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/v1/providers/me/ratings")
            return (response, Data(#"[{"rating_id":"rat_demo","score":55,"status":"published","can_dispute":true,"submitted_at":"2026-12-13T00:00:00Z"}]"#.utf8))
        }
        let reviews = try await client.providerReviews()
        let first = try XCTUnwrap(reviews.first)
        try await client.dispute(first, reason: "Wrong booking", key: key)
        let held = ProviderReview(ratingId: first.id, score: 55, review: nil, status: .held,
                                  canDispute: false, submittedAt: first.submittedAt)
        do {
            try await client.dispute(held, reason: "Again", key: key)
            XCTFail("A held rating cannot be disputed again")
        } catch let error as APIError { XCTAssertEqual(error.code, "internal_error") }
    }
}

// Contract 0.16.0: earlier asks in Activity.
extension RequestTests {
    private func reply(_ request: URLRequest, _ status: Int, _ body: Data) throws -> (HTTPURLResponse, Data) {
        (try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])), body)
    }
    private func askList(_ name: String) throws -> AskList {
        try PlugJSON.decoder.decode(AskList.self, from: fixture("asks.list", name))
    }

    func testAskHistorySendsScopeAndCursorAndMapsEveryKind() async throws {
        var queries: [String?] = []
        let pages = ["active": try fixture("asks.list", "success"), "past": try fixture("asks.list", "past"),
                     "canceled": try fixture("asks.list", "canceled")]
        TestTransport.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/asks")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pat_test")
            let query = try XCTUnwrap(request.url?.query)
            queries.append(query)
            let scope = try XCTUnwrap(pages.keys.first { query.hasPrefix("scope=" + $0) })
            return try self.reply(request, 200, XCTUnwrap(pages[scope]))
        }
        let service = try await liveService()
        let active = try await service.asks(scope: .active)
        XCTAssertEqual(active.items.map(\.state.title), ["Needs your answer", "Review offers", "No verified answer"])
        XCTAssertEqual(active.items.map(\.askType), [nil, .serviceRequest, .placeQuestion])
        XCTAssertEqual(active.nextCursor, active.items.last?.askId)
        let past = try await service.asks(scope: .past, after: "ask_older")
        XCTAssertEqual(past.items.map(\.state.title), ["Expired", "Replies received", "Expired"])
        XCTAssertEqual(past.items.map(\.askType), [.serviceRequest, .placeQuestion, nil])
        XCTAssertNil(past.nextCursor)
        let canceled = try await service.asks(scope: .canceled)
        XCTAssertEqual(canceled.items.map(\.state.title), ["Ask stopped"])
        XCTAssertEqual(queries, ["scope=active", "scope=past&cursor=ask_older", "scope=canceled"])
    }

    func testAskHistoryRejectsRowsTheContractDoesNotAllow() throws {
        let active = try askList("success")
        let past = try askList("past")
        XCTAssertNoThrow(try active.validated(scope: .active))
        XCTAssertThrowsError(try active.validated(scope: .past))
        XCTAssertThrowsError(try past.validated(scope: .active))
        XCTAssertThrowsError(try past.validated(scope: .canceled))
        let row = try XCTUnwrap(active.items.last)
        XCTAssertThrowsError(try AskList(items: [row, row]).validated(scope: .active))
        XCTAssertThrowsError(try AskList(items: [row], nextCursor: "ask_wrong").validated(scope: .active))
        XCTAssertThrowsError(try AskList(items: [], nextCursor: row.askId).validated(scope: .active))
        XCTAssertThrowsError(try AskList(items: [row]).validated(scope: .active, after: row.askId))
        XCTAssertThrowsError(try AskList(items: Array(repeating: row, count: 21)).validated(scope: .active))
        for bad in [AskSummary(askId: "req_1", askType: .serviceRequest, text: "Barber", state: .ranked, createdAt: Date()),
                    AskSummary(askId: "ask_1", askType: .serviceRequest, text: "Barber", state: .unknown, createdAt: Date()),
                    AskSummary(askId: "ask_1", askType: .placeQuestion, text: "Line?", state: .ranked, createdAt: Date()),
                    AskSummary(askId: "ask_1", askType: nil, text: "Something", state: .ranked, createdAt: Date()),
                    AskSummary(askId: "ask_1", askType: nil, text: "Something", state: .expired, createdAt: Date())] {
            XCTAssertThrowsError(try AskList(items: [bad]).validated(scope: .active))
        }
    }

    func testRecentAsksPagesAndKeepsEarlierRowsWhenAPageFails() async throws {
        let service = try await liveService()
        let first = try fixture("asks.list", "success")
        let failure = try fixture("asks.list", "transient-error")
        let last = Data(#"{"items":[{"ask_id":"ask_oldest","ask_type":null,"text":"Something","state":"draft","created_at":"2026-10-01T10:00:00Z"}]}"#.utf8)
        var pageStatus = 500
        TestTransport.handler = { request in
            guard request.url?.query?.contains("cursor=") == true else { return try self.reply(request, 200, first) }
            return try self.reply(request, pageStatus, pageStatus == 200 ? last : failure)
        }
        let recent = RecentAsks()
        XCTAssertFalse(recent.isEmpty, "Nothing is known before the first read")
        await recent.load(service, scope: .active)
        XCTAssertEqual(recent.items?.count, 3)
        await recent.load(service, scope: .active, append: true)
        XCTAssertTrue(recent.pageFailed)
        XCTAssertFalse(recent.failed)
        XCTAssertEqual(recent.items?.count, 3)
        XCTAssertNotNil(recent.nextCursor)
        pageStatus = 200
        await recent.load(service, scope: .active, append: true)
        XCTAssertEqual(recent.items?.count, 4)
        XCTAssertEqual(recent.items?.last?.askId, "ask_oldest")
        XCTAssertNil(recent.nextCursor)
        XCTAssertFalse(recent.pageFailed)
        XCTAssertFalse(recent.loading)
    }

    func testRecentAsksNeverCallsAFailureEmptyAndDropsRowsWhenTheSessionEnds() async throws {
        let service = try await liveService()
        var answer: (Int, Data) = (500, try fixture("asks.list", "transient-error"))
        TestTransport.handler = { request in try self.reply(request, answer.0, answer.1) }
        let recent = RecentAsks()
        await recent.load(service, scope: .past)
        XCTAssertTrue(recent.failed)
        XCTAssertFalse(recent.isEmpty)
        answer = (200, try fixture("asks.list", "empty"))
        await recent.load(service, scope: .past)
        XCTAssertTrue(recent.isEmpty)
        answer = (200, try fixture("asks.list", "past"))
        await recent.load(service, scope: .past)
        XCTAssertEqual(recent.items?.count, 3)
        // Changing segment drops the read in flight, so it cannot land under the wrong heading.
        let late = Task { await recent.load(service, scope: .past) }
        await Task.yield()
        recent.reset()
        await late.value
        XCTAssertNil(recent.items)
        XCTAssertFalse(recent.loading)
        await recent.load(service, scope: .past)
        TestTransport.handler = { request in
            // The refresh that follows a 401 is refused too: the session is over.
            try self.reply(request, 401, Data(#"{"error":{"code":"unauthenticated","message":"Sign in","request_id":"req_1"}}"#.utf8))
        }
        await recent.load(service, scope: .past)
        XCTAssertTrue(recent.signedOut)
        XCTAssertNil(recent.items)
    }

    func testReopeningAnEarlierAskReadsItFromTheServer() async throws {
        let stored = try PlugJSON.decoder.decode(AskResult.self, from: fixture("asks.get", "answered"))
        let row = AskSummary(askId: stored.askId, askType: .placeQuestion, text: "How long is the line?", state: .answered,
                             createdAt: stored.createdAt)
        var answer: (Int, Data) = (200, try fixture("asks.get", "answered"))
        TestTransport.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/asks/" + stored.askId)
            return try self.reply(request, answer.0, answer.1)
        }
        let service = try await liveService()
        let model = RequestModel(service: service, ask: row)
        model.setActive(false)
        XCTAssertEqual(model.askedText, row.text)
        XCTAssertFalse(model.hasAsk)
        await model.refresh()
        XCTAssertEqual(model.placeQuestion, stored.placeQuestion)
        XCTAssertNil(model.errorMessage)

        answer = (404, try fixture("asks.get", "ownership-denied"))
        let gone = RequestModel(service: service, ask: row)
        gone.setActive(false)
        await gone.refresh()
        XCTAssertNil(gone.askId, "The sheet then says the ask has ended")
        XCTAssertNil(gone.errorMessage)

        answer = (401, try fixture("asks.get", "auth-error"))
        let signedOut = RequestModel(service: service, ask: row)
        signedOut.setActive(false)
        await signedOut.refresh()
        XCTAssertNil(signedOut.askId)
        XCTAssertEqual(signedOut.askedText, "", "The previous account's words must not stay on screen")
        XCTAssertEqual(signedOut.errorMessage, "Your session ended. Sign in again to continue.")
    }

    func testAnUnansweredAskExpiresInActivityAndOnHome() async throws {
        let stored = try PlugJSON.decoder.decode(AskResult.self, from: fixture("asks.create", "clarification"))
        let question = try XCTUnwrap(stored.clarification)
        var elapsed: TimeInterval = 60
        TestTransport.handler = { request in
            if request.httpMethod == "POST" {
                return try self.reply(request, 409, Data(#"{"error":{"code":"conflict","message":"This ask expired. Ask again.","request_id":"req_1","details":[{"field":"clarification_id","code":"not_awaiting_clarification","message":"This ask expired. Ask again."}]}}"#.utf8))
            }
            return try self.reply(request, 200, self.fixture("asks.create", "clarification"))
        }
        let service = try await liveService()
        func open(_ state: AskSummary.State) -> RequestModel {
            let model = RequestModel(service: service, ask: AskSummary(askId: stored.askId, askType: nil, text: "Something",
                                                                      state: state, createdAt: stored.createdAt),
                                     now: { stored.createdAt.addingTimeInterval(elapsed) })
            model.setActive(false)
            return model
        }
        // The server's word holds even when this phone's clock is behind.
        let row = open(.expired)
        XCTAssertTrue(row.askExpired)
        await row.refresh()
        XCTAssertTrue(row.askExpired)
        XCTAssertEqual(row.statusTitle, "Expired")

        let refused = open(.draft)
        await refused.refresh()
        XCTAssertFalse(refused.askExpired)
        XCTAssertEqual(refused.statusTitle, "Needs your answer")
        await refused.answer(try XCTUnwrap(question.options.first).value)
        XCTAssertTrue(refused.askExpired, "A refused answer must not leave the old choices on screen")
        XCTAssertNil(refused.errorMessage)
        XCTAssertFalse(refused.isWorking)
        refused.startAgain()
        XCTAssertFalse(refused.askExpired)
        XCTAssertFalse(refused.hasAsk)

        let held = open(.draft)
        elapsed = RequestModel.askAnswerWindow - 1
        await held.refresh()
        XCTAssertFalse(held.askExpired)
        elapsed = RequestModel.askAnswerWindow
        await held.refresh()
        XCTAssertTrue(held.askExpired)
    }
}
