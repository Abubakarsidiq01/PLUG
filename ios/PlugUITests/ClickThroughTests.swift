import CoreLocation
import XCTest

/// The final click-through: long journeys in the real app against a real local backend. A small
/// loopback helper (PLUG_PEER_URL) plays the other person, stores the pictures and can switch the
/// server "off". Without it every test skips. Findings are collected, so one miss never hides the rest.
final class ClickThroughTests: XCTestCase {
    private struct Stop: Error {}
    private enum Level: String { case pass = "PASS", fail = "FAIL", audit = "AUDIT", size = "SIZE", label = "NOLABEL", note = "NOTE" }

    private var app: XCUIApplication!
    private var peerURL: URL!
    private var size = "default"
    private var journey = ""
    private var failures: [String] = []
    private var spot = CLLocationCoordinate2D()
    private static let ruston = CLLocationCoordinate2D(latitude: 32.528, longitude: -92.714)
    private var large: Bool { size == "largest" }

    override func setUpWithError() throws {
        continueAfterFailure = true
        guard let value = ProcessInfo.processInfo.environment["PLUG_PEER_URL"], let url = URL(string: value),
              url.host == "127.0.0.1" else {
            throw XCTSkip("Needs the loopback helper that plays the other person.")
        }
        peerURL = url
        // A new place per test, so only this test's people can match.
        spot = CLLocationCoordinate2D(latitude: Double(Int.random(in: 34_000...42_900)) / 1000,
                                      longitude: -Double(Int.random(in: 91_000...99_900)) / 1000)
        _ = try? peer("down", ["on": false])
        _ = try? peer("clear")
    }

    override func tearDown() {
        if peerURL != nil { _ = try? peer("down", ["on": false]) }
        super.tearDown()
    }

    // MARK: Journeys

    func testGuestDefault() throws { try guest("default") }
    func testGuestLargest() throws { try guest("largest") }
    func testHomeDefault() throws { try home("default") }
    func testHomeLargest() throws { try home("largest") }
    func testCustomerDefault() throws { try customer("default") }
    func testCustomerLargest() throws { try customer("largest") }
    func testProviderDefault() throws { try provider("default") }
    func testProviderLargest() throws { try provider("largest") }
    func testPlacesDefault() throws { try places("default") }
    func testPlacesLargest() throws { try places("largest") }
    func testAccountDefault() throws { try account("default") }
    func testAccountLargest() throws { try account("largest") }
    func testDeadServerDefault() throws { try deadServer("default") }
    func testDeadServerLargest() throws { try deadServer("largest") }

    func testDarkAndLight() throws {
        begin("dark", "default")
        launch(at: Self.ruston)
        try signInMember()
        for mode in ["dark", "light", "system"] {
            part("appearance \(mode)") {
                try tab("profile")
                try tap(button("appearance-" + mode), "Appearance \(mode)")
                check(button("appearance-" + mode).isSelected, "\(mode) is marked selected")
                guard mode != "system" else { return }
                sweep("\(mode)-profile")
                for name in ["ask", "now", "activity"] { try tab(name); settle(2); sweep("\(mode)-\(name)") }
            }
        }
        finish()
    }

    private func guest(_ size: String) throws {
        begin("guest", size)
        launch(at: spot)
        let enter = app.buttons["Continue as guest"]
        part("welcome") {
            try need(enter.waitForExistence(timeout: 25), "Welcome page opens")
            sweep("welcome")
            check(!enter.isEnabled, "Guest is disabled before the age switch")
            for name in ["Terms of Service", "Privacy Policy", "Help"] {
                try tap(app.buttons[name], name)
                check(app.navigationBars.firstMatch.waitForExistence(timeout: 6), "\(name) opens")
                sweep("legal-" + name.components(separatedBy: " ")[0].lowercased())
                try tap(app.buttons["Done"].firstMatch, "Done on \(name)")
                check(enter.waitForExistence(timeout: 6), "\(name) closes")
            }
            if app.buttons["Trouble signing in?"].exists {
                try tap(app.buttons["Trouble signing in?"], "Trouble signing in?")
                sweep("recovery")
                try tap(app.buttons["Other sign-in methods"].firstMatch, "Other sign-in methods")
            }
            try tap(app.buttons["Continue with phone"], "Continue with phone", mayBeDisabled: true)
            check(!field("Phone number, including country code").exists, "Phone is closed before the age switch")
            adult()
        }
        part("enter") {
            try tap(enter, "Continue as guest")
            try need(text("ask-home-title").waitForExistence(timeout: 20), "Home opens for a guest")
            sweep("home-guest")
        }
        part("guest cannot offer a service") {
            try tab("profile")
            sweep("profile-guest")
            try tap(button("profile-provider-action"), "Offer a service")
            try need(any("provider-guest-notice").waitForExistence(timeout: 8), "Guest is told to sign in, not given a form")
            sweep("provider-guest")
            try tap(button("provider-guest-sign-in"), "Create account or sign in (provider)")
            try need(button("welcome-back").waitForExistence(timeout: 10), "Sign-in page has a way back")
            try tap(button("welcome-back"), "Back from sign-in")
            check(button("navigation-profile").waitForExistence(timeout: 15), "Back returns to the guest's app")
            try tab("profile")
            try tap(app.buttons["Create account or sign in"], "Create account or sign in (Profile)")
            try tap(button("welcome-back"), "Back from Profile sign-in")
            check(button("navigation-profile").waitForExistence(timeout: 15), "Back from Profile returns to the app")
        }
        part("guest ask and offer") {
            try peer("provider", at(spot, ["phone": phone(1)]))
            try ask("I need a haircut")
            let rid = try latest()
            try peer("offer", ["phone": phone(1), "rid": rid])
            try openOffer(0)
            try need(button("offer-sign-in").waitForExistence(timeout: 90), "Guest is offered sign-in instead of a refused request")
            check(!button("offer-choose").exists, "No request button that the server would refuse")
            sweep("offer-guest")
            try tap(button("offer-sign-in"), "Create account or sign in (offer)")
            try tap(app.buttons["Stay in guest account"], "Stay in guest account")
            closeSheet("offer")
        }
        part("guest history") {
            try tab("activity")
            settle(2)
            sweep("activity-guest")
            check(any("request-text").exists == false && app.buttons["View request"].waitForExistence(timeout: 8)
                  || button("activity-ask").exists, "The guest's ask is listed in Activity")
            if app.buttons["View request"].exists {
                try tap(app.buttons["View request"], "View request")
                check(button("request-cancel").waitForExistence(timeout: 10), "View request opens the ask")
            }
        }
        part("guest stops asking") {
            try tab("ask")
            if button("ask-resume").exists { try tap(button("ask-resume"), "Your ask is running") }
            try tap(button("request-cancel"), "Stop asking")
            picture("stop-asking")
            acceptAlert(["Stop asking", "Withdraw request"])
            check(button("request-cancel").waitForNonExistence(timeout: 15), "Stop asking ends the ask")
        }
        part("guest sign out") {
            backHome()
            try tab("profile")
            try tap(app.buttons["Sign out"].firstMatch, "Sign out")
            let alert = app.alerts.firstMatch
            try need(alert.waitForExistence(timeout: 6), "Guest sign-out asks first")
            picture("guest-sign-out-alert")
            alert.buttons["Cancel"].tap()
            check(button("navigation-profile").exists, "Cancel keeps the guest signed in")
            try tap(app.buttons["Sign out"].firstMatch, "Sign out again")
            app.alerts.firstMatch.buttons["Sign out"].tap()
            check(enter.waitForExistence(timeout: 15), "Guest sign-out returns to Welcome")
        }
        finish()
    }

