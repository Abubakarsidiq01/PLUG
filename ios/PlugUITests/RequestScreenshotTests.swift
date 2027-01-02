import CoreLocation
import XCTest

extension XCTestCase {
    /// A fresh simulator has no location, so the location-based steps would wait and fail.
    /// Every UI test sets the same fixed place before launching; a physical device keeps its own.
    func simulateFixtureLocation() {
        #if targetEnvironment(simulator)
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 32.528, longitude: -92.714))
        #endif
    }

    /// Turns on the 18+ control, which always starts off, by its switch or by its label text.
    func confirmAdult(_ app: XCUIApplication, byLabel: Bool = false) {
        let toggle = app.switches["adult-confirmation"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 20))
        XCTAssertEqual(toggle.value as? String, "0")
        let inner = toggle.switches.firstMatch
        let control = inner.exists ? inner : toggle
        for _ in 0..<8 where !control.isHittable { app.swipeUp(velocity: .slow) }
        if byLabel {
            // The label is part of the switch element, so its text is reached by position.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        } else {
            control.tap()
        }
        XCTAssertEqual(toggle.value as? String, "1")
    }
}

/// Synthetic fixture-server screenshots exercise real SwiftUI and HTTP decoding. They
/// are explicitly separate from the connected backend and physical-device G2 evidence.
/// The walk follows manual v4 Figures A1 to A3: ask, working, offers, unknown, the web
/// answer, and offering a service from the same account.
final class RequestScreenshotTests: XCTestCase {
    override func setUp() { super.setUp(); continueAfterFailure = false; simulateFixtureLocation() }

    func testRequestStatesDefaultText() throws { try walk(largest: false) }
    func testRequestStatesLargestText() throws { try walk(largest: true) }

    /// An account on older terms confirms its age once more; the welcome page's tick does not count.
    func testOlderTermsAskForAgeAgain() {
        let app = launch(largest: false, oldConsent: true)
        confirmAdult(app)
        let guest = app.buttons["Continue as guest"]
        reveal(guest, in: app)
        guest.tap()
        XCTAssertTrue(app.staticTexts["Confirm your age"].waitForExistence(timeout: 15))
        let agree = app.buttons["Agree to Terms and continue"]
        XCTAssertFalse(agree.isEnabled)
        XCTAssertTrue(app.buttons["Sign out"].exists)
        XCTAssertTrue(app.buttons["Terms of Service"].isHittable)
        XCTAssertTrue(app.buttons["Privacy Policy"].isHittable)
        confirmAdult(app, byLabel: true)
        reveal(agree, in: app)
        agree.tap()
        XCTAssertTrue(app.staticTexts["ask-home-title"].waitForExistence(timeout: 15))
    }