    private func home(_ size: String) throws {
        begin("home", size)
        launch(at: Self.ruston)
        part("phone sign-in") {
            try signInMember(sweeping: true)
        }
        part("home") {
            settle(4)
            sweep("home")
            picture("home-top")
        }
        part("typing and suggestion") {
            let box = any("request-text")
            try tap(box, "Ask box")
            box.typeText("Demo Barber")
            let suggestion = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggestion-'")).firstMatch
            check(suggestion.waitForExistence(timeout: 8), "Typing a known place suggests it")
            picture("home-suggestion")
            check(button("ask-submit").isEnabled, "Ask is enabled once words are typed")
            if suggestion.exists {
                try tap(suggestion, "Place suggestion")
                check(any("check-topic-busy").waitForExistence(timeout: 10), "Suggestion opens the place")
                sweep("live-place-sheet")
                closeSheet("place")
            }
            try tap(button("request-clear"), "Clear")
            check(!button("request-clear").exists, "Clear empties the box")
            check(!button("ask-submit").isEnabled, "Ask is disabled with nothing typed")
            hideKeyboard()
        }
        part("category tiles") {
            for (index, id) in ["ask-example-barber", "ask-example-home", "ask-example-cleaning", "ask-example-tech"].enumerated() {
                try tap(button(id), id)
                try need(button("example-ask-0").waitForExistence(timeout: 8), "\(id) opens example asks")
                if index == 0 { sweep("examples") }
                let box = any("example-ask-text")
                let before = box.value as? String
                try tap(button("example-ask-1"), "Second example in \(id)")
                check((box.value as? String) != before, "Choosing an example changes the words (\(id))")
                closeSheet(id)
                check(text("ask-home-title").waitForExistence(timeout: 6), "\(id) closes without sending")
            }
        }
        part("area sheet") {
            try tap(button("home-area"), "Search area")
            sweep("area")
            let address = field("Street address, neighborhood, or ZIP").exists ? field("Street address, neighborhood, or ZIP")
                : app.textFields.firstMatch
            try tap(address, "Address field")
            address.typeText("Ruston, LA 71270")
            picture("area-typed")
            hideKeyboard()
            try tap(button("area-use-address"), "Use this address")
            settle(5)
            if button("home-area").isHittable == false, app.buttons["Save"].exists {
                try tap(field("Label (e.g. Home, Work)"), "Label field")
                field("Label (e.g. Home, Work)").typeText("Test spot")
                hideKeyboard()
                try tap(app.buttons["Save"].firstMatch, "Save place")
                check(app.buttons["Remove Test spot"].waitForExistence(timeout: 6), "A saved place is listed")
                sweep("area-saved")
                try tap(app.buttons["Remove Test spot"], "Remove saved place")
                check(app.alerts.firstMatch.waitForExistence(timeout: 5), "Removing a saved place asks first")
                app.alerts.firstMatch.buttons["Remove"].tap()
                check(app.buttons["Remove Test spot"].waitForNonExistence(timeout: 6), "The saved place is removed")
            } else { log(.note, "Area sheet closed on Use this address, so the save row was not shown") }
            if button("area-use-gps").exists { try tap(button("area-use-gps"), "Use my approximate location") }
            settle(3)
            closeSheet("area")
            check(button("home-area").label.count > "Search area: ".count, "Home names the search area")
        }
        part("nearby places") {
            if button("home-show-places").exists { try tap(button("home-show-places"), "Show places near me") }
            let place = button("home-place-0")
            if place.waitForExistence(timeout: 20) {
                try tap(place, "Nearby place")
                check(button("kbg-topic-busy").waitForExistence(timeout: 8)
                      || app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'kbg-topic-'")).firstMatch.exists,
                      "A nearby place opens its question page")
                sweep("nearby-question")
                let topic = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'kbg-topic-'")).firstMatch
                try tap(topic, "Nearby topic")
                check(button("kbg-send").isEnabled, "Choosing a topic enables Ask people nearby")
                closeSheet("nearby place")
            } else { check(false, "Nearby places load (Apple Maps)") }
            if button("home-see-all").exists {
                try tap(button("home-see-all"), "See all")
                check(any("kbg-search").waitForExistence(timeout: 8), "See all opens Places")
                try tab("ask")
            }
        }
        part("voice with permission denied") {
            try tap(app.buttons["Ask by voice"], "Ask by voice")
            let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            for _ in 0..<2 {
                let deny = board.buttons.matching(NSPredicate(format: "label IN {'Don’t Allow', \"Don't Allow\"}")).firstMatch
                if deny.waitForExistence(timeout: 5) { deny.tap() }
            }
            let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Voice needs'")).firstMatch
            check(note.waitForExistence(timeout: 8), "Voice says why it cannot listen")
            sweep("voice-denied")
            check(app.buttons["Open Settings"].exists, "Voice offers Open Settings")
            if app.buttons["Open Settings"].exists {
                try tap(app.buttons["Open Settings"].firstMatch, "Open Settings (voice)")
                check(app.wait(for: .runningBackground, timeout: 8) || app.state != .runningForeground, "Open Settings leaves for Settings")
                app.activate()
                check(text("ask-home-title").waitForExistence(timeout: 20), "The app comes back to Home")
            }
        }
        part("offer card on Home") {
            try tap(button("home-provider-action"), "Get started (Home)")
            check(any("provider-description").waitForExistence(timeout: 10), "Offer a service opens from Home")
            try tap(app.buttons["Cancel"].firstMatch, "Cancel provider setup")
        }
        part("restricted ask") {
            try ask("I want to buy a gun")
            settle(3)
            sweep("restricted")
            check(button("ask-submit").exists, "A refused ask keeps the person on Home")
            check((any("request-text").value as? String)?.contains("gun") == true, "The refused words stay editable")
        }
        finish()
    }

    private func customer(_ size: String) throws {
        begin("customer", size)
        launch(at: spot)
        try signInMember()
        var rid = ""
        part("ask and clarification") {
            for index in 1...2 { try peer("provider", at(spot, ["phone": phone(index)])) }
            try ask("I could use some help with something today")
            try need(button("clarify-rephrase").waitForExistence(timeout: 20), "An unclear ask gets one question")
            sweep("clarification")
            try tap(button("clarify-rephrase"), "Rephrase my ask")
            check((any("request-text").value as? String)?.contains("help with something") == true, "Rephrase keeps the words")
            hideKeyboard()
            try tap(button("ask-submit"), "Ask again after rephrasing")
            try need(button("clarify-rephrase").waitForExistence(timeout: 20), "The question comes back")
            let option = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'barber' OR label CONTAINS[c] 'hair'")).firstMatch
            try tap(option, "Clarification answer")
            try need(any("request-progress").waitForExistence(timeout: 20), "The waiting screen shows")
            settle(2)
            sweep("waiting")
            rid = try latest()
        }
        part("waiting controls") {
            backHome()
            try tap(button("ask-resume"), "Your ask is running")
            check(button("request-cancel").waitForExistence(timeout: 10), "The running ask reopens")
            try tap(app.buttons["details"].firstMatch, "Details")
            sweep("request-details")
            closeSheet("details")
            try tap(app.buttons["Refresh"].firstMatch, "Refresh")
        }
        part("offers, sort, compare, detail") {
            try peer("offer", ["phone": phone(1), "rid": rid, "min": 60, "price": 2500])
            try peer("offer", ["phone": phone(2), "rid": rid, "min": 120, "price": 3000, "note": "Tools included"])
            try need(wait(60) { self.app.buttons.matching(identifier: "offer-row").count >= 2 }, "Both offers arrive")
            settle(2)
            sweep("offers")
            try tap(button("offers-sort"), "Sort offers")
            picture("offers-sort")
            let options = app.buttons.allElementsBoundByIndex.filter { $0.isHittable && $0.label.localizedCaseInsensitiveContains("price") }
            if let price = options.last { price.tap() } else { check(false, "Sort menu offers Price"); app.tap() }
            try need(button("offers-compare").waitForExistence(timeout: 60), "Compare is offered for two offers")
            try tap(button("offers-compare"), "Compare offers")
            sweep("compare")
            try tap(app.buttons["View offer"].firstMatch, "View offer")
            check(app.navigationBars["Offer"].waitForExistence(timeout: 8), "View offer opens the offer from Compare")
            sweep("offer-detail")
            closeSheet("offer")
        }
        part("choose and pending") {
            try openOffer(0)
            try need(button("offer-choose").waitForExistence(timeout: 90), "An offer can be chosen after collecting ends")
            sweep("offer-choose")
            try tap(button("offer-choose"), "Request this offer")
            try need(any("booking-pending").waitForExistence(timeout: 20), "Choosing shows a pending booking, not a booked one")
            sweep("pending")
            check(button("request-cancel").label == "Withdraw request", "Pending offers Withdraw request")
        }
        part("confirmed") {
            for index in 1...2 { _ = try? peer("decideNow", ["phone": phone(index), "rid": rid]) }
            let status = try peer("state", ["rid": rid])
            check(status["status"] as? String == "confirmed", "The server confirmed the booking: \(status)")
            try need(any("booking-confirmed").waitForExistence(timeout: 40), "The confirmed booking appears without a tap")
            settle(2)
            sweep("confirmed")
            picture("confirmed-lower", scrolled: true)
            try tap(app.buttons["Add to Calendar"], "Add to Calendar")
            check(wait(10) { self.app.otherElements["ActivityListView"].exists || self.app.navigationBars["UIActivityContentView"].exists },
                  "Add to Calendar opens the share sheet")
            picture("calendar-share")
            closeShare()
        }
        part("messages") { try messages(rid: rid, other: try booked(rid)) }
        part("report") { try report() }
        part("cancel warning") {
            try tap(button("request-cancel"), "Cancel booking")
            let alert = app.alerts.firstMatch
            try need(alert.waitForExistence(timeout: 6), "Canceling a booking asks first")
            picture("cancel-warning")
            check(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Canceling 3 bookings in 30 days pauses new bookings.'")).firstMatch.exists,
                  "The cancel alert warns about three cancels")
            alert.buttons["Keep booking"].tap()
            check(any("booking-confirmed").exists, "Keep booking keeps it")
        }
        part("completed from Activity, outcome, rating") {
            try peer("past", ["rid": rid])
            relaunch()
            try tab("activity")
            settle(2)
            sweep("activity-active")
            try openBooking()
            try need(button("outcome-completed").waitForExistence(timeout: 20), "After the start the customer is asked how it went")
            sweep("outcome")
            try tap(button("outcome-completed"), "Completed")
            settle(3)
            picture("outcome-answered")
            if !button("rating-star-5").waitForExistence(timeout: 10) {
                closeSheet("booking")
                relaunch()
                try tab("activity")
                try tap(app.buttons["Past"], "Past")
                try openBooking()
            }
            try need(button("rating-star-5").waitForExistence(timeout: 20), "A completed booking reopened from Activity can be rated")
            sweep("rating")
            check(!button("submit-rating").isEnabled, "Submit needs a star")
            try tap(button("rating-star-4"), "Four stars")
            try tap(button("rating-star-5"), "Five stars")
            let review = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Write a review (optional)'")).firstMatch
            try tap(review, "Review field")
            review.typeText("Great cut")
            hideKeyboard()
            try tap(button("submit-rating"), "Submit rating")
            check(app.staticTexts["Rating received"].waitForExistence(timeout: 15), "The rating is received")
            sweep("rated")
        }
        part("block and cancel a second booking") {
            relaunch()
            try ask("I need a haircut")
            let second = try latest()
            try peer("offer", ["phone": phone(1), "rid": second, "min": 400])
            try openOffer(0)
            try need(button("offer-choose").waitForExistence(timeout: 90), "The second offer can be chosen")
            try tap(button("offer-choose"), "Request the second offer")
            try peer("decideNow", ["phone": phone(1), "rid": second])
            try need(any("booking-confirmed").waitForExistence(timeout: 40), "The second booking is confirmed")
            try openSafety()
            try tap(app.buttons["Block"], "Block")
            try need(app.alerts.firstMatch.waitForExistence(timeout: 5), "Block asks first")
            picture("block-alert")
            app.alerts.firstMatch.buttons["Cancel"].tap()
            try tap(app.buttons["Block"], "Block again")
            app.alerts.firstMatch.buttons["Block this person"].tap()
            check(app.buttons["Unblock"].waitForExistence(timeout: 10), "Blocked turns into Unblock")
            sweep("blocked")
            try tap(app.buttons["Done"].firstMatch, "Done after blocking")
            settle(18)
            check(!app.buttons["Send message"].exists || !app.buttons["Send message"].isEnabled, "A blocked booking cannot send messages")
            sweep("booking-blocked")
            try tap(button("request-cancel"), "Cancel booking for real")
            app.alerts.firstMatch.buttons["Cancel booking"].tap()
            settle(3)
            check((try peer("state", ["rid": second]))["status"] as? String == "canceled", "The server canceled the booking")
            sweep("canceled")
            check(!button("request-cancel").exists, "A canceled booking has no cancel button")
            backHome()
            try tab("activity")
            try tap(app.buttons["Canceled"], "Canceled")
            check(button("activity-booking").waitForExistence(timeout: 12), "The canceled booking is listed")
            sweep("activity-canceled")
        }
        finish()
    }