    func testInteractionSafety() {
        let app = launch(largest: false, safety: true, scout: true)
        enterGuest(app)
        becomeProvider(app, description: "Haircuts and fades, inbox test")
        app.buttons["navigation-inbox"].tap()
        let open = app.buttons["inbox-item-open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 20))
        open.tap()
        let safety = app.buttons["Report or block"]
        reveal(safety, in: app)
        safety.tap()
        XCTAssertTrue(app.buttons["Block"].waitForExistence(timeout: 8))
        app.buttons["Send report"].tap()
        XCTAssertTrue(app.staticTexts["Report received"].waitForExistence(timeout: 8))
        app.buttons["Block"].tap()
        app.buttons["Cancel"].tap()
        app.buttons["Block"].tap()
        app.buttons["Block this person"].tap()
        XCTAssertTrue(app.buttons["Unblock"].waitForExistence(timeout: 8))
        capture("settings-blocked")
        app.buttons["Done"].firstMatch.tap()
        app.buttons["navigation-profile"].tap()
        let settings = app.buttons["Settings and help"]
        reveal(settings, in: app)
        settings.tap()
        let blocks = app.buttons["Blocks on this iPhone"]
        XCTAssertTrue(blocks.waitForExistence(timeout: 8))
        // The remote notification editor stays hidden while remote alerts are not available.
        XCTAssertFalse(app.buttons["Notification choices"].exists)
        blocks.tap()
        let entry = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Reference ending")).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        entry.tap()
        XCTAssertTrue(app.buttons["Unblock"].waitForExistence(timeout: 8))
        app.buttons["Unblock"].tap()
        app.buttons["Unblock this person"].tap()
        XCTAssertTrue(app.buttons["Block"].waitForExistence(timeout: 8))
    }

    func testAppearanceSwitchKeepsProfileAndHome() {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        app.buttons["navigation-profile"].tap()
        let modes = ["system", "light", "dark"].map { app.buttons["appearance-" + $0] }
        XCTAssertTrue(modes[0].waitForExistence(timeout: 10))
        let initial = modes.first(where: { $0.isSelected }) ?? modes[0]
        for mode in [modes[1], modes[2], initial] {
            mode.tap()
            XCTAssertTrue(until({ mode.isSelected }, timeout: 5))
            XCTAssertTrue(app.staticTexts["Profile"].firstMatch.exists)
        }
        app.buttons["navigation-ask"].tap()
        XCTAssertTrue(app.staticTexts["ask-home-title"].waitForExistence(timeout: 5))
    }

    func testAccountSettings() {
        for largest in [false, true] {
            let app = launch(largest: largest)
            enterGuest(app)
            if !largest { becomeProvider(app, description: "Haircuts and fades, inbox test") }
            app.buttons["navigation-profile"].tap()
            let settings = app.buttons["Settings and help"]
            reveal(settings, in: app)
            settings.tap()
            XCTAssertTrue(app.buttons["Open iPhone settings"].waitForExistence(timeout: 5))
            let toggle = app.switches["mute-matches"].firstMatch
            capture(largest ? "settings-largest" : "settings-default")
            if largest {
                XCTAssertFalse(toggle.exists, "Only a provider gets nearby request alerts to mute")
            } else {
                XCTAssertTrue(toggle.exists)
                let initial = toggle.value as? String
                let control = toggle.switches.firstMatch
                (control.exists ? control : toggle).tap()
                app.buttons["Done"].tap()
                settings.tap()
                XCTAssertTrue(toggle.waitForExistence(timeout: 5))
                XCTAssertNotEqual(toggle.value as? String, initial)
                (control.exists ? control : toggle).tap()
            }
            let privacy = app.buttons["Privacy Policy"]
            for _ in 0..<5 where !privacy.isHittable { app.swipeUp() }
            privacy.tap()
            XCTAssertTrue(app.staticTexts["Private testing notice"].waitForExistence(timeout: 5))
            app.buttons["Done"].firstMatch.tap()
            app.terminate()
        }
    }

    func testDeletingTheAccountSaysSoOnceOnTheSignInPage() {
        for largest in [false, true] {
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            app.buttons["navigation-profile"].tap()
            let settings = app.buttons["Settings and help"]
            reveal(settings, in: app)
            settings.tap()
            let delete = app.buttons["delete-account"]
            for _ in 0..<12 where !(delete.exists && delete.isHittable) { app.swipeUp() }
            capture(largest ? "settings-delete-largest" : "settings-delete-default")
            delete.tap()
            let alert = app.alerts["Delete your account?"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            capture(largest ? "settings-delete-alert-largest" : "settings-delete-alert-default")
            alert.buttons["Delete account"].tap()
            let notice = app.staticTexts["account-deleted"]
            XCTAssertTrue(notice.waitForExistence(timeout: 15))
            capture(largest ? "settings-deleted-largest" : "settings-deleted-default")
            enterGuest(app)
            XCTAssertFalse(notice.exists)
            app.terminate()
        }
    }

    func testFailedExampleKeepsSubmittedDraft() {
        let app = launch(largest: false)
        enterGuest(app)
        let home = app.descendants(matching: .any)["request-text"].firstMatch
        home.tap()
        home.typeText("Old request")
        dismissKeyboard(app)
        let tile = app.buttons["ask-example-barber"]
        reveal(tile, in: app)
        tile.tap()
        let field = app.descendants(matching: .any)["example-ask-text"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(" uncertain draft ")
        let attempted = (field.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(attempted?.contains("uncertain draft") == true)
        dismissKeyboard(app)
        let send = app.buttons["example-ask-send"]
        reveal(send, in: app)
        send.tap()
        let failure = app.descendants(matching: .any)["request-error"].firstMatch
        let address = app.descendants(matching: .any)["request-address"].firstMatch
        allowLocation(unless: { failure.exists || address.exists })
        XCTAssertTrue(until({ failure.exists || address.exists }, timeout: 20))
        XCTAssertEqual(home.value as? String, attempted)
    }

    func testVisualAskHome() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest, live: true)
            enterGuest(app)
            capture("visual-home-\(suffix)")
            let example = app.buttons["ask-example-barber"]
            reveal(example, in: app)
            if largest { app.swipeUp() }
            capture("visual-examples-\(suffix)", onlyIfChanged: true)
            // A tile opens its example asks in a sheet; nothing is put in the home field.
            example.tap()
            let field = app.descendants(matching: .any).matching(identifier: "example-ask-text").firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 20))
            XCTAssertEqual(field.value as? String, "Someone to do knotless braids, $120 max")
            capture("visual-example-sheet-\(suffix)")
            app.buttons["sheet-close"].tap()
            XCTAssertFalse(app.navigationBars["Your ask"].exists)
            XCTAssertNotEqual(app.textFields["request-text"].value as? String, "Someone to do knotless braids, $120 max")
            app.buttons["navigation-now"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["kbg-search"].waitForExistence(timeout: 20))
            // The Places tab finds the device location on open, so the first run may ask for permission.
            allowLocation(unless: { app.buttons["kbg-place-0"].exists || app.buttons["kbg-use-location"].exists })
            capture("visual-know-before-\(suffix)")
            if largest { continue }
            // A typed place, one question, and the sheet's own send reach the answer screen.
            let search = app.descendants(matching: .any).matching(identifier: "kbg-search").firstMatch
            search.tap()
            search.typeText("Walmart on Ben White")
            app.buttons["kbg-typed-place"].tap()
            app.buttons["kbg-topic-line"].tap()
            let preview = app.descendants(matching: .any).matching(identifier: "kbg-preview").firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 5))
            XCTAssertTrue(preview.label.contains("How long is the line at Walmart on Ben White right now?"))
            capture("visual-know-before-question-\(suffix)")
            let send = app.buttons["kbg-send"]
            reveal(send, in: app)
            send.tap()
            let answer = app.navigationBars["Your ask"]
            allowLocation(unless: { answer.exists })
            XCTAssertTrue(answer.waitForExistence(timeout: 30))
        }
    }

    func testHomeAreaAndNearbyPlaces() {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        let area = app.buttons["home-area"]
        XCTAssertTrue(area.waitForExistence(timeout: 10))
        let seeAll = app.buttons["home-see-all"]
        XCTAssertTrue(seeAll.exists || app.buttons["home-show-places"].exists)
        area.tap()
        XCTAssertTrue(app.buttons["area-use-gps"].waitForExistence(timeout: 5))
        app.navigationBars["Search area"].buttons["Close"].tap()
        XCTAssertTrue(app.buttons["area-use-gps"].waitForNonExistence(timeout: 5))
        reveal(seeAll, in: app)
        seeAll.tap()
        XCTAssertTrue(app.descendants(matching: .any)["kbg-search"].waitForExistence(timeout: 10))
    }

    /// Compares frames: XCTest can call a button under the bottom bar hittable.
    func testPlacesSendStaysAboveTheBottomBar() throws {
        for largest in [false, true] {
            let app = launch(largest: largest, live: true)
            enterGuest(app)
            // An ask that keeps running, so Places must also say why sending is off.
            try submit(app, text: "progress barber")
            XCTAssertTrue(app.descendants(matching: .any)["request-progress"].waitForExistence(timeout: 20))
            app.buttons["navigation-now"].tap()
            let search = app.descendants(matching: .any).matching(identifier: "kbg-search").firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 20))
            reveal(search, in: app)
            search.tap()
            search.typeText("Corner Cafe\n")
            let typed = app.buttons["kbg-typed-place"]
            reveal(typed, in: app)
            typed.tap()

            let title = app.navigationBars["Your question"]
            let send = app.buttons["kbg-send"]
            let reason = app.staticTexts["Your ask is running. You can send this when it ends."]
            XCTAssertTrue(title.waitForExistence(timeout: 10))
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            XCTAssertTrue(reason.exists)
            waitUntilStill(send, max: 2)
            let bar = app.buttons["navigation-ask"].frame
            XCTAssertLessThanOrEqual(send.frame.maxY, bar.minY)
            // At the largest sizes the reason is in the page, under the header, not pinned.
            if !largest { XCTAssertLessThanOrEqual(reason.frame.maxY, bar.minY) }
            let pinned = largest ? send : reason
            XCTAssertGreaterThanOrEqual(pinned.frame.minY, title.frame.maxY)

            // Drag inside the short strip between the title and the pinned controls.
            let other = app.buttons["kbg-topic-other"]
            for _ in 0..<16 where other.frame.midY > pinned.frame.minY - 20 {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.35))
                start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -app.frame.height * 0.18)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            other.tap()
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Turn off the simulator's hardware keyboard")
            waitUntilStill(send, max: 2)
            XCTAssertLessThanOrEqual(send.frame.maxY, keyboard.frame.minY)
            if !largest { XCTAssertLessThanOrEqual(reason.frame.maxY, keyboard.frame.minY) }
            app.terminate()
        }
    }

    func testDirectSkillEntryWithoutSuggestions() throws {
        for largest in [false, true] {
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            openProviderSetup(app)
            let field = app.descendants(matching: .any).matching(identifier: "provider-description").firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 20))
            field.tap()
            field.typeText("Wig install")
            dismissKeyboard(app)
            if largest {
                let find = app.buttons["Find my skills"]
                reveal(find, in: app)
                find.tap()
                XCTAssertTrue(app.staticTexts["Suggestions are unavailable. You can still add each skill directly above."].waitForExistence(timeout: 20))
            }
            let add = app.buttons["provider-add-skill"]
            reveal(add, in: app, upward: false)
            add.tap()
            let skill = app.buttons["Wig install"]
            XCTAssertTrue(skill.waitForExistence(timeout: 20))
            XCTAssertTrue(skill.isSelected)
            capture("direct-skill-\(largest ? "largest" : "default")")
            let mornings = app.buttons["Mornings, 8 to 12"]
            reveal(mornings, in: app)
            if !mornings.isSelected { mornings.tap() }
            XCTAssertTrue(mornings.isSelected)
            // The location may already be set by the home screen; only ask when it is not.
            let located = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'Current approximate location'")).firstMatch
            if !located.exists {
                let base = app.buttons["Use my approximate location"]
                reveal(base, in: app)
                base.tap()
                allowLocation(unless: { located.exists })
                for _ in 0..<2 where !located.waitForExistence(timeout: 20) {
                    reveal(base, in: app)
                    base.tap()
                }
            }
            XCTAssertTrue(located.waitForExistence(timeout: 20))
            let save = app.buttons["provider-save"]
            reveal(save, in: app)
            capture("direct-skill-save-\(largest ? "largest" : "default")")
            XCTAssertTrue(mornings.isSelected)
            XCTAssertTrue(save.isEnabled)
            save.tap()
            XCTAssertTrue(app.buttons["navigation-inbox"].waitForExistence(timeout: 20))
        }
    }

    /// Apple's accessibility audit (contrast, element detection, hit regions, clipped and
    /// non-scaling text, traits) on every main screen. Issues are recorded as attachments.
    func testAccessibilityAudit() throws {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        func audit(_ screen: String) throws { try self.audit(app, screen) }
        try audit("ask-home")
        // Places is its own tab now; audit it once its search field is up.
        app.buttons["navigation-now"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["kbg-search"].waitForExistence(timeout: 20))
        capture("audit-examples")
        try audit("places")
        app.buttons["navigation-ask"].tap()
        try submit(app, text: "business sorting barber under $35")
        XCTAssertTrue(app.buttons["offer-row"].firstMatch.waitForExistence(timeout: 20))
        // Offers fade up one after another; audit once they have landed, not mid-fade.
        waitUntilStill(app.buttons["offer-row"].firstMatch, max: 1.5)
        // The "Ask sent" toast sits over the band for about two seconds; audit the screen under it.
        XCTAssertTrue(app.staticTexts["Ask sent"].waitForNonExistence(timeout: 10))
        try audit("results")
        let details = app.buttons["offer-row"].firstMatch
        reveal(details, in: app)
        details.tap()
        XCTAssertTrue(app.navigationBars["Offer"].waitForExistence(timeout: 20))
        // The offer is a sheet; audit it once its spring has settled, not mid-flight.
        waitUntilStill(app.navigationBars["Offer"], max: 1.5)
        try audit("offer-detail")
        closeOffer(app)
        app.buttons["navigation-activity"].tap()
        try audit("activity")
        app.buttons["navigation-profile"].tap()
        try audit("profile")
        openProviderSetup(app, openProfile: false)
        XCTAssertTrue(app.descendants(matching: .any)["provider-description"].waitForExistence(timeout: 20))
        try audit("provider-setup")
        // P3.S16: the Inbox and a matched request, once this account offers a service.
        finishProviderSetup(app, description: "Haircuts and fades, inbox test")
        try auditInbox(app)
    }

    private func auditInbox(_ app: XCUIApplication) throws {
        app.buttons["navigation-inbox"].tap()
        let open = app.buttons["inbox-item-open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 20))
        try audit(app, "inbox-list")
        open.tap()
        XCTAssertTrue(app.buttons["offer-send"].waitForExistence(timeout: 20))
        // The compact date picker is present before the navigation transition finishes.
        waitUntilStill(app.buttons["offer-send"], max: 1)
        capture("audit-open-request")
        try audit(app, "inbox-item-open")
        let start = app.buttons["offer-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let wheel = app.pickerWheels.firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        reveal(wheel, in: app)
        capture("audit-start-picker")
        try audit(app, "inbox-start-picker")
        swipeBack(app)
        let chosen = app.buttons["inbox-item-selected"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 20))
        reveal(chosen, in: app)
        chosen.tap()
        XCTAssertTrue(app.buttons["inbox-confirm"].waitForExistence(timeout: 20))
        try audit(app, "inbox-item-chosen")
        swipeBack(app)
    }

    /// Apple's audit on the current screen; findings are attached, and only documented exceptions pass.
    private func audit(_ app: XCUIApplication, _ screen: String) throws {
        var issues: [String] = []
        try app.performAccessibilityAudit(for: .all) { issue in
            let element = issue.element.map { "\($0.elementType.rawValue) '\($0.label)' \($0.identifier)" } ?? "-"
            let bar = app.buttons["navigation-ask"]
            // The bar's background starts above its buttons; text under it is not visible.
            let barTop = bar.exists && !bar.frame.isEmpty ? bar.frame.minY - 16 : .greatestFiniteMagnitude
            let accepted = Self.acceptedAuditFinding(issue, barTop: barTop)
            issues.append("\(accepted ? "accepted" : "FAIL") | \(screen) | \(issue.compactDescription) | \(element)")
            return true
        }
        let report = XCTAttachment(string: issues.isEmpty ? "\(screen) | no issues" : issues.joined(separator: "\n"))
        report.name = "accessibility-audit-\(screen).txt"
        report.lifetime = .keepAlways
        add(report)
        let failures = issues.filter { $0.hasPrefix("FAIL") }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// Documented exceptions; everything else fails the audit. Manual v4 §11.6 caps the bottom
    /// navigation labels at xxxLarge with the large-content viewer, the wordmark is a fixed logo (the P mark plus "LUG"),
    /// disabled controls are exempt from contrast (WCAG 1.4.3), system controls are Apple's, and a
    /// partial Dynamic Type or text finding without an element (off-screen) is not actionable. The
    /// Ask field's own line is short, but its whole 70 pt box focuses it on a tap. PLUG's type scale
    /// grows through @ScaledMetric rather than system text styles, which the audit reports as
    /// "partially unsupported"; the largest-size device screenshots show it scaling. Text that
    /// does not scale at all still fails, except the wordmark. Contrast is measured from the
    /// pixels on screen, so text scrolled beneath the opaque bottom bar is measured against the
    /// bar; that text is audited again once scrolled into view (ask-home-scrolled).
    static func acceptedAuditFinding(_ issue: XCUIAccessibilityAuditIssue, barTop: CGFloat) -> Bool {
        guard let element = issue.element else { return true }
        let navigation = ["Ask", "Home", "Inbox", "Activity", "Profile"].contains(element.label)
        switch issue.auditType {
        case .dynamicType:
            return issue.compactDescription.contains("partially") || navigation
                || ["PLUG", "LUG"].contains(element.label) || element.label == "Cancel"
        case .contrast:
            return !element.isEnabled || element.frame.maxY > barTop
        case .hitRegion:
            return element.identifier == "request-text" || element.label == "Legal"
        default:
            return false
        }
    }

    func testScoutQuestionAndCredit() {
        let app = launch(largest: false, live: true, scout: true)
        // Only the loopback fixture issues a synthetic member session at this entry point.
        enterGuest(app)
        app.buttons["navigation-now"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["kbg-search"].waitForExistence(timeout: 20))
        allowLocation(unless: { app.buttons["kbg-place-0"].exists || app.buttons["kbg-use-location"].exists })
        let scout = app.buttons["open-scout"]
        XCTAssertTrue(scout.waitForExistence(timeout: 10))
        reveal(scout, in: app)
        scout.tap()
        let useLocation = app.buttons["Use my location"]
        if useLocation.waitForExistence(timeout: 3) {
            reveal(useLocation, in: app)
            useLocation.tap()
            allowLocation(unless: { app.buttons["Answer questions nearby for a while"].exists })
        }
        let field = app.textFields["scout-initials"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("AB")
        field.typeText("\n")
        let join = app.buttons["Answer questions nearby for a while"]
        XCTAssertTrue(join.waitForExistence(timeout: 10))
        reveal(join, in: app)
        capture("live-scout")
        join.tap()
        let answer = app.buttons["Easy"]
        XCTAssertTrue(answer.waitForExistence(timeout: 10))
        capture("live-task")
        answer.tap()
        let notice = app.staticTexts["scout-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertEqual(notice.label, "Answer sent. You earned 1 credit.")
        capture("live-credit")
        app.buttons["Stop answering"].tap()
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'You’re no longer answering.'"), object: notice)
        XCTAssertEqual(XCTWaiter().wait(for: [off], timeout: 10), .completed)
    }

    func testNeighborHelpOptIn() {
        for largest in [false, true] {
            let app = launch(largest: largest, live: true, scout: true, neighbors: true)
            enableNeighborHelp(app)
            app.terminate()
        }
    }

    /// From a fresh launch to "Help neighbors with small jobs" on, with the area saved.
    private func enableNeighborHelp(_ app: XCUIApplication) {
        enterGuest(app)
        app.buttons["navigation-now"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["kbg-search"].waitForExistence(timeout: 20))
        allowLocation(unless: { app.buttons["kbg-place-0"].exists || app.buttons["kbg-use-location"].exists })
        let scout = app.buttons["open-scout"]
        XCTAssertTrue(scout.waitForExistence(timeout: 10))
        reveal(scout, in: app)
        scout.tap()
        let toggle = app.switches["neighbor-help-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        reveal(toggle, in: app)
        toggle.tap()
        let adult = app.switches["neighbor-adult-toggle"]
        XCTAssertTrue(adult.waitForExistence(timeout: 5))
        reveal(adult, in: app)
        adult.tap()
        // Either a fresh fix already saved the choice (adult row gone), or a location button is offered.
        let use = app.buttons["Use my location"]
        let deadline = Date().addingTimeInterval(10)
        while !use.exists && adult.exists && Date() < deadline { usleep(200_000) }
        if adult.exists {
            XCTAssertTrue(use.exists, "Neither a saved state nor a location button appeared.")
            reveal(use, in: app)
            use.tap()
            allowLocation(unless: { !adult.exists })
        }
        XCTAssertEqual(toggle.value as? String, "1")
        // The toggle reads on as soon as the choice is made; the adult row goes only once the area is saved.
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: adult)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 10), .completed)
    }

    private static let neighborBanner = "PLUG doesn’t vet neighbors. Meet in public if you can, and nothing is booked until you both agree."

    func testNeighborHelperReply() {
        for largest in [false, true] {
            let app = launch(largest: largest, live: true, scout: true, neighbors: true)
            enableNeighborHelp(app)
            let link = app.buttons["neighbor-asks-link"]
            XCTAssertTrue(link.waitForExistence(timeout: 10))
            reveal(link, in: app)
            link.tap()
            XCTAssertTrue(app.staticTexts[Self.neighborBanner].waitForExistence(timeout: 10))
            let row = app.buttons["neighbor-ask-row"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            // The fixture lists another ask that was answered earlier, so only a new "Replied" proves this reply.
            let replied = app.staticTexts.matching(identifier: "Replied")
            let before = replied.count
            reveal(row, in: app)
            row.tap()
            XCTAssertTrue(app.staticTexts[Self.neighborBanner].waitForExistence(timeout: 10))
            let price = app.textFields["neighbor-reply-price"]
            XCTAssertTrue(price.waitForExistence(timeout: 10))
            price.tap()
            price.typeText("45")
            // The decimal pad has no return key and covers the lower half; the drags in reveal would start on it.
            dismissKeyboard(app)
            let note = app.textFields["neighbor-reply-note"]
            reveal(note, in: app)
            note.tap()
            note.typeText("I can come now.")
            dismissKeyboard(app)
            let send = app.buttons["neighbor-reply-send"]
            reveal(send, in: app)
            send.tap()
            // Back on the list, the answered ask is no longer a button.
            let answered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["neighbor-ask-row"].firstMatch)
            XCTAssertEqual(XCTWaiter().wait(for: [answered], timeout: 15), .completed)
            XCTAssertEqual(replied.count, before + 1)
            app.terminate()
        }
    }

    func testNeighborAskerAccept() throws {
        for largest in [false, true] {
            // The scout fixture signs in a member; guests cannot ask neighbors.
            let app = launch(largest: largest, scout: true, neighbors: true)
            enterGuest(app)
            try submit(app, text: "neighbor barber")
            let accept = app.buttons["neighbor-accept"].firstMatch
            XCTAssertTrue(accept.waitForExistence(timeout: 30))
            XCTAssertTrue(app.staticTexts[Self.neighborBanner].exists)
            XCTAssertFalse(app.staticTexts["neighbor-accepted"].exists)
            reveal(accept, in: app)
            accept.tap()
            let accepted = app.staticTexts["neighbor-accepted"]
            XCTAssertTrue(accepted.waitForExistence(timeout: 10))
            XCTAssertEqual(accepted.label, "Accepted, AB")
            XCTAssertFalse(app.buttons["neighbor-accept"].exists)
            app.terminate()
        }
    }

    func testNeighborMessagesAfterAccept() throws {
        for largest in [false, true] {
            let app = launch(largest: largest, scout: true, neighbors: true)
            enterGuest(app)
            try submit(app, text: "neighbor barber")
            let accept = app.buttons["neighbor-accept"].firstMatch
            XCTAssertTrue(accept.waitForExistence(timeout: 30))
            reveal(accept, in: app)
            accept.tap()
            let open = app.buttons["neighbor-thread-open"]
            XCTAssertTrue(open.waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["neighbor-accept"].exists)
            reveal(open, in: app)
            open.tap()
            XCTAssertTrue(app.staticTexts[Self.neighborBanner].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["No messages yet. Say when and where you can meet."].waitForExistence(timeout: 10))
            let field = app.descendants(matching: .any)["neighbor-message-field"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText("See you at 3 by the library.")
            let send = app.buttons["neighbor-message-send"]
            XCTAssertTrue(send.isHittable)
            send.tap()
            let sent = app.descendants(matching: .any)["neighbor-message"].firstMatch
            XCTAssertTrue(sent.waitForExistence(timeout: 10))
            XCTAssertTrue(sent.label.hasPrefix("You: See you at 3 by the library."))
            // The screens underneath have keyboard toolbars too; only the chat's own may show.
            XCTAssertEqual(app.buttons.matching(identifier: "Done").count, 1)
            dismissKeyboard(app)
            let close = app.buttons["neighbor-message-close"]
            reveal(close, in: app)
            close.tap()
            let confirm = app.sheets.buttons["Close chat"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            confirm.tap()
            XCTAssertTrue(app.staticTexts["This chat is closed."].waitForExistence(timeout: 10))
            XCTAssertFalse(app.descendants(matching: .any)["neighbor-message-field"].exists)
            XCTAssertFalse(app.buttons["neighbor-message-send"].exists)
            app.terminate()
        }
    }

    func testAskDisambiguatesBeforeLiveCheck() throws {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        try submit(app, text: "Is parking easy at Market Square right now?")
        let south = app.buttons["ask-live-plc_south"]
        XCTAssertTrue(south.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["ask-live-plc_north"].exists)
        XCTAssertFalse(app.buttons["Start Live Check"].exists)
        reveal(south, in: app)
        capture("live-branches")
        south.tap()
        XCTAssertTrue(app.buttons["Start Live Check"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Market Square · South"].exists)
        XCTAssertTrue(app.staticTexts["Is parking easy?"].exists)
        XCTAssertFalse(app.buttons["Stop Live Check"].exists)
        capture("live-branch-review")
        app.buttons["Close"].tap()
        XCTAssertTrue(south.waitForExistence(timeout: 10))
    }

    func testDirectorySearchOpensReportWithoutSubmitting() {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        let field = app.descendants(matching: .any).matching(identifier: "request-text").firstMatch
        field.tap()
        field.typeText("wait at Market Square")
        let result = app.buttons["suggestion-plc_demo"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        result.tap()
        XCTAssertTrue(app.staticTexts["Checkout wait"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Stop Live Check"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["ask-submit"].waitForExistence(timeout: 8))
    }

    func testParkingIntentThenChangeGoal() {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        let field = app.descendants(matching: .any).matching(identifier: "request-text").firstMatch
        field.tap()
        field.typeText("Parking spots at Market Square")
        let result = app.buttons["suggestion-plc_demo"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
        let alert = app.buttons["Set an alert"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["check-topic-parking"].isSelected)
        XCTAssertFalse(app.staticTexts["Typical wait by hour"].exists)
        alert.tap()
        app.buttons["Parking is easy"].tap()
        XCTAssertTrue(app.buttons["Stop watching"].waitForExistence(timeout: 5))
        capture("place-parking-watch")
        app.buttons["check-topic-open"].tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Stop watching"].exists)
        alert.tap()
        app.buttons["It’s closed"].tap()
        XCTAssertTrue(app.buttons["Stop watching"].waitForExistence(timeout: 5))
        app.buttons["Stop watching"].tap()
        app.buttons["check-other"].tap()
        let other = app.descendants(matching: .any).matching(identifier: "kbg-other-text").firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        other.tap()
        other.typeText("Is the elevator working?")
        XCTAssertTrue(app.buttons["kbg-send"].isEnabled)
    }

    func testPlaceWatch() {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        app.buttons["navigation-now"].tap()
        let market = app.buttons["place-result-plc_demo"]
        allowLocation(unless: { market.exists })
        XCTAssertTrue(market.waitForExistence(timeout: 12))
        market.tap()
        XCTAssertFalse(app.buttons["Set an alert"].exists)
        XCTAssertTrue(app.buttons["check-topic-line"].waitForExistence(timeout: 10))
        app.buttons["check-topic-line"].tap()
        let watch = app.buttons["Set an alert"]
        XCTAssertTrue(watch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Checkout wait"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["1–5 min"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["Typical ranges by hour"].waitForExistence(timeout: 5))
        watch.tap()
        app.buttons["No wait"].tap()
        XCTAssertTrue(app.buttons["Stop watching"].waitForExistence(timeout: 5))
        app.buttons["Stop watching"].tap()
        XCTAssertFalse(app.buttons["Stop Live Check"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let row = app.buttons["place-result-plc_demo"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.buttons["check-topic-open"].waitForExistence(timeout: 10))
    }

    func testRunningCheckIsSetAsideFromAskAndResumedFromPlaces() {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        app.buttons["navigation-now"].tap()
        let market = app.buttons["place-result-plc_demo"]
        allowLocation(unless: { market.exists })
        for button in [market, app.buttons["check-topic-busy"], app.buttons["Start Live Check"]] {
            guard button.waitForExistence(timeout: 12) else { XCTFail("Missing \(button)"); return }
            reveal(button, in: app)
            button.tap()
        }
        XCTAssertTrue(app.buttons["Stop Live Check"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // Opened from the Ask suggestion, the running check is set aside: a new visit, not a resume.
        app.buttons["navigation-ask"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "request-text").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Market Square")
        let suggestion = app.buttons["suggestion-plc_demo"]
        XCTAssertTrue(suggestion.waitForExistence(timeout: 8))
        suggestion.tap()
        XCTAssertTrue(app.buttons["check-topic-parking"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Start Live Check"].exists)
        app.buttons["Close"].tap()
        // Opened from the Places tab, a running check at this place is resumed, not set aside.
        app.buttons["navigation-now"].tap()
        market.tap()
        XCTAssertFalse(app.buttons["check-topic-parking"].exists)
        let stop = app.buttons["Stop Live Check"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        reveal(stop, in: app)
        stop.tap()
        XCTAssertTrue(app.staticTexts["live-notice"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["live-notice"].label, "Stopped asking.")
    }

    func testComparePlacesWithoutInvitingScouts() throws {
        let app = launch(largest: false, live: true)
        enterGuest(app)
        app.buttons["navigation-now"].tap()
        allowLocation(unless: { app.buttons["open-compare-places"].exists })
        for title in ["open-compare-places", "check-topic-busy", "compare-place", "East Market", "Compare now"] {
            let button = title == "East Market"
                ? app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
                : app.buttons[title].firstMatch
            guard button.waitForExistence(timeout: 12) else { XCTFail("Missing " + title); return }
            reveal(button, in: app)
            button.tap()
        }
        XCTAssertTrue(app.staticTexts["Quiet"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Unknown"].exists)
        XCTAssertTrue(app.staticTexts["Ask people at Market Square"].exists)
        XCTAssertFalse(app.buttons["Stop Live Check"].exists)
    }

    func testLiveCheckUnknownBeforeWeb() {
        let app = launch(largest: false, live: true, closed: true)
        enterGuest(app)
        app.buttons["navigation-now"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["kbg-search"].waitForExistence(timeout: 20))
        let headline = app.staticTexts["Usually quiet in the afternoon"]
        for title in ["place-result-plc_demo", "check-topic-busy", "Start Live Check"] {
            let button = app.buttons[title].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 12))
            XCTAssertFalse(headline.exists)
            reveal(button, in: app)
            button.tap()
        }
        XCTAssertTrue(headline.waitForExistence(timeout: 20))
        XCTAssertLessThan(app.staticTexts["Unknown"].frame.maxY, headline.frame.minY)
        XCTAssertTrue(app.staticTexts["From the web"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Not verified'")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Synthetic market guide'")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Who answered"].exists)
        capture("live-web")
        let refresh = app.buttons["Refresh answer"]
        reveal(refresh, in: app)
        refresh.tap()
        XCTAssertTrue(headline.waitForExistence(timeout: 5))
    }

    func testRepliesWithoutConsensusDoNotClaimNobodyAnswered() throws {
        let app = launch(largest: false)
        enterGuest(app)
        try submit(app, text: "How busy is Walmart? mixed replies")
        XCTAssertTrue(app.staticTexts["No current answer"].waitForExistence(timeout: 25))
        XCTAssertTrue(app.staticTexts["3 notified, 2 answered"].exists)
        XCTAssertFalse(app.staticTexts["No replies yet"].exists)
        XCTAssertFalse(app.staticTexts["From the web"].exists)
    }

    func testPlaceExpiryAndUnverifiedFallback() throws {
        let app = launch(largest: false)
        enterGuest(app)
        try submit(app, text: "How long is the line at Walmart on Ben White?")
        let value = app.staticTexts["12–15 min"]
        XCTAssertTrue(value.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Who answered"].exists)
        capture("place-current")
        XCTAssertTrue(app.staticTexts["Answer expired"].waitForExistence(timeout: 18))
        XCTAssertFalse(value.exists)
        XCTAssertFalse(app.staticTexts["Who answered"].exists)
        capture("place-expired")
        openDetails(app, expecting: "What happens next", name: "place-expired-details")
        askAgain(app)
        try submit(app, text: "How busy is Walmart on Ben White?")
        XCTAssertTrue(app.staticTexts["No replies yet"].waitForExistence(timeout: 25))
        let web = app.staticTexts["Usually busy at this hour"]
        reveal(web, in: app)
        let badge = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Not verified'")).firstMatch
        XCTAssertTrue(badge.exists)
        XCTAssertTrue(app.staticTexts["From the web"].exists)
        XCTAssertFalse(app.staticTexts["Who answered"].exists)
        capture("place-unverified")
    }

    func testAnsweredPlaceEvidence() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest)
            enterGuest(app)
            try submit(app, text: "How long is the line at Market Square?")
            XCTAssertTrue(app.staticTexts["12–15 min"].waitForExistence(timeout: 20))
            capture("place-answered-\(suffix)")
            let sources = app.staticTexts["Who answered"]
            reveal(sources, in: app)
            XCTAssertTrue(app.staticTexts["Who answered"].exists)
            let counting = app.descendants(matching: .any)["place-counting-details"].firstMatch
            XCTAssertTrue(counting.waitForExistence(timeout: 8))
            reveal(counting, in: app)
            counting.tap()
            let explanation = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Each person counts once'")).firstMatch
            XCTAssertTrue(explanation.waitForExistence(timeout: 8))
            reveal(explanation, in: app)
            capture("place-sources-\(suffix)")
            openDetails(app, expecting: "What happens next", name: "place-answered-details-\(suffix)")
        }
    }

    func testBusinessProfilesAndHomeCancellation() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest)
            enterGuest(app)
            try submit(app, text: "business sorting barber under $35")
            let details = app.buttons["offer-row"].firstMatch
            XCTAssertTrue(details.waitForExistence(timeout: 20))
            let rowY: (String) -> CGFloat = { name in
                app.buttons.matching(NSPredicate(format: "identifier == 'offer-row' AND label CONTAINS %@", name)).firstMatch.frame.minY
            }
            let sort = app.buttons["offers-sort"].firstMatch
            reveal(sort, in: app, upward: false)
            sort.tap()
            app.buttons["Lowest price"].firstMatch.tap()
            XCTAssertTrue(sort.label.contains("Lowest price"))
            XCTAssertLessThan(rowY("Studio B · Test profile"), rowY("Sharp Cuts Studio"))
            reveal(sort, in: app, upward: false)
            sort.tap()
            app.buttons["For you"].firstMatch.tap()
            XCTAssertTrue(sort.label.contains("For you"))
            XCTAssertLessThan(rowY("Sharp Cuts Studio"), rowY("Studio B · Test profile"))
            reveal(sort, in: app, upward: false)
            sort.tap()
            app.buttons["Closest"].firstMatch.tap()
            XCTAssertTrue(sort.label.contains("Closest"))
            XCTAssertLessThan(rowY("Studio B · Test profile"), rowY("Sharp Cuts Studio"))
            capture("business-results-\(suffix)")
            reveal(details, in: app)
            details.tap()
            XCTAssertTrue(app.staticTexts["Studio B · Test profile"].waitForExistence(timeout: 20))
            let links = app.staticTexts["See their work"]
            reveal(links, in: app)
            XCTAssertTrue(links.exists)
            capture("business-detail-\(suffix)")
            closeOffer(app)
            swipeBack(app)
            app.buttons["navigation-profile"].tap()
            XCTAssertTrue(app.staticTexts["Profile"].firstMatch.waitForExistence(timeout: 20))
            app.buttons["navigation-activity"].tap()
            XCTAssertTrue(app.staticTexts["Your requests"].waitForExistence(timeout: 20))
            capture("activity-\(suffix)")
            let viewRequest = app.buttons["View request"]
            reveal(viewRequest, in: app)
            viewRequest.tap()
            XCTAssertTrue(app.staticTexts["Sharp Cuts Studio"].waitForExistence(timeout: 20))
            swipeBack(app)
            // Home keeps one slim row for the running ask; stopping is on the answer screen.
            let resume = app.buttons["ask-resume"]
            XCTAssertTrue(resume.waitForExistence(timeout: 20))
            capture("business-home-active-\(suffix)")
            resume.tap()
            let stop = app.buttons["request-cancel"]
            XCTAssertTrue(stop.waitForExistence(timeout: 20))
            reveal(stop, in: app)
            stop.tap()
            swipeBack(app)
            // A stopped ask leaves Home and is kept in Activity.
            XCTAssertTrue(app.buttons["ask-resume"].waitForNonExistence(timeout: 20))
            XCTAssertFalse(app.staticTexts["Ask stopped"].exists)
            capture("business-home-stopped-\(suffix)")
            app.buttons["navigation-activity"].tap()
            XCTAssertTrue(app.staticTexts["Ask stopped"].waitForExistence(timeout: 20))
            app.buttons["navigation-profile"].tap()
            let upgrade = app.buttons["Create account or sign in"]
            reveal(upgrade, in: app)
            upgrade.tap()
            XCTAssertTrue(app.buttons["Continue as guest"].waitForExistence(timeout: 20))
            enterGuest(app)
            // Signing in resets the app to Ask once the session loads; open Profile after that.
            let profileTitle = app.staticTexts["Profile"].firstMatch
            for _ in 0..<3 where !profileTitle.waitForExistence(timeout: 3) { app.buttons["navigation-profile"].tap() }
            XCTAssertTrue(profileTitle.exists)
            let signOut = app.buttons["Sign out"]
            reveal(signOut, in: app)
            signOut.tap()
            XCTAssertTrue(app.buttons["Continue as guest"].waitForExistence(timeout: 20))
        }
    }

    func testCompletedBookingAcceptsOneRating() throws {
        let app = launch(largest: false, ratings: true, scout: true)
        enterGuest(app)
        try choose(app, text: "book barber rate", name: "rating", suffix: "default", offerIndex: 1)
        let submit = app.buttons["submit-rating"]
        XCTAssertTrue(submit.waitForExistence(timeout: 45))
        XCTAssertFalse(submit.isEnabled)
        let star = app.buttons["rating-star-5"]
        reveal(star, in: app)
        star.tap()
        reveal(submit, in: app)
        capture("job-rating")
        submit.tap()
        XCTAssertTrue(app.staticTexts["Rating received"].waitForExistence(timeout: 10))
        XCTAssertFalse(submit.exists)
        capture("job-rating-received")
    }

    /// P3.S7: choosing a live offer asks its provider to confirm. "Booked" appears only once the
    /// server says the provider confirmed. The in-app offer is chosen here, so its note shows.
    /// The server refuses a guest's booking, so a guest is offered the sign-in page instead.
    func testGuestIsAskedToSignInBeforeRequesting() throws {
        let app = launch(largest: false)
        enterGuest(app)
        try submit(app, text: "book barber")
        let details = app.buttons.matching(identifier: "offer-row").element(boundBy: 1)
        XCTAssertTrue(details.waitForExistence(timeout: 20))
        reveal(details, in: app)
        details.tap()
        let signIn = app.buttons["offer-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["offer-choose"].exists)
        capture("offer-guest")
        signIn.tap()
        app.buttons["Stay in guest account"].tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        signIn.tap()
        app.buttons["Continue"].tap()
        XCTAssertTrue(app.buttons["Continue as guest"].waitForExistence(timeout: 20))
    }

    func testChoosingAnOfferWaitsForTheProviderThenConfirms() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            try choose(app, text: "book barber", name: "confirm", suffix: suffix, offerIndex: 1)
            let confirmed = app.descendants(matching: .any)["booking-confirmed"].firstMatch
            XCTAssertTrue(confirmed.waitForExistence(timeout: 45))
            reveal(confirmed, in: app, upward: false)
            capture("booking-confirmed-\(suffix)")
        }
    }

    #if targetEnvironment(simulator)
    func testLocalGymAndMarketUseDifferentReports() throws {
        guard ProcessInfo.processInfo.environment["PLUG_P4_LOCAL_CHECKS"] == "YES",
              let api = ProcessInfo.processInfo.environment["PLUG_INTEGRATION_API_URL"],
              ["http://127.0.0.1:18089", "http://127.0.0.1:18090", "http://127.0.0.1:18091"].contains(api) else {
            throw XCTSkip("Requires a local Live Checks pilot")
        }
        let app = XCUIApplication()
        app.launchEnvironment["PLUG_API_URL"] = api
        app.launchEnvironment["PLUG_REQUESTS_V2_ENABLED"] = "YES"
        app.launchEnvironment["PLUG_LIVE_CHECKS_ENABLED"] = "YES"
        app.launch()
        if app.buttons["Continue as guest"].waitForExistence(timeout: 4) { enterGuest(app) }
        app.buttons["navigation-now"].tap()
        let gym = app.buttons["place-result-plc_gym"]
        XCTAssertTrue(gym.waitForExistence(timeout: 15))
        gym.tap()
        XCTAssertTrue(app.buttons["check-topic-parking"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Set an alert"].exists)
        capture("gym-choose-local")
        app.buttons["check-topic-parking"].tap()
        XCTAssertTrue(app.buttons["Set an alert"].waitForExistence(timeout: 10))
        app.buttons["Set an alert"].tap()
        app.buttons["Parking is easy"].tap()
        XCTAssertTrue(app.buttons["Stop watching"].waitForExistence(timeout: 5))
        capture("gym-parking-local")
        app.buttons["check-topic-busy"].tap()
        XCTAssertTrue(app.staticTexts["Crowd level"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Set an alert"].exists)
        XCTAssertFalse(app.staticTexts["Checkout wait"].exists)
        capture("gym-local")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["place-result-plc_pilot"].tap()
        app.buttons["check-topic-line"].tap()
        XCTAssertTrue(app.staticTexts["Checkout wait"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Set an alert"].exists)
    }

    private func localBookingApp(latitude: Double) throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["PLUG_P3_LOCAL_BOOKING"] == "YES" else {
            throw XCTSkip("Requires the isolated P3 API and an independent local account")
        }
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: latitude, longitude: -101))
        let app = XCUIApplication()
        app.launchArguments = ["-plug-ui-test-reset"]
        app.launchEnvironment["PLUG_API_URL"] = "http://127.0.0.1:18089"
        app.launchEnvironment["PLUG_REQUESTS_V2_ENABLED"] = "YES"
        app.launch()
        enterGuest(app)
        return app
    }

    func testLocalProviderConfirmsIndependentCustomer() throws {
        let app = try localBookingApp(latitude: 47)
        openProviderSetup(app)
        finishProviderSetup(app, description: "Barber", skill: "Barber")
        app.buttons["navigation-inbox"].tap()
        let open = app.buttons["inbox-item-open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 40))
        capture("inbox-open-local")
        open.tap()
        try sendOffer(app, suffix: "local")
        swipeBack(app)
        XCTAssertTrue(app.buttons["inbox-item-selected"].firstMatch.waitForExistence(timeout: 40))
        try confirmChosen(app, suffix: "local")
    }

    func testLocalCustomerBooksWithIndependentProvider() throws {
        let app = try localBookingApp(latitude: 44)
        try choose(app, text: "Barber under $30 in 30 minutes", name: "local", suffix: "default")
        let confirmed = app.descendants(matching: .any)["booking-confirmed"].firstMatch
        XCTAssertTrue(confirmed.waitForExistence(timeout: 45))
        reveal(confirmed, in: app, upward: false)
        let price = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS 'Price' AND label CONTAINS '12' AND label CONTAINS '500'")).firstMatch
        XCTAssertTrue(price.waitForExistence(timeout: 5))
        let starts = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Starts'")).firstMatch
        XCTAssertTrue(starts.exists)
        capture("booking-confirmed-local")
    }
    #endif

    func testBookingAccessibilityAudit() throws {
        let app = launch(largest: false, scout: true)
        enterGuest(app)
        try choose(app, text: "book barber", name: "audit", suffix: "default", offerIndex: 1)
        let reference = app.descendants(matching: .any)["booking-ref"].firstMatch
        XCTAssertTrue(reference.waitForExistence(timeout: 5))
        XCTAssertTrue(reference.label.contains("K 7 Q M"), "VoiceOver should read each reference character")
        try audit(app, "booking-pending")
        let confirmed = app.descendants(matching: .any)["booking-confirmed"].firstMatch
        XCTAssertTrue(confirmed.waitForExistence(timeout: 45))
        reveal(confirmed, in: app, upward: false)
        try audit(app, "booking-confirmed")
    }

    /// P3.S7 alternate-offer recovery: the provider released it, and the other offer is offered again.
    func testReleasedReservationReturnsToTheOtherOffers() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            try choose(app, text: "book barber release", name: "release", suffix: suffix)
            let recovery = app.descendants(matching: .any)["booking-recovery"].firstMatch
            XCTAssertTrue(recovery.waitForExistence(timeout: 45))
            XCTAssertTrue(app.buttons["offer-row"].firstMatch.exists)
            reveal(recovery, in: app, upward: false)
            capture("booking-recovery-\(suffix)")
        }
    }

    /// P3.S7: the time to confirm ran out and no other offer was left. Nothing is booked.
    func testUnconfirmedReservationEndsWithNothingBooked() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            try choose(app, text: "book barber timeout", name: "timeout", suffix: suffix)
            let ended = app.descendants(matching: .any)["booking-not-confirmed"].firstMatch
            XCTAssertTrue(ended.waitForExistence(timeout: 45))
            reveal(ended, in: app, upward: false)
            capture("booking-not-confirmed-\(suffix)")
        }
    }

    /// P3.S7: the booking persists in Activity across relaunch and detaching to Ask leaves it reachable.
    func testBookingSurvivesRelaunch() throws {
        let app = launch(largest: false, scout: true)
        enterGuest(app)
        try choose(app, text: "book barber", name: "restore", suffix: "default", offerIndex: 1)
        let confirmed = app.descendants(matching: .any)["booking-confirmed"].firstMatch
        let reference = app.descendants(matching: .any)["booking-ref"].firstMatch
        XCTAssertTrue(confirmed.waitForExistence(timeout: 45))
        XCTAssertTrue(reference.waitForExistence(timeout: 10))
        let original = reference.label
        XCTAssertFalse(original.isEmpty)
        let activity = app.buttons["navigation-activity"]
        XCTAssertTrue(activity.waitForExistence(timeout: 10))
        activity.tap()
        let startAnother = app.buttons["Start another request"]
        XCTAssertTrue(startAnother.waitForExistence(timeout: 20))
        reveal(startAnother, in: app)
        startAnother.tap()
        XCTAssertTrue(app.staticTexts["ask-home-title"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["ask-resume"].exists)
        XCTAssertFalse(app.buttons["request-cancel"].exists)
        activity.tap()
        let row = app.buttons["activity-booking"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(row.label.contains("A provider nearby"), "Expected provider name in Activity row: \(row.label)")
        XCTAssertTrue(row.label.contains("Haircut"), "Expected service name in Activity row: \(row.label)")
        XCTAssertTrue(row.label.contains("$28"), "Expected price in Activity row: \(row.label)")
        app.terminate()
        app.launchArguments.removeAll { $0 == "-plug-ui-test-reset" }
        app.launch()
        XCTAssertTrue(activity.waitForExistence(timeout: 20))
        activity.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(row.label.contains("A provider nearby"), "Expected provider name after relaunch: \(row.label)")
        XCTAssertTrue(row.label.contains("Haircut"), "Expected service name after relaunch: \(row.label)")
        XCTAssertTrue(row.label.contains("$28"), "Expected price after relaunch: \(row.label)")
        row.tap()
        XCTAssertTrue(confirmed.waitForExistence(timeout: 20))
        XCTAssertTrue(reference.waitForExistence(timeout: 10))
        XCTAssertEqual(reference.label, original)
        XCTAssertTrue(app.staticTexts["Booked with the provider"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS 'Price' AND label CONTAINS '$28'")).firstMatch.exists)
    }

    /// A guest's finished search stays in Activity after Home clears it and after a relaunch.
    func testGuestSearchesStayInActivity() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest)
            enterGuest(app)
            let activity = app.buttons["navigation-activity"]
            activity.tap()
            XCTAssertTrue(app.staticTexts["No current request"].waitForExistence(timeout: 20))
            app.buttons["navigation-ask"].tap()
            let question = "How long is the line at Walmart on Ben White, answered place"
            try submit(app, text: question)
            XCTAssertTrue(app.navigationBars["Your ask"].waitForExistence(timeout: 20))
            activity.tap()
            XCTAssertTrue(app.buttons["View request"].waitForExistence(timeout: 20))
            XCTAssertFalse(app.buttons["activity-ask"].waitForExistence(timeout: 3), "The current ask must not be repeated")
            app.terminate()
            app.launchArguments.removeAll { $0 == "-plug-ui-test-reset" }
            app.launch()
            XCTAssertTrue(activity.waitForExistence(timeout: 20))
            activity.tap()
            let row = app.buttons["activity-ask"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20))
            XCTAssertTrue(app.staticTexts["Recent asks"].exists)
            XCTAssertFalse(app.staticTexts["No current request"].exists)
            XCTAssertTrue(row.label.contains(question), row.label)
            capture("activity-recent-\(suffix)")
            try audit(app, "activity-recent-\(suffix)")
            reveal(row, in: app)
            row.tap()
            XCTAssertTrue(app.navigationBars["Your ask"].waitForExistence(timeout: 20))
            XCTAssertTrue(app.descendants(matching: .any)["place-answer-sources"].firstMatch.waitForExistence(timeout: 20))
            app.buttons["Close"].firstMatch.tap()
            XCTAssertTrue(row.waitForExistence(timeout: 20))
            app.terminate()
        }
    }

    func testHomeAndDetailsProtectConfirmedBooking() throws {
        let app = launch(largest: false, scout: true)
        enterGuest(app)
        try choose(app, text: "book barber", name: "protect", suffix: "default", offerIndex: 1)
        let confirmed = app.descendants(matching: .any)["booking-confirmed"].firstMatch
        let reference = app.descendants(matching: .any)["booking-ref"].firstMatch
        XCTAssertTrue(confirmed.waitForExistence(timeout: 45))
        XCTAssertTrue(reference.waitForExistence(timeout: 10))
        let original = reference.label
        let rawRef = original.replacingOccurrences(of: "Booking reference", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        XCTAssertFalse(rawRef.isEmpty)
        let requestID = try latestRequestID()
        swipeBack(app)
        let resume = app.buttons["ask-resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 20))
        resume.tap()
        let stop = app.buttons["request-cancel"]
        XCTAssertTrue(stop.waitForExistence(timeout: 20))
        XCTAssertEqual(stop.label, "Cancel booking")
        reveal(stop, in: app)
        stop.tap()
        let keep = app.alerts.buttons["Keep booking"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.firstMatch.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", rawRef)).firstMatch.exists,
                      "Expected cancel confirmation alert to include booking ref \(rawRef)")
        keep.tap()
        XCTAssertEqual(try cancelCount(for: requestID), 0)
        XCTAssertTrue(confirmed.waitForExistence(timeout: 10))
        XCTAssertTrue(reference.waitForExistence(timeout: 10))
        XCTAssertEqual(reference.label, original)
        let cancel = app.buttons["request-cancel"]
        reveal(cancel, in: app)
        XCTAssertEqual(cancel.label, "Cancel booking")
        cancel.tap()
        let confirm = app.alerts.buttons["Cancel booking"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.firstMatch.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", rawRef)).firstMatch.exists,
                      "Expected details cancel alert to include booking ref \(rawRef)")
        confirm.tap()
        let canceled = app.staticTexts["This request was canceled"]
        XCTAssertTrue(canceled.waitForExistence(timeout: 20))
        XCTAssertFalse(confirmed.exists)
        XCTAssertEqual(try cancelCount(for: requestID), 1)
        let refresh = app.buttons["Refresh"]
        if refresh.exists && refresh.isHittable { refresh.tap() }
        XCTAssertTrue(canceled.waitForExistence(timeout: 10))
        XCTAssertFalse(confirmed.exists)
        app.terminate()
        app.launchArguments.removeAll { $0 == "-plug-ui-test-reset" }
        app.launch()
        let activity = app.buttons["navigation-activity"]
        XCTAssertTrue(activity.waitForExistence(timeout: 20))
        activity.tap()
        XCTAssertTrue(app.staticTexts["Your requests"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Checking bookings…"].waitForNonExistence(timeout: 20))
        XCTAssertFalse(app.buttons["activity-booking"].exists)
        app.buttons["Canceled"].tap()
        let history = app.buttons["activity-booking"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 15))
        history.tap()
        XCTAssertTrue(app.navigationBars["Booking details"].waitForExistence(timeout: 10))
        let receipt = app.descendants(matching: .any)["history-reference"].firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 5))
        XCTAssertEqual(receipt.value as? String, rawRef)
        XCTAssertFalse(app.buttons["request-cancel"].exists)
    }

    func testCancelingAPendingReservation() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            try choose(app, text: "book barber cancel", name: "cancel", suffix: suffix)
            let requestID = try latestRequestID()
            let cancel = app.buttons["request-cancel"]
            let canceled = app.staticTexts["This request was canceled"]
            let pending = app.descendants(matching: .any)["booking-pending"].firstMatch
            reveal(cancel, in: app)
            XCTAssertEqual(cancel.label, "Withdraw request")
            cancel.tap()
            let keep = app.alerts.buttons["Keep request"]
            XCTAssertTrue(keep.waitForExistence(timeout: 5))
            keep.tap()
            XCTAssertEqual(try cancelCount(for: requestID), 0)
            XCTAssertTrue(pending.exists)
            cancel.tap()
            let withdraw = app.alerts.buttons["Withdraw request"]
            XCTAssertTrue(withdraw.waitForExistence(timeout: 5))
            withdraw.tap()
            XCTAssertTrue(canceled.waitForExistence(timeout: 20))
            XCTAssertEqual(try cancelCount(for: requestID), 1)
            reveal(canceled, in: app, upward: false)
            capture("booking-canceled-\(suffix)")
            let refresh = app.buttons["Refresh"]
            if refresh.exists && refresh.isHittable { refresh.tap() }
            XCTAssertTrue(canceled.waitForExistence(timeout: 10))
            XCTAssertFalse(pending.exists)
            XCTAssertFalse(app.descendants(matching: .any)["booking-confirmed"].exists)
        }
    }

    func testProviderConfirmsWhileWithdrawingDoesNotCancel() throws {
        let app = launch(largest: false, scout: true)
        enterGuest(app)
        try choose(app, text: "book barber cancel", name: "race", suffix: "default")
        let pending = app.descendants(matching: .any)["booking-pending"].firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 10))
        let requestID = try latestRequestID()
        let cancel = app.buttons["request-cancel"]
        reveal(cancel, in: app)
        XCTAssertEqual(cancel.label, "Withdraw request")
        cancel.tap()
        let withdraw = app.alerts.buttons["Withdraw request"]
        XCTAssertTrue(withdraw.waitForExistence(timeout: 5))
        try forceConfirm(requestID)
        withdraw.tap()
        let serverConflict = app.staticTexts["Your booking changed. Nothing was canceled. Review its current status before deciding."]
        let localGuard = app.staticTexts["Your request changed. Review it before canceling."]
        XCTAssertTrue(until({ serverConflict.exists || localGuard.exists }, timeout: 10),
                      "Expected booking-changed protection message when provider confirmed mid-dialog")
        let confirmed = app.descendants(matching: .any)["booking-confirmed"].firstMatch
        XCTAssertTrue(confirmed.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["This request was canceled"].exists)
    }

    func testProviderDisputesRatingAndSeesHold() throws {
        let app = launch(largest: false, ratings: true, scout: true)
        enterGuest(app)
        becomeProvider(app, description: "Haircuts and fades, inbox test")
        app.buttons["navigation-inbox"].tap()
        let reviews = app.buttons["Ratings and reviews"]
        XCTAssertTrue(reviews.waitForExistence(timeout: 15))
        reveal(reviews, in: app)
        reviews.tap()
        let dispute = app.buttons["Dispute rating"]
        XCTAssertTrue(app.staticTexts["Verified provider"].waitForExistence(timeout: 15))
        XCTAssertTrue(dispute.waitForExistence(timeout: 15))
        reveal(dispute, in: app)
        capture("provider-rating")
        let older = app.buttons["older-reviews"]
        for _ in 0..<6 where !older.exists { app.swipeUp() }
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        reveal(older, in: app)
        older.tap()
        let last = app.staticTexts["Earlier booking 10"]
        for _ in 0..<3 where !last.exists { app.swipeUp() }
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertFalse(older.exists)
        capture("provider-older-reviews")
        for _ in 0..<6 where !dispute.exists { app.swipeDown() }
        reveal(dispute, in: app, upward: false)
        dispute.tap()
        let submit = app.buttons["Submit dispute"]
        XCTAssertTrue(submit.waitForExistence(timeout: 10))
        XCTAssertFalse(submit.isEnabled)
        let reason = app.descendants(matching: .any)["dispute-reason"].firstMatch
        reason.tap()
        reason.typeText("This is a different booking.")
        reveal(submit, in: app)
        capture("dispute-reason")
        submit.tap()
        XCTAssertTrue(app.staticTexts["Under review"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Not counted"].exists)
        XCTAssertFalse(dispute.exists)
        capture("dispute-held")
    }

    /// Figure A2, P3.S16: a matched request, the offer composer, the offer-sent state, and the
    /// confirmation the provider owes once the asker chose their offer.
    func testProviderInboxSendsAnOfferAndConfirmsABooking() throws {
        let app = launch(largest: false, scout: true)
        enterGuest(app)
        becomeProvider(app, description: "Haircuts and fades, inbox test")
        app.buttons["navigation-inbox"].tap()
        let open = app.buttons["inbox-item-open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["inbox-item-declined"].exists)
        open.tap()
        try sendOffer(app, suffix: nil)
        swipeBack(app)
        try confirmChosen(app, suffix: nil)
    }

    /// §16.8 evidence for every provider state, at default and the largest text size: loading,
    /// rate limited, failed, the list, an open request, the decline dialog, declined, the composer
    /// error, offer sent, chosen, confirmed, missed, not chosen and closed.
    func testProviderInboxStatesEvidence() throws {
        for largest in [false, true] {
            let suffix = largest ? "largest" : "default"
            let app = launch(largest: largest, scout: true)
            enterGuest(app)
            becomeProvider(app, description: "Haircuts and fades, inbox states")
            app.buttons["navigation-inbox"].tap()
            // The fixture server answers the first load slowly, then a refresh with 429, then 500.
            let loading = app.staticTexts["Checking your inbox"]
            if loading.waitForExistence(timeout: 3) { capture("inbox-loading-\(suffix)") }
            XCTAssertTrue(app.buttons["inbox-item-open"].firstMatch.waitForExistence(timeout: 20))
            let limited = app.staticTexts["Too many tries. Wait, then try again."]
            // Coming back to the app reloads the Inbox: the server answers 429, then 500, then the list.
            // Reloading this way, not with Try again, because the per-second countdowns can keep a
            // synthesized tap waiting for the app to settle.
            func reload(until element: XCUIElement) {
                for _ in 0..<2 where !element.exists {
                    XCUIDevice.shared.press(.home)
                    app.activate()
                    _ = element.waitForExistence(timeout: 8)
                }
            }
            reload(until: limited)
            XCTAssertTrue(limited.waitForExistence(timeout: 20))
            XCTAssertTrue(app.buttons["Try again"].exists)
            capture("inbox-rate-limited-\(suffix)")
            let failed = app.staticTexts["We couldn’t load your inbox."]
            reload(until: failed)
            XCTAssertTrue(failed.waitForExistence(timeout: 20))
            capture("inbox-error-\(suffix)")
            XCUIDevice.shared.press(.home)
            app.activate()
            XCTAssertTrue(failed.waitForNonExistence(timeout: 20))
            let open = app.buttons["inbox-item-open"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 20))
            app.swipeDown()
            capture("inbox-list-\(suffix)")
            for _ in 0..<3 { app.swipeUp() }
            capture("inbox-list-more-\(suffix)", onlyIfChanged: true)

            reveal(open, in: app, upward: false)
            open.tap()
            XCTAssertTrue(app.buttons["offer-send"].waitForExistence(timeout: 20))
            capture("inbox-open-\(suffix)")
            let decline = app.buttons["inbox-decline"]
            reveal(decline, in: app)
            decline.tap()
            let tooFar = app.buttons["Too far"]
            XCTAssertTrue(tooFar.waitForExistence(timeout: 10))
            capture("inbox-decline-dialog-\(suffix)")
            tooFar.tap()
            let declined = app.staticTexts["You declined"]
            XCTAssertTrue(declined.waitForExistence(timeout: 20))
            reveal(declined, in: app)
            capture("inbox-declined-\(suffix)")
            swipeBack(app)

            let next = app.buttons["inbox-item-open"].firstMatch
            XCTAssertTrue(next.waitForExistence(timeout: 20))
            reveal(next, in: app, upward: false)
            next.tap()
            try sendOffer(app, suffix: suffix)
            swipeBack(app)
            try confirmChosen(app, suffix: suffix)
            swipeBack(app)

            for (status, title, name) in [("expired", "Missed", "missed"), ("not_chosen", "Not chosen", "not-chosen"),
                                          ("closed", "Closed", "closed")] {
                let row = app.buttons["inbox-item-\(status)"].firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 20))
                reveal(row, in: app)
                row.tap()
                let notice = app.staticTexts[title].firstMatch
                XCTAssertTrue(notice.waitForExistence(timeout: 20))
                reveal(notice, in: app)
                capture("inbox-\(name)-\(suffix)")
                swipeBack(app)
            }
        }
    }

    /// Zero is invalid. A valid quote above the customer’s budget can be sent.
    private func sendOffer(_ app: XCUIApplication, suffix: String?) throws {
        let price = app.textFields["Your price in dollars"]
        XCTAssertTrue(price.waitForExistence(timeout: 20))
        let send = app.buttons["offer-send"]
        reveal(price, in: app, upward: false)
        price.tap()
        price.typeText("00")
        dismissKeyboard(app)
        reveal(send, in: app)
        send.tap()
        let invalidPrice = app.staticTexts["Enter a positive price in dollars and cents."]
        XCTAssertTrue(invalidPrice.waitForExistence(timeout: 10))
        reveal(invalidPrice, in: app, upward: false)
        if let suffix { capture("inbox-composer-error-\(suffix)") }
        reveal(price, in: app, upward: false)
        price.tap()
        price.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue + "12500")
        let entered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "12500"), object: price)
        XCTAssertEqual(XCTWaiter.wait(for: [entered], timeout: 5), .completed)
        dismissKeyboard(app)
        reveal(send, in: app)
        send.tap()
        let sent = app.descendants(matching: .any)["inbox-offer-sent"].firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Offer sent"].firstMatch.exists)
        reveal(sent, in: app)
        capture("inbox-offer-sent-\(suffix ?? "default")")
    }

    /// The asker chose this provider's offer: confirm it before confirm_by.
    private func confirmChosen(_ app: XCUIApplication, suffix: String?) throws {
        let chosen = app.buttons["inbox-item-selected"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 20))
        reveal(chosen, in: app)
        chosen.tap()
        let confirm = app.buttons["inbox-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 20))
        if suffix == "local" {
            let price = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS 'Agreed price' AND label CONTAINS '12' AND label CONTAINS '500'")).firstMatch
            XCTAssertTrue(price.waitForExistence(timeout: 5))
        }
        capture("inbox-chosen-\(suffix ?? "default")")
        reveal(confirm, in: app)
        capture("inbox-chosen-actions-\(suffix ?? "default")", onlyIfChanged: true)
        confirm.tap()
        let confirmed = app.staticTexts["You confirmed"]
        XCTAssertTrue(confirmed.waitForExistence(timeout: 20))
        reveal(confirmed, in: app, upward: false)
        capture("inbox-confirmed-\(suffix ?? "default")")
    }

    /// Offers a service from the Ask tab; the description picks the fixture server's inbox mode.
    /// Provider setup is reached from Profile; Home no longer has an "Offer your services" row.
    private func openProviderSetup(_ app: XCUIApplication, openProfile: Bool = true) {
        if openProfile { app.buttons["navigation-profile"].tap() }
        let offer = app.buttons["profile-provider-action"]
        XCTAssertTrue(offer.waitForExistence(timeout: 20))
        reveal(offer, in: app)
        offer.tap()
    }

    private func becomeProvider(_ app: XCUIApplication, description: String) {
        openProviderSetup(app)
        finishProviderSetup(app, description: description)
    }

    private func finishProviderSetup(_ app: XCUIApplication, description: String, skill: String = "Braids") {
        let describe = app.descendants(matching: .any).matching(identifier: "provider-description").firstMatch
        XCTAssertTrue(describe.waitForExistence(timeout: 20))
        describe.tap()
        describe.typeText(description)
        dismissKeyboard(app)
        let find = app.buttons["Find my skills"]
        reveal(find, in: app)
        find.tap()
        XCTAssertTrue(app.buttons[skill].waitForExistence(timeout: 20))
        // The full walkthrough has already acquired a location when submitting an ask.
        let located = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Current approximate location'")).firstMatch
        if !located.exists {
            let base = app.buttons["Use my approximate location"]
            reveal(base, in: app)
            base.tap()
            allowLocation(unless: { located.exists })
            for _ in 0..<2 where !located.waitForExistence(timeout: 20) {
                reveal(base, in: app)
                base.tap()
            }
        }
        XCTAssertTrue(located.waitForExistence(timeout: 20))
        let save = app.buttons["provider-save"]
        reveal(save, in: app)
        save.tap()
        XCTAssertTrue(app.buttons["navigation-inbox"].waitForExistence(timeout: 20))
    }

    /// Opens an offer once the request is ranked, chooses it, and waits for the pending reservation.
    private func choose(_ app: XCUIApplication, text: String, name: String, suffix: String, offerIndex: Int = 0) throws {
        try submit(app, text: text)
        let details = app.buttons.matching(identifier: "offer-row").element(boundBy: offerIndex)
        XCTAssertTrue(details.waitForExistence(timeout: 20))
        reveal(details, in: app)
        details.tap()
        let choose = app.buttons["offer-choose"]
        XCTAssertTrue(choose.waitForExistence(timeout: 30))
        if name == "local" {
            XCTAssertTrue(app.staticTexts["offer-above-budget"].waitForExistence(timeout: 5))
        }
        capture("offer-detail-\(name)-\(suffix)")
        // Hold at the end of the drag so the tap cannot merely stop a decelerating sheet.
        for _ in 0..<8 where !choose.isHittable {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -440)),
                        withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        XCTAssertTrue(choose.isHittable)
        capture("offer-choose-\(name)-\(suffix)", onlyIfChanged: true)
        choose.tap()
        let pending = app.descendants(matching: .any)["booking-pending"].firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 20))
        capture("booking-pending-\(name)-\(suffix)")
    }

    private func walk(largest: Bool) throws {
        let suffix = largest ? "largest" : "default"
        let app = launch(largest: largest, scout: true)
        enterGuest(app)
        capture("ask-\(suffix)")

        // Figure A2: offer a service on this same account; the Inbox tab appears after.
        openProviderSetup(app)
        let describe = app.descendants(matching: .any).matching(identifier: "provider-description").firstMatch
        XCTAssertTrue(describe.waitForExistence(timeout: 20))
        describe.tap()
        describe.typeText("I do knotless braids, wig installs and crochet locs")
        dismissKeyboard(app)
        let find = app.buttons["Find my skills"]
        reveal(find, in: app)
        find.tap()
        XCTAssertTrue(app.buttons["Braids"].waitForExistence(timeout: 20))
        capture("provider-skills-\(suffix)")
        // A word PLUG does not list becomes the provider's own skill on a tap (ADR-011).
        let own = app.buttons["chimney sweeping"]
        reveal(own, in: app)
        own.tap()
        // Capture the settled selected state, not the press highlight.
        _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: own)], timeout: 3)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(own.isSelected)
        capture("provider-own-skill-\(suffix)")
        // Optional public fields stay tucked away until the provider chooses them.
        let business = app.staticTexts["provider-business-section"]
        reveal(business, in: app)
        business.tap()
        let businessName = app.textFields["Business name (optional)"]
        reveal(businessName, in: app)
        XCTAssertTrue(businessName.exists)
        capture("provider-business-expanded-\(suffix)")
        reveal(business, in: app, upward: false)
        business.tap()
        XCTAssertFalse(businessName.exists)
        let located = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Current approximate location'")).firstMatch
        if !located.exists {
            let base = app.buttons["Use my approximate location"]
            reveal(base, in: app)
            base.tap()
            allowLocation(unless: { located.exists })
            // The simulator's one-shot location occasionally answers "unknown"; ask again before failing.
            for _ in 0..<2 where !located.waitForExistence(timeout: 20) {
                reveal(base, in: app)
                base.tap()
            }
        }
        XCTAssertTrue(located.waitForExistence(timeout: 20))
        let save = app.buttons["provider-save"]
        reveal(save, in: app)
        capture("provider-setup-\(suffix)")
        save.tap()
        let inbox = app.buttons["navigation-inbox"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 20))
        inbox.tap()
        XCTAssertTrue(app.descendants(matching: .any)["inbox-empty"].waitForExistence(timeout: 20))
        capture("inbox-\(suffix)")
        app.buttons["navigation-ask"].tap()

        // One clarifying question, then offers with their evidence.
        try submit(app, text: "clarify this for me")
        let barber = app.buttons["Barber"]
        XCTAssertTrue(barber.waitForExistence(timeout: 12))
        reveal(barber, in: app)
        capture("clarification-\(suffix)")
        barber.tap()
        let details = app.buttons["offer-row"].firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 20))
        // Counts tick to the server's numbers; capture once they have settled. A request that
        // already has its offers shows no counts, and there is nothing to wait for.
        let notified = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Notified'")).firstMatch
        _ = until({ !notified.exists || !notified.label.hasSuffix(" 0") }, timeout: 20)
        capture("results-\(suffix)")
        reveal(details, in: app)
        details.tap()
        XCTAssertTrue(app.navigationBars["Offer"].waitForExistence(timeout: 20))
        capture("offer-detail-\(suffix)")
        openDetails(app, expecting: "How choosing works", name: "offer-details-\(suffix)", inSheet: true)
        closeOffer(app)
        XCTAssertTrue(app.buttons["offer-row"].firstMatch.waitForExistence(timeout: 20))
        openDetails(app, expecting: "What happens next", name: "ask-details-\(suffix)")
        stopAndRestart(app, suffix: suffix)

        try submit(app, text: "progress barber")
        let progress = app.descendants(matching: .any)["request-progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 20))
        app.swipeDown()
        capture("progress-\(suffix)")
        // Swiping back from a request that is still asking keeps it running and reachable.
        swipeBack(app)
        let resume = app.buttons["ask-resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 20))
        capture("resume-\(suffix)")
        reveal(resume, in: app, upward: false)
        resume.tap()
        XCTAssertTrue(app.descendants(matching: .any)["request-progress"].waitForExistence(timeout: 20))
        stopAndRestart(app, suffix: suffix)

        try submit(app, text: "empty barber")
        let edit = app.buttons["request-edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Offer this service"].exists)
        reveal(edit, in: app)
        capture("empty-\(suffix)")
        edit.tap()
        let draft = app.descendants(matching: .any)["request-text"].firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        XCTAssertEqual(draft.value as? String, "empty barber")
        XCTAssertFalse(app.buttons["ask-resume"].exists)

        try submit(app, text: "restricted request")
        let error = app.staticTexts["PLUG cannot help with this request. Nobody was contacted."]
        XCTAssertTrue(error.waitForExistence(timeout: 20))
        reveal(error, in: app)
        capture("restricted-\(suffix)")

        // Figure A1 screens 2 and 4 for a place question: real counts, then Unknown and the dashed web answer.
        try submit(app, text: "How long is the line at Walmart right now?")
        XCTAssertTrue(app.descendants(matching: .any)["place-progress"].waitForExistence(timeout: 20))
        capture("place-asking-\(suffix)")
        XCTAssertTrue(app.staticTexts["No replies yet"].waitForExistence(timeout: 20))
        let web = app.staticTexts["Usually busy at this hour"]
        reveal(web, in: app)
        capture("place-web-\(suffix)")
        openDetails(app, expecting: "What happens next", name: "place-details-\(suffix)")
        askAgain(app)

        // Unknown on its own: nobody answered and there is no web summary either.
        try submit(app, text: "How long is the line at Walmart right now? no web")
        XCTAssertTrue(app.staticTexts["No replies yet"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.staticTexts["From the web"].exists)
        capture("place-unknown-\(suffix)")
        askAgain(app)

        try submit(app, text: "cached barber")
        XCTAssertTrue(app.buttons["offer-row"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["Refresh"].tap()
        let cached = app.staticTexts["Saved result. Refresh to check it is still current."]
        XCTAssertTrue(cached.waitForExistence(timeout: 20))
        reveal(cached, in: app, upward: false)
        capture("cached-error-\(suffix)")
    }

    private var fixtureBaseURLString: String {
        if let custom = ProcessInfo.processInfo.environment["PLUG_FIXTURE_URL"],
           URL(string: custom)?.host == "127.0.0.1" {
            return custom
        }
        return "http://127.0.0.1:18084"
    }

    private func fixtureControlRequest(_ method: String, path: String) throws -> (status: Int, json: [String: Any]) {
        let base = try XCTUnwrap(URL(string: fixtureBaseURLString + path))
        var request = URLRequest(url: base)
        request.httpMethod = method
        request.timeoutInterval = 5
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<(Int, Data), Error> = .failure(URLError(.timedOut))
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome = .failure(error)
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            outcome = .success((status, data ?? Data()))
        }
        task.resume()
        let waited = semaphore.wait(timeout: .now() + 5)
        if waited != .success {
            task.cancel()
            throw URLError(.timedOut)
        }
        let (status, data) = try outcome.get()
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (status, object)
    }

    private func cancelCount(for requestID: String) throws -> Int {
        let response = try fixtureControlRequest("GET", path: "/__test/cancel-count/\(requestID)")
        XCTAssertEqual(response.status, 200)
        return try XCTUnwrap(response.json["count"] as? Int)
    }

    private func latestRequestID() throws -> String {
        let response = try fixtureControlRequest("GET", path: "/__test/latest-request")
        XCTAssertEqual(response.status, 200)
        return try XCTUnwrap(response.json["request_id"] as? String)
    }

    private func forceConfirm(_ requestID: String) throws {
        let response = try fixtureControlRequest("POST", path: "/__test/confirm/\(requestID)")
        XCTAssertEqual(response.status, 200)
    }

    private func launch(largest: Bool, safety: Bool = false, ratings: Bool = false, live: Bool = false, scout: Bool = false, closed: Bool = false, neighbors: Bool = false, oldConsent: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-plug-ui-test-reset"]
        if largest { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        // TEST_RUNNER_PLUG_FIXTURE_URL lets a second checkout use its own fixture server port. Only a
        // loopback server is accepted: these synthetic states must never reach a real backend.
        var api = fixtureBaseURLString
        if scout { api += "/scout-fixture" }
        if closed { api += "/closed-fixture" }
        if oldConsent { api += "/old-consent-fixture" }
        if safety { app.launchEnvironment["PLUG_ACCOUNT_SAFETY_ENABLED"] = "YES" }
        if ratings { app.launchEnvironment["PLUG_RATINGS_ENABLED"] = "YES" }
        if live { app.launchEnvironment["PLUG_LIVE_CHECKS_ENABLED"] = "YES" }
        if neighbors { app.launchEnvironment["PLUG_NEIGHBORS_ENABLED"] = "YES" }
        app.launchEnvironment["PLUG_API_URL"] = api
        app.launchEnvironment["PLUG_REQUESTS_V2_ENABLED"] = "YES"
        app.launch()
        return app
    }
    private func enterGuest(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["Continue as guest"].waitForExistence(timeout: 20))
        let guest = app.buttons["Continue as guest"]
        XCTAssertFalse(guest.isEnabled)
        confirmAdult(app)
        reveal(guest, in: app)
        guest.tap()
        XCTAssertTrue(app.staticTexts["ask-home-title"].waitForExistence(timeout: 15))
    }
    private func submit(_ app: XCUIApplication, text: String) throws {
        let field = app.descendants(matching: .any).matching(identifier: "request-text").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        reveal(field, in: app, upward: false)
        // Rejected drafts remain editable until cleared.
        let clear = app.buttons["request-clear"]
        if clear.exists { clear.tap() }
        field.tap()
        field.typeText(text)
        XCTAssertEqual(field.value as? String, text)
        XCTAssertFalse(app.staticTexts["PLUG cannot help with this request. Nobody was contacted."].exists)
        dismissKeyboard(app)
        let ask = app.buttons["ask-submit"]
        reveal(ask, in: app, upward: false)
        ask.tap()
        // The simulator's location service occasionally answers a one-shot request with
        // "unknown"; the app then offers the address path. Ask again before failing. Leaving
        // the composer means the ask went through, so neither wait runs its full length.
        let address = app.descendants(matching: .any).matching(identifier: "request-address").firstMatch
        allowLocation(unless: { address.exists || !ask.exists })
        if until({ address.exists || !ask.exists }, timeout: 3), address.exists {
            reveal(ask, in: app, upward: false)
            ask.tap()
        }
    }
    /// Back to the previous screen with the edge swipe a person uses. On a physical iPhone with
    /// iOS 26.7 the synthesized swipe is sometimes ignored, so the screen is checked, the swipe
    /// tried once more, and then the visible back button is tapped.
    private func swipeBack(_ app: XCUIApplication) {
        let bar = app.navigationBars.firstMatch
        let title = bar.exists ? bar.identifier : ""
        for _ in 0..<2 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)))
            if title.isEmpty { return }
            let left = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                 object: app.navigationBars[title])
            if XCTWaiter().wait(for: [left], timeout: 2) == .completed { return }
        }
        let back = app.navigationBars[title].buttons.firstMatch
        if back.exists { back.tap() }
    }
    /// Opens "Details", waits for its content (and the map's tiles) to settle, captures it and closes it.
    private func openDetails(_ app: XCUIApplication, expecting text: String, name: String, inSheet: Bool = false) {
        let button = app.buttons["details"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        // Inside a sheet the bottom bar is covered, so only hittability matters there.
        if inSheet { for _ in 0..<8 where !button.isHittable { app.swipeUp() } } else { reveal(button, in: app) }
        button.tap()
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 20))
        RunLoop.current.run(until: Date().addingTimeInterval(2.5))
        capture(name)
        // The offer sheet underneath also has a Close button: use the one that can be tapped.
        let closes = app.buttons.matching(identifier: "Close")
        func topClose() -> XCUIElement { closes.allElementsBoundByIndex.first(where: \.isHittable) ?? closes.firstMatch }
        for _ in 0..<8 where !topClose().isHittable { app.swipeUp() }
        topClose().tap()
        XCTAssertTrue(app.staticTexts[text].waitForNonExistence(timeout: 10))
    }
    /// The offer is a sheet over the results; its Close button closes it.
    private func closeOffer(_ app: XCUIApplication) {
        let done = app.navigationBars["Offer"].buttons["Close"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        done.tap()
        XCTAssertTrue(app.navigationBars["Offer"].waitForNonExistence(timeout: 10))
    }
    /// Answers the location prompt if it appears. The app asks for permission before it moves
    /// on, so once `settled` holds no prompt is coming and the wait ends there.
    private func allowLocation(unless settled: @escaping () -> Bool) {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if until({ allow.exists || settled() }, timeout: 2), allow.exists { allow.tap() }
    }
    /// True as soon as `condition` holds, false if it still does not after `timeout` seconds.
    private func until(_ condition: @escaping () -> Bool, timeout: TimeInterval) -> Bool {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter().wait(for: [met], timeout: timeout) == .completed
    }
    private func dismissKeyboard(_ app: XCUIApplication) {
        let done = app.toolbars.buttons["Done"]
        if done.waitForExistence(timeout: 2) { done.tap() }
        // The keyboard animates away; wait for it so a following scroll is not hidden behind it.
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 0"), object: app.keyboards)
        if XCTWaiter().wait(for: [gone], timeout: 3) != .completed, done.exists { done.tap() }
    }
    private func stopAndRestart(_ app: XCUIApplication, suffix: String) {
        let stop = app.buttons["request-cancel"]
        let stopped = app.staticTexts["You stopped asking"]
        // Offers arriving re-lay out the page, so a tap can land as the button moves. Stopping is
        // idempotent on the server, so tap again if the first one did not take.
        for _ in 0..<3 where !stopped.exists && stop.exists {
            reveal(stop, in: app)
            stop.tap()
            _ = stopped.waitForExistence(timeout: 8)
        }
        XCTAssertTrue(stopped.waitForExistence(timeout: 20))
        reveal(stopped, in: app, upward: false)
        capture("stopped-\(suffix)")
        askAgain(app)
    }
    private func askAgain(_ app: XCUIApplication) {
        let again = app.buttons["Ask something else"]
        reveal(again, in: app)
        again.tap()
        XCTAssertTrue(app.staticTexts["ask-home-title"].waitForExistence(timeout: 20))
    }
    /// Scrolls in the preferred direction first, then the other: at the largest text size a
    /// control that is normally on screen can sit on either side of the viewport.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upward: Bool = true) {
        // Polling re-renders the answer screen; asking for hittability while a control has
        // no frame yet fails outright instead of returning false.
        let settled = XCTNSPredicateExpectation(
            predicate: NSPredicate { candidate, _ in
                guard let candidate = candidate as? XCUIElement, candidate.exists else { return false }
                return !candidate.frame.isEmpty
            }, object: element)
        _ = XCTWaiter().wait(for: [settled], timeout: 5)
        // Page content may scroll beneath the bottom navigation, as on any iOS tab bar, and
        // beneath the top navigation bar, which XCTest still reports as hittable; a tap there
        // lands on the bar. A control counts as reachable only when it is clear of both bars.
        func clear() -> Bool {
            guard element.isHittable else { return false }
            // Navigation bars end well above 200 pt; skip their queries for anything lower. A tap
            // lands mid-way down the visible part, so only that point has to clear the bar.
            let visible = element.frame.intersection(app.frame)
            if visible.minY < 200 {
                let top = app.navigationBars.allElementsBoundByIndex.filter { $0.isHittable }.map(\.frame)
                if top.contains(where: { !$0.contains(element.frame) && visible.midY < $0.maxY }) { return false }
            }
            let bar = app.buttons["navigation-ask"]
            guard bar.exists, !bar.frame.isEmpty else { return true }
            return element.frame.midY < bar.frame.minY - 4
        }
        for direction in [upward, !upward] {
            for _ in 0..<24 where !clear() {
                // Keep tall Dynamic Type cards in view instead of flicking past their buttons,
                // dragging in the leading paper gutter outside cards and disclosures. Not the
                // trailing edge: a press there lands on the visible scroll indicator once its thumb
                // reaches the start point, and the drag then scrubs the page back to the top.
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: direction ? 0.73 : 0.3))
                let delta = app.frame.height * (direction ? -0.4 : 0.4)
                start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            if clear() { return }
        }
        let bar = app.buttons["navigation-ask"]
        XCTAssertTrue(clear(), "Expected control to remain reachable when scrolling: element \(element.frame) hittable \(element.isHittable), bar \(bar.exists ? "\(bar.frame) hittable \(bar.isHittable)" : "absent"), window \(app.frame)")
    }
    private var lastCapture: Data?

    /// Polls until the element's frame is unchanged for two reads, or `max` seconds pass (the old fixed wait).
    private func waitUntilStill(_ element: XCUIElement, max: TimeInterval) {
        let end = Date().addingTimeInterval(max)
        var last = element.frame
        while Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let now = element.frame
            if now == last { return }
            last = now
        }
    }

    /// A second view of the same state is kept only when the screen moved. At default text size
    /// the lower part is often already on screen, and an identical file is not evidence of anything.
    private func capture(_ name: String, onlyIfChanged: Bool = false) {
        let shot = XCUIScreen.main.screenshot()
        if onlyIfChanged && shot.pngRepresentation == lastCapture { return }
        lastCapture = shot.pngRepresentation
        let attachment = XCTAttachment(screenshot: shot)
        let prefix = name.hasPrefix("settings-") ? "synthetic-p5" : (name.hasPrefix("place-") || name.hasPrefix("live-")) ? "synthetic-p4" : name.contains("-local") ? "local-p3" : "synthetic-p2"
        attachment.name = "\(prefix)-\(name).png"
        // Gate evidence exports these from the result bundle; smoke runs drop them when the test passes.
        attachment.lifetime = ProcessInfo.processInfo.environment["PLUG_UI_KEEP_SHOTS"] == "1" ? .keepAlways : .deleteOnSuccess
        add(attachment)
    }
}