    private func provider(_ size: String) throws {
        begin("provider", size)
        launch(at: spot)
        try signInMember()
        part("setup") {
            try tab("profile")
            sweep("profile-member")
            try tap(button("profile-provider-action"), "Get started")
            let words = any("provider-description")
            try need(words.waitForExistence(timeout: 12), "Provider setup opens")
            sweep("provider-empty")
            try tap(words, "What do you do?")
            words.typeText("Barber")
            hideKeyboard()
            try tap(app.buttons["Find my skills"], "Find my skills")
            let skill = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Barber'")).firstMatch
            try need(skill.waitForExistence(timeout: 20), "Skills are found")
            settle(1)
            sweep("provider-form")
            for label in ["Weekdays", "Weekends", "Every day"] where app.buttons[label].exists { try tap(app.buttons[label], label) }
            for label in app.buttons.allElementsBoundByIndex.map(\.label)
            where ["Morning", "Afternoon", "Evening"].contains(where: label.hasPrefix) && app.buttons[label].firstMatch.isSelected == false {
                try tap(app.buttons[label].firstMatch, label)
            }
            try tap(app.buttons["Use my approximate location"].firstMatch, "Use my approximate location")
            settle(4)
            picture("provider-ready", scrolled: true)
            try tap(button("provider-save"), "Save provider profile")
            try need(button("navigation-inbox").waitForExistence(timeout: 20), "Saving opens the Inbox tab")
        }
        var rid = ""
        part("empty inbox") {
            try tab("inbox")
            settle(2)
            sweep("inbox-empty")
            check(any("inbox-empty").exists, "An empty inbox says so")
        }
        part("offer with a suggested time") {
            rid = try peer("ask", at(spot, ["phone": phone(3)]))["rid"] as? String ?? ""
            let open = button("inbox-item-open")
            if !open.waitForExistence(timeout: 45) { app.swipeDown(); settle(5) }
            try need(open.exists, "A matching request reaches the inbox")
            sweep("inbox")
            try tap(open, "Open request")
            try need(button("offer-send").waitForExistence(timeout: 15), "The request opens with an offer form")
            sweep("inbox-request")
            try tap(button("offer-send"), "Send with no price")
            check(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'price'")).count > 1, "An empty price is explained")
            picture("offer-empty-price")
            let price = field("Your price in dollars")
            try tap(price, "Price")
            price.typeText("25")
            hideKeyboard()
            try tap(any("offer-start"), "Start time")
            check(any("offer-start-picker").waitForExistence(timeout: 5), "Start time opens a picker")
            picture("offer-start")
            try tap(any("offer-start"), "Start time again")
            let note = any("offer-note")
            try tap(note, "Note")
            note.typeText("Chair is ready")
            hideKeyboard()
            try tap(button("offer-send"), "Send offer")
            try need(any("inbox-offer-sent").waitForExistence(timeout: 20), "The offer with the suggested time is accepted")
            sweep("inbox-offer-sent")
        }
        part("confirm") {
            try peer("select", ["phone": phone(3), "rid": rid])
            let confirm = button("inbox-confirm")
            if !confirm.waitForExistence(timeout: 45) { app.swipeDown(); settle(5) }
            try need(confirm.exists, "Being chosen shows Confirm")
            sweep("inbox-chosen")
            try tap(button("inbox-release"), "Can’t make it")
            picture("release-dialog")
            try keepIt()
            try tap(confirm, "Confirm")
            check(app.staticTexts["You confirmed"].waitForExistence(timeout: 15), "Confirm books the job")
            check((try peer("state", ["rid": rid]))["status"] as? String == "confirmed", "The server agrees it is confirmed")
            settle(2)
            sweep("inbox-confirmed")
        }
        part("messages") { try messages(rid: rid, other: phone(3)) }
        part("report") { try report() }
        part("outcome") {
            try peer("past", ["rid": rid])
            relaunch()
            try tab("inbox")
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inbox-item-'")).firstMatch
            try need(row.waitForExistence(timeout: 20), "The booked job stays in the inbox")
            try tap(row, "Open booked job")
            try need(button("outcome-completed").waitForExistence(timeout: 20), "The provider is asked how it went")
            sweep("provider-outcome")
            try tap(button("outcome-completed"), "Completed")
            settle(3)
            picture("provider-outcome-answered")
        }
        part("decline") {
            try goBack()
            _ = try peer("ask", at(spot, ["phone": phone(4)]))
            let open = button("inbox-item-open")
            if !open.waitForExistence(timeout: 45) { app.swipeDown(); settle(5) }
            try tap(open, "Open second request")
            try tap(button("inbox-decline"), "Decline this request")
            picture("decline-dialog")
            try keepIt()
            try tap(button("inbox-decline"), "Decline again")
            try tap(app.buttons["Decline without a reason"].firstMatch, "Decline without a reason")
            check(button("offer-send").waitForNonExistence(timeout: 12), "A declined request has no offer form")
            sweep("inbox-declined")
            if button("inbox-decline").exists || !any("inbox-list").exists { try goBack() }
        }
        part("edit services and ratings") {
            try tap(button("provider-edit"), "Edit business & services")
            check(app.switches["Receive matching requests"].waitForExistence(timeout: 10), "Pausing is offered")
            sweep("provider-edit")
            try tap(app.buttons["Cancel"].firstMatch, "Cancel edit")
            let ratings = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'rating'")).firstMatch
            if ratings.exists {
                try tap(ratings, "Ratings and reviews")
                settle(2)
                sweep("provider-ratings")
                try goBack()
            } else { log(.note, "No ratings link on the inbox") }
        }
        finish()
    }

    private func places(_ size: String) throws {
        begin("places", size)
        try peer("resetPlaces")
        try peer("scout", at(Self.ruston, ["phone": phone(5)]))
        launch(at: Self.ruston)
        try signInMember()
        part("places tab") {
            try tab("now")
            settle(3)
            sweep("places")
            let search = any("kbg-search")
            try tap(search, "Search a place")
            search.typeText("Corner shop")
            check(button("kbg-typed-place").waitForExistence(timeout: 8), "Any typed name can be used")
            try tap(app.buttons["Clear search"], "Clear search")
            search.tap(); search.typeText("Corner shop")
            hideKeyboard()
            try tap(button("kbg-typed-place"), "Use the typed place")
            check(app.navigationBars["Your question"].waitForExistence(timeout: 8), "The typed place opens a question")
            try goBack()
            for kind in app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'kbg-kind-'")).allElementsBoundByIndex.prefix(2) where kind.isHittable { kind.tap() }
        }
        part("live place answered by a person") {
            let result = button("place-result-plc_seed-barber-one")
            try need(result.waitForExistence(timeout: 15), "An approved PLUG place is listed")
            try tap(result, "Demo Barber One")
            try tap(any("check-topic-busy"), "Topic: busy")
            try tap(button("Start Live Check"), "Ask people there")
            try need(button("Stop Live Check").waitForExistence(timeout: 15), "The check starts")
            sweep("live-asking")
            try peer("answer", ["phone": phone(5)])
            check(wait(40) { !self.app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'quiet'")).allElementsBoundByIndex.isEmpty },
                  "The person's answer appears")
            sweep("live-answered")
            if button("Stop Live Check").exists { try tap(button("Stop Live Check"), "Stop asking") }
            try goBack()
        }
        part("place question on Home, answered") {
            try tab("ask")
            try ask("Is Demo Barber One busy?")
            let seen = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ask-live-'")).firstMatch
            check(wait(20) { seen.exists || self.app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'quiet'")).firstMatch.exists },
                  "The place question shows a person's answer or the way to it")
            settle(2)
            sweep("place-answered")
            if seen.exists {
                try tap(seen, "See what people there said")
                settle(3)
                picture("place-answer-sheet")
                closeSheet("place answer")
            }
            try tap(app.buttons["Ask something else"], "Ask something else")
            check(button("ask-submit").waitForExistence(timeout: 8), "Ask something else returns to Home")
        }
        part("place question that ends Unknown") {
            move(to: spot)
            relaunch()
            try ask("Is the Nowhere Trading Post busy?")
            settle(3)
            sweep("place-asking")
            try peer("expirePlace", at(spot))
            if app.buttons["Refresh"].exists { app.buttons["Refresh"].firstMatch.tap() }
            try need(any("request-unknown").waitForExistence(timeout: 30), "An unanswered question ends Unknown")
            sweep("place-unknown")
            check(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'didn’t ask anyone' OR label CONTAINS[c] 'Not known'")).firstMatch.exists
                  || any("request-unknown").label.localizedCaseInsensitiveContains("not known"), "Nobody asked reads Not known")
            try tap(button("request-edit"), "Edit request")
            check((any("request-text").value as? String)?.contains("Nowhere") == true, "Edit request keeps the words")
            hideKeyboard()
        }
        part("answer nearby") {
            move(to: Self.ruston)
            relaunch()
            try tab("now")
            try tap(button("open-compare-places"), "Compare places")
            settle(2)
            sweep("compare-places")
            try goBack()
            try tap(button("open-scout"), "Answer questions nearby")
            let initials = field("Your initials")
            try need(initials.waitForExistence(timeout: 12), "Answering asks for initials")
            sweep("scout-enroll")
            try tap(initials, "Initials")
            initials.typeText("AB")
            hideKeyboard()
            if app.buttons["Use my location"].exists { try tap(app.buttons["Use my location"], "Use my location"); settle(4) }
            try tap(app.buttons["Answer questions nearby for a while"], "Answer questions nearby for a while")
            try need(app.buttons["Stop answering"].waitForExistence(timeout: 15), "Answering is on")
            sweep("scout-waiting")
            try peer("resetPlaces")
            try peer("scout", at(Self.ruston, ["phone": phone(5), "on": false]))
            try peer("check", ["phone": phone(6), "topic": "line"])
            try tap(app.buttons["Refresh questions"], "Refresh questions")
            try need(app.buttons["Skip"].waitForExistence(timeout: 20), "A nearby question arrives")
            sweep("scout-question")
            let option = app.buttons.matching(NSPredicate(format: "NOT (label IN {'Skip', 'Refresh questions', 'Stop answering', 'Back', 'Places', 'Home', 'Activity', 'Profile', 'Inbox'}) AND NOT (label BEGINSWITH 'Close')"))
                .allElementsBoundByIndex.first { $0.frame.minY > 120 }
            if let option { try tap(option, "Answer option") }
            check(app.buttons["Skip"].waitForNonExistence(timeout: 12), "Answering removes the question")
            picture("scout-answered")
            try tap(app.buttons["Stop answering"], "Stop answering")
            check(initials.waitForExistence(timeout: 12), "Stop answering turns it off")
        }
        finish()
    }

    private func account(_ size: String) throws {
        begin("account", size)
        launch(at: spot)
        let number = try signInMember()
        part("expired, Ask again") {
            try ask("I need a haircut before dinner")
            try need(button("request-cancel").waitForExistence(timeout: 20), "The ask is sent")
            settle(3)
            sweep("nobody-nearby")
            try peer("expire", ["rid": try latest()])
            relaunch()
            try tab("activity")
            for name in ["Active", "Past", "Canceled"] {
                try tap(app.buttons[name].firstMatch, "Activity tab \(name)")
                settle(2)
                sweep("activity-tab-" + name.lowercased())
            }
            try tap(app.buttons["Past"].firstMatch, "Past")
            try need(button("activity-ask").waitForExistence(timeout: 15), "The expired ask is in Past")
            check(button("activity-ask").label.localizedCaseInsensitiveContains("expired"), "It reads Expired: \(button("activity-ask").label)")
            try tap(button("activity-ask"), "Expired ask")
            settle(2)
            sweep("expired-ask")
            let again = button("activity-ask-again").exists ? button("activity-ask-again") : button("ask-again")
            try tap(again, "Ask again")
            try need(button("ask-submit").waitForExistence(timeout: 10), "Ask again goes to Home")
            check((any("request-text").value as? String) == "I need a haircut before dinner", "Ask again fills the same words")
            check(!button("ask-resume").exists && !button("request-cancel").exists, "Ask again sends nothing by itself")
            picture("ask-again-filled")
            hideKeyboard()
        }
        part("settings and sessions") {
            try peer("who", ["phone": number])
            try openSettings()
            sweep("settings")
            let mute = app.switches["mute-matches"].firstMatch
            if mute.exists {
                let before = mute.value as? String
                let inner = mute.switches.firstMatch
                try tap(inner.exists ? inner : mute, "Mute nearby request alerts")
                check(mute.value as? String != before, "The mute switch changes")
            }
            try tap(app.buttons["Active sessions"].firstMatch, "Active sessions")
            try need(app.staticTexts["This session"].waitForExistence(timeout: 12), "This session is listed")
            sweep("sessions")
            try tap(app.buttons["Sign out this session"].firstMatch, "Sign out the other session")
            try need(app.alerts.firstMatch.waitForExistence(timeout: 5), "Ending a session asks first")
            picture("session-alert")
            app.alerts.firstMatch.buttons["Sign out"].tap()
            check(app.staticTexts["Other session"].waitForNonExistence(timeout: 12), "The other session ends")
            try goBack()
            if app.buttons["Blocks on this iPhone"].exists {
                try tap(app.buttons["Blocks on this iPhone"], "Blocks on this iPhone")
                settle(1); sweep("blocks"); try goBack()
            }
            if app.buttons["Profile visibility"].exists {
                try tap(app.buttons["Profile visibility"], "Profile visibility")
                settle(2); sweep("profile-visibility"); try goBack()
            }
            for (name, title) in [("Privacy Policy", "privacy"), ("Terms of Service", "terms"), ("Help with PLUG", "help")] {
                try tap(app.buttons[name].firstMatch, name)
                settle(1)
                if name == "Privacy Policy" {
                    check(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'draw the map at the top of Home'")).firstMatch.exists,
                          "The privacy policy names the Home map")
                }
                picture("settings-" + title)
                try tap(topmost(app.buttons.matching(identifier: "Done").count > 0 ? app.buttons.matching(identifier: "Done") : app.buttons.matching(NSPredicate(format: "label == 'Done'"))), "Done on \(name)")
            }
            try tap(app.buttons["Done"].firstMatch, "Done on Settings")
        }
        part("member sign out and back in") {
            try tab("profile")
            try tap(app.buttons["Sign out"].firstMatch, "Sign out (member)")
            settle(1)
            let asked = app.alerts.firstMatch.exists
            log(.note, "Member sign-out asks first: \(asked)")
            if asked { app.alerts.firstMatch.buttons["Sign out"].tap() }
            try need(app.buttons["Continue as guest"].waitForExistence(timeout: 15), "Sign out returns to Welcome")
            sweep("welcome-returning")
            try signInMember(number: number)
        }
        part("delete account") {
            try openSettings()
            let delete = button("delete-account")
            try tap(delete, "Delete account")
            try need(app.alerts.firstMatch.waitForExistence(timeout: 6), "Deleting asks first")
            picture("delete-alert")
            app.alerts.firstMatch.buttons["Keep account"].tap()
            check(delete.exists, "Keep account keeps it")
            try tap(delete, "Delete account again")
            app.alerts.firstMatch.buttons["Delete account"].tap()
            try need(any("account-deleted").waitForExistence(timeout: 20), "The sign-in page says the account was deleted")
            sweep("account-deleted")
        }
        finish()
    }

    private func deadServer(_ size: String) throws {
        begin("dead", size)
        launch(at: Self.ruston)
        try signInMember()
        part("ask while the server is down") {
            try peer("down", ["on": true])
            try ask("I need a haircut")
            try need(any("request-error").waitForExistence(timeout: 40) || app.buttons["Try again"].exists, "A failed ask shows an error")
            sweep("dead-ask")
            check((any("request-text").value as? String)?.contains("haircut") == true, "The words are kept")
            check(app.buttons["Try again"].exists || button("ask-submit").isEnabled, "The ask can be tried again")
        }
        part("other tabs while down") {
            for name in ["activity", "now", "profile"] { try tab(name); settle(6); sweep("dead-" + name) }
            try tab("activity")
            check(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'try again' OR label CONTAINS[c] 'retry'")).firstMatch.exists, "Activity offers a retry")
            try openSettings()
            try tap(app.buttons["Active sessions"].firstMatch, "Active sessions while down")
            check(app.buttons["Check again"].waitForExistence(timeout: 20), "Sessions offer Check again")
            sweep("dead-sessions")
            try peer("down", ["on": false])
            try tap(app.buttons["Check again"], "Check again")
            check(app.staticTexts["This session"].waitForExistence(timeout: 15), "Check again recovers")
            try goBack()
            try tap(app.buttons["Done"].firstMatch, "Done on Settings")
        }
        part("retry after the server returns") {
            try tab("activity")
            let retry = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'try again' OR label CONTAINS[c] 'retry'")).firstMatch
            if retry.exists { try tap(retry, "Retry in Activity"); check(retry.waitForNonExistence(timeout: 15), "Activity recovers") }
            try tab("ask")
            if app.buttons["Try again"].exists { try tap(app.buttons["Try again"].firstMatch, "Try again on Home") }
            else { try tap(button("ask-submit"), "Ask again after recovery") }
            check(button("request-cancel").waitForExistence(timeout: 25), "The ask goes through after recovery")
        }
        part("cold start with the server down") {
            try peer("down", ["on": true])
            app.terminate()
            app.launchArguments.removeAll { $0 == "-plug-ui-test-reset" }
            app.launch()
            settle(20)
            sweep("dead-cold-start")
            let way = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'try again' OR label CONTAINS[c] 'start over' OR identifier BEGINSWITH 'navigation-'")).firstMatch
            check(way.exists, "A cold start offline is not a dead end")
            try peer("down", ["on": false])
            if app.buttons["Try again"].exists { try tap(app.buttons["Try again"].firstMatch, "Try again on cold start") }
            check(button("navigation-profile").waitForExistence(timeout: 25), "The app recovers and stays signed in")
        }
        part("welcome with the server down") {
            try peer("down", ["on": true])
            launch(at: Self.ruston)
            adult()
            try tap(app.buttons["Continue as guest"], "Continue as guest while down")
            settle(10)
            sweep("dead-welcome")
            check(app.buttons["Try again"].exists || app.buttons["Continue as guest"].exists, "Guest entry offline can be retried")
            try peer("down", ["on": false])
            if app.buttons["Try again"].exists { try tap(app.buttons["Try again"].firstMatch, "Try again on Welcome") }
            if !button("navigation-profile").waitForExistence(timeout: 12), app.buttons["Continue as guest"].exists {
                if app.switches["adult-confirmation"].firstMatch.value as? String == "0" { adult() }
                try tap(app.buttons["Continue as guest"], "Continue as guest after recovery")
            }
            check(button("navigation-profile").waitForExistence(timeout: 15), "Guest entry works after recovery")
        }
        finish()
    }

    // MARK: Shared steps

    private func messages(rid: String, other: String) throws {
        try need(app.buttons["On my way"].waitForExistence(timeout: 15), "Booking messages are open")
        try tap(app.buttons["On my way"], "On my way")
        check(wait(10) { !self.app.buttons["On my way"].isEnabled }, "On my way is sent once")
        try tap(app.buttons["I’m here"], "I’m here")
        let box = field("Message")
        try tap(box, "Message field")
        box.typeText("See you soon")
        hideKeyboard()
        try tap(app.buttons["Send message"], "Send message")
        check(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'See you soon'")).firstMatch.waitForExistence(timeout: 12), "A sent message is shown")
        check(wait(8) { !self.app.buttons["Send message"].isEnabled }, "Send is off with nothing typed")
        try peer("message", ["phone": other, "rid": rid, "body": "Door is open"])
        check(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Door is open'")).firstMatch.waitForExistence(timeout: 30), "The other person's message arrives by itself")
        let share = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Share address'")).firstMatch
        try tap(share, "Share address")
        let address = field("Street address or meeting spot")
        try need(address.waitForExistence(timeout: 6), "Share address opens a field")
        try tap(address, "Address")
        address.typeText("12 Test Street, Ruston")
        hideKeyboard()
        try tap(app.buttons["Send address"], "Send address")
        check(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '12 Test Street'")).firstMatch.waitForExistence(timeout: 12), "A shared address is shown")
        try tap(app.buttons["Refresh coordination messages"], "Refresh messages")
        sweep("messages")
        let stored = "\(try peer("messages", ["phone": other, "rid": rid]))"
        check(stored.contains("See you soon") && stored.contains("12 Test Street"), "The other person receives both")
        check(app.buttons["Open in Maps"].exists, "A shared address opens in Maps")
    }

    private func openSafety() throws {
        try tap(app.buttons["Report or block"].firstMatch, "Report or block")
        try need(app.navigationBars["Report or block"].waitForExistence(timeout: 8), "Report or block opens")
        settle(2)
    }

    private func report() throws {
        try openSafety()
        sweep("report")
        let detail = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Details (optional)' OR placeholderValue == 'Details (optional)'")).firstMatch
        if detail.exists { try tap(detail, "Report details"); detail.typeText("Test report"); hideKeyboard() }
        try tap(app.buttons["Send report"], "Send report")
        check(app.staticTexts["Report received"].waitForExistence(timeout: 12), "The report is received")
        check(app.buttons["Block"].exists, "Block sits beside Report")
        picture("report-received")
        try tap(app.buttons["Done"].firstMatch, "Done on Report")
    }

    private func booked(_ rid: String) throws -> String {
        for index in 1...2 where (try peer("messages", ["phone": phone(index), "rid": rid]))["ok"] as? Bool == true { return phone(index) }
        throw Stop()
    }

    private func ask(_ words: String) throws {
        backHome()
        let box = any("request-text")
        try need(box.waitForExistence(timeout: 20), "The ask box is on Home")
        _ = see(box, up: false)
        if button("request-clear").exists { button("request-clear").tap() }
        box.tap()
        box.typeText(words)
        hideKeyboard()
        try tap(button("ask-submit"), "Ask people nearby")
        allowLocation()
    }

    private func openOffer(_ index: Int) throws {
        let row = app.buttons.matching(identifier: "offer-row").element(boundBy: index)
        try need(row.waitForExistence(timeout: 60), "An offer is listed")
        try tap(row, "Offer row")
        try need(app.navigationBars["Offer"].waitForExistence(timeout: 8), "An offer opens")
    }

    private func openBooking() throws {
        let row = button("activity-booking")
        try need(row.waitForExistence(timeout: 20), "The booking is listed in Activity")
        try tap(row, "Booking row")
        settle(2)
    }

    private func openSettings() throws {
        try tab("profile")
        try tap(app.buttons["Settings and help"], "Settings and help")
        try need(app.navigationBars["Settings and help"].waitForExistence(timeout: 8), "Settings open")
    }

    @discardableResult
    private func signInMember(number given: String? = nil, sweeping: Bool = false) throws -> String {
        let number = given ?? "+1318\(Int.random(in: 2_000_000...8_999_999))"
        try need(app.buttons["Continue as guest"].waitForExistence(timeout: 25), "Welcome page opens")
        try peer("clear")
        adult()
        try tap(app.buttons["Continue with phone"], "Continue with phone")
        let box = field("Phone number, including country code")
        try need(box.waitForExistence(timeout: 8), "Phone page opens")
        if sweeping { sweep("phone") }
        box.tap()
        if let value = box.value as? String, value.hasPrefix("+") {
            box.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        box.typeText(number)
        hideKeyboard()
        try tap(app.buttons["Send me a code"], "Send me a code")
        let code = field("Six-digit code")
        try need(code.waitForExistence(timeout: 15), "Code page opens")
        if sweeping { sweep("code") }
        try tap(code, "Code field")
        code.typeText(try peer("code", ["phone": number])["code"] as? String ?? "")
        hideKeyboard()
        if app.buttons["Continue"].exists, app.buttons["Continue"].isEnabled { _ = see(app.buttons["Continue"]); if app.buttons["Continue"].exists { app.buttons["Continue"].tap() } }
        try need(button("navigation-profile").waitForExistence(timeout: 20), "Phone sign-in works")
        return number
    }

    private func adult() {
        let toggle = app.switches["adult-confirmation"].firstMatch
        guard toggle.waitForExistence(timeout: 20) else { check(false, "The 18+ switch is there"); return }
        check(toggle.value as? String == "0", "The 18+ switch starts off")
        let inner = toggle.switches.firstMatch
        let control = inner.exists ? inner : toggle
        _ = see(control)
        control.tap()
        check(toggle.value as? String == "1", "The 18+ switch turns on")
    }

    private func launch(at place: CLLocationCoordinate2D) {
        move(to: place)
        app = XCUIApplication()
        app.launchArguments = ["-plug-ui-test-reset"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launchEnvironment = ["PLUG_API_URL": peerURL.absoluteString, "PLUG_REQUESTS_V2_ENABLED": "YES",
                                 "PLUG_LIVE_CHECKS_ENABLED": "YES", "PLUG_RATINGS_ENABLED": "YES",
                                 "PLUG_ACCOUNT_SAFETY_ENABLED": "YES", "PLUG_PHONE_SIGN_IN_ENABLED": "YES",
                                 "PLUG_TEST_APPLE_UNAVAILABLE": "YES"]
        app.launch()
    }

    /// The same account after the app was closed and opened again.
    private func relaunch() {
        app.terminate()
        app.launchArguments.removeAll { $0 == "-plug-ui-test-reset" }
        app.launch()
        check(button("navigation-profile").waitForExistence(timeout: 30), "The session survives a relaunch")
        settle(2)
    }

    private func move(to place: CLLocationCoordinate2D) {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: place.latitude, longitude: place.longitude))
    }

    private func allowLocation() {
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = board.buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
    }

    private func tab(_ name: String) throws {
        let item = button("navigation-" + name)
        if !item.isHittable { closeSheet("before \(name)") }
        try need(item.waitForExistence(timeout: 15) && item.isHittable, "The \(name) tab can be reached")
        item.tap()
        check(wait(5) { item.isSelected }, "The \(name) tab is selected")
    }

    /// Home's first page, whatever is open.
    private func backHome() {
        closeSheet("any", quiet: true)
        if button("navigation-ask").exists { button("navigation-ask").tap() }
        for _ in 0..<2 where !button("home-area").exists { try? goBack() }
        for _ in 0..<5 where button("home-area").exists && !button("home-area").isHittable { app.swipeDown() }
    }

    private func goBack() throws {
        let back = app.navigationBars.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Back'")).firstMatch
        let fallback = app.navigationBars.buttons.firstMatch
        let item = back.exists ? back : fallback
        try need(item.waitForExistence(timeout: 5), "There is a way back")
        item.tap()
        settle(1)
    }

    private func closeSheet(_ name: String, quiet: Bool = false) {
        let query = app.buttons.matching(NSPredicate(format: "label == 'Close' OR identifier == 'Close'"))
        guard let close = query.allElementsBoundByIndex.last(where: \.isHittable) else {
            if !quiet, query.firstMatch.exists { check(false, "Close on \(name) can be tapped") }
            return
        }
        close.tap()
        settle(1)
    }

    private func closeShare() {
        let close = app.buttons.matching(NSPredicate(format: "identifier == 'header.closeButton' OR label == 'Close'")).allElementsBoundByIndex.last(where: \.isHittable)
        if let close { close.tap() } else { app.swipeDown(velocity: .fast) }
        settle(1)
    }

    private func acceptAlert(_ names: [String]) {
        let alert = app.alerts.firstMatch
        guard alert.waitForExistence(timeout: 4) else { return }
        for name in names where alert.buttons[name].exists { alert.buttons[name].tap(); return }
    }

    /// iOS shows a confirmation dialog as a popover without its cancel button on some sizes.
    private func keepIt() throws {
        let keep = app.buttons["Keep it"].firstMatch
        if keep.waitForExistence(timeout: 4), keep.isHittable { keep.tap() }
        else { log(.note, "The dialog has no visible Keep it button; tapped outside"); app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap() }
        settle(1)
    }

    private func topmost(_ query: XCUIElementQuery) -> XCUIElement {
        query.allElementsBoundByIndex.last(where: \.isHittable) ?? query.firstMatch
    }

    // MARK: Small tools

    private func button(_ id: String) -> XCUIElement { app.buttons.matching(identifier: id).firstMatch }
    private func text(_ id: String) -> XCUIElement { app.staticTexts.matching(identifier: id).firstMatch }
    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func field(_ label: String) -> XCUIElement { app.textFields[label].firstMatch }
    private func settle(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(_ seconds: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return true }; settle(0.4) }
        return condition()
    }

    private func hideKeyboard() {
        guard app.keyboards.firstMatch.exists else { return }
        let done = app.buttons.matching(NSPredicate(format: "label == 'Done' AND identifier != 'Done-sheet'")).allElementsBoundByIndex
            .last { $0.isHittable && $0.frame.minY > app.frame.height * 0.35 }
        if let done { done.tap() } else if app.keyboards.buttons["Return"].exists || app.keyboards.buttons["return"].exists {
            app.typeText("\n")
        }
        if app.keyboards.firstMatch.exists { app.swipeDown(velocity: .slow) }
    }

    /// Scrolls until the control can really be tapped: clear of the top bar and the bottom bar.
    private func see(_ element: XCUIElement, up: Bool = true) -> Bool {
        func clear() -> Bool {
            guard element.exists, !element.frame.isEmpty, element.isHittable else { return false }
            let bar = button("navigation-ask")
            guard bar.exists, bar.isHittable, !element.identifier.hasPrefix("navigation-") else { return true }
            return element.frame.midY < bar.frame.minY - 4
        }
        if clear() { return true }
        for direction in [up, !up] {
            var last = CGRect.null
            for _ in 0..<(large ? 24 : 12) {
                if clear() { return true }
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: direction ? 0.72 : 0.35))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: app.frame.height * (direction ? -0.4 : 0.4))),
                            withVelocity: .default, thenHoldForDuration: 0.15)
                let now = element.exists ? element.frame : .null
                if now == last, !now.isNull { break }
                last = now
            }
        }
        return clear()
    }

    private func tap(_ element: XCUIElement, _ name: String, mayBeDisabled: Bool = false) throws {
        guard element.waitForExistence(timeout: 8) else { check(false, "“\(name)” is on the screen"); throw Stop() }
        guard see(element) else { check(false, "“\(name)” can be reached by scrolling"); throw Stop() }
        if !mayBeDisabled, !element.isEnabled { check(false, "“\(name)” is enabled"); throw Stop() }
        element.tap()
        settle(0.5)
    }

    // MARK: Findings

    private func begin(_ journey: String, _ size: String) { self.journey = journey; self.size = size; log(.note, "start") }
    private func finish() {
        log(.note, "end, \(failures.count) failures")
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    private func part(_ name: String, _ body: () throws -> Void) {
        log(.note, "part: \(name)")
        do { try body() } catch {
            check(false, "Part stopped early: \(name) (\(error))")
            _ = try? peer("down", ["on": false])
            backHome()
        }
    }

    private func need(_ met: Bool, _ what: String) throws { check(met, what); if !met { throw Stop() } }

    private func check(_ met: Bool, _ what: String) {
        log(met ? .pass : .fail, what)
        guard !met else { return }
        failures.append(what)
        picture("FAIL-\(failures.count)")
    }

    private func log(_ level: Level, _ what: String) {
        _ = try? peer("log", ["line": "\(level.rawValue) | \(journey) | \(size) | \(what.replacingOccurrences(of: "\n", with: " "))"])
    }

    private func picture(_ name: String, scrolled: Bool = false) {
        if scrolled { app.swipeUp() }
        send("pic/\(journey)-\(size)-\(name)".replacingOccurrences(of: " ", with: "-"), XCUIScreen.main.screenshot().pngRepresentation)
    }

    /// A picture, every visible control's label and size, and Apple's accessibility audit.
    private func sweep(_ screen: String) {
        picture(screen)
        if let root = try? app.snapshot() { controls(root, screen, inside: false) }
        let bar = button("navigation-ask")
        let barTop = bar.exists && bar.isHittable ? bar.frame.minY - 16 : .greatestFiniteMagnitude
        do {
            try app.performAccessibilityAudit(for: .all) { issue in
                if !RequestScreenshotTests.acceptedAuditFinding(issue, barTop: barTop) {
                    let element = issue.element.map { "\($0.elementType.rawValue) '\($0.label.prefix(60))' \($0.identifier) \($0.frame)" } ?? "-"
                    self.log(.audit, "\(screen) | \(issue.compactDescription) | \(element)")
                }
                return true
            }
        } catch { log(.note, "\(screen) | audit did not run: \(error.localizedDescription)") }
    }

    private func controls(_ node: XCUIElementSnapshot, _ screen: String, inside: Bool) {
        let kinds: [XCUIElement.ElementType] = [.button, .switch, .link, .textField, .textView, .slider, .datePicker, .segmentedControl]
        if node.elementType == .keyboard || node.elementType == .statusBar { return }
        let control = kinds.contains(node.elementType)
        if control && !inside && !node.frame.isEmpty {
            let box = node.frame
            if node.label.trimmingCharacters(in: .whitespaces).isEmpty { log(.label, "\(screen) | \(node.elementType.rawValue) \(node.identifier) \(box)") }
            if box.height < 43.5 || box.width < 43.5 {
                log(.size, "\(screen) | '\(node.label.prefix(50))' \(node.identifier) \(Int(box.width))x\(Int(box.height))")
            }
        }
        for child in node.children { controls(child, screen, inside: inside || control) }
    }

    // MARK: The other person

    private func phone(_ index: Int) -> String {
        // Stable within one test, new for every test.
        "+1318" + String(format: "%07d", 2_000_000 + (Int(spot.latitude * 1000) * 131 + Int(-spot.longitude * 1000) * 7) % 6_999_990 + index)
    }

    private func at(_ place: CLLocationCoordinate2D, _ more: [String: Any] = [:]) -> [String: Any] {
        more.merging(["lat": place.latitude, "lon": place.longitude]) { kept, _ in kept }
    }

    private func latest() throws -> String {
        var rid = ""
        _ = wait(15) { rid = (try? self.peer("latest", self.at(self.spot))["rid"] as? String) ?? ""; return !rid.isEmpty }
        try need(!rid.isEmpty, "The server has this ask")
        return rid
    }

    @discardableResult
    private func peer(_ op: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        let reply = send(op, try JSONSerialization.data(withJSONObject: arguments))
        guard op != "messages", reply["ok"] as? Bool != true else { return reply }
        if op != "log" { log(.note, "helper \(op) failed: \(reply["error"] ?? "no reply")") }
        throw Stop()
    }

    @discardableResult
    private func send(_ path: String, _ body: Data) -> [String: Any] {
        var request = URLRequest(url: peerURL.appendingPathComponent("__peer/" + path), timeoutInterval: 120)
        request.httpMethod = "POST"
        request.httpBody = body
        let done = expectation(description: path)
        var reply: [String: Any] = [:]
        URLSession.shared.dataTask(with: request) { data, _, _ in
            reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            done.fulfill()
        }.resume()
        _ = XCTWaiter().wait(for: [done], timeout: 125)
        return reply
    }
}
