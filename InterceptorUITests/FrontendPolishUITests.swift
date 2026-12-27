//
//  FrontendPolishUITests.swift
//  InterceptorUITests
//

import XCTest

/// First-launch, Settings, iPad split view and modal dismissal journeys.
final class FrontendPolishUITests: XCTestCase {
    @MainActor
    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testFirstLaunchOnboardingConsentToCaptureSetupAndDismiss() {
        XCUIDevice.shared.orientation = .portrait
        let app = makeApp()
        app.launch()
        defer { app.terminate() }
        returnToConsentGate(app)

        XCTAssertTrue(app.navigationBars["Data Use & Consent"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.scrollViews["consent.disclosure"].exists)
        let agree = app.buttons["Agree"]
        XCTAssertTrue(agree.isHittable)
        XCTAssertFalse(app.buttons["Close"].exists, "The first-launch gate cannot be dismissed")
        XCTAssertFalse(tab(app, named: "Settings").exists, "The main UI is blocked until consent")
        attach("First launch consent gate")
        agree.tap()

        XCTAssertTrue(app.navigationBars["Home"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Captured Requests"].waitForExistence(timeout: 5),
                      "The empty state requires a simulator without saved capture history")
        let setUp = app.buttons["home.captureSetup"]
        XCTAssertTrue(setUp.waitForExistence(timeout: 5))
        XCTAssertEqual(setUp.label, "Set Up Capture")
        attach("Home empty state")
        setUp.tap()

        XCTAssertTrue(app.staticTexts["Step 1 of 6"].waitForExistence(timeout: 5))
        assertNotificationStage(app)
        let close = app.buttons["Close"]
        XCTAssertTrue(close.isHittable)
        attach("Capture Setup first step")
        close.tap()

        XCTAssertTrue(app.staticTexts["Step 1 of 6"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Home"].waitForExistence(timeout: 5))
        XCTAssertTrue(setUp.waitForExistence(timeout: 5))
        XCTAssertTrue(setUp.isHittable)
    }

    @MainActor
    func testSettingsNavigationAndLocalizedSSLProxyingEdit() {
        XCUIDevice.shared.orientation = .portrait
        let app = makeApp()
        app.launch()
        defer { app.terminate() }
        openSettings(app)

        XCTAssertEqual(reach(app.buttons["settings.captureSetup"], in: app).identifier, "settings.captureSetup")
        reach(app.buttons["SSL Proxying List"], in: app)
        reach(app.buttons["settings.plugins"], in: app)
        XCTAssertEqual(app.buttons["settings.plugins"].label, "Plugins")
        reach(app.buttons["Data Use & Consent"], in: app)
        attach("Settings entries")

        reach(app.buttons["SSL Proxying List"], in: app).tap()
        XCTAssertTrue(app.navigationBars["SSL Proxying List"].waitForExistence(timeout: 5))
        let edit = app.buttons["ssl.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        XCTAssertNotEqual(edit.label, "SSL_LIST_EDIT", "The raw localization key must not be shown")
        XCTAssertEqual(edit.label, "Edit")
        let addHost = app.buttons["ssl.add"]
        XCTAssertFalse(addHost.exists, "Add belongs to edit mode")

        edit.tap()
        XCTAssertTrue(addHost.waitForExistence(timeout: 5))
        XCTAssertEqual(addHost.label, "Add Host")
        XCTAssertEqual(edit.label, "Done")
        attach("SSL Proxying List editing")
        edit.tap()
        XCTAssertTrue(addHost.waitForNonExistence(timeout: 5))
        XCTAssertEqual(edit.label, "Edit")
    }

    @MainActor
    func testIPadSplitViewDetailPlaceholders() throws {
        try XCTSkipUnless(isPad, "Split view detail placeholders are only shown on iPad")
        XCUIDevice.shared.orientation = .portrait
        let app = makeApp()
        app.launch()
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        agreeIfNeeded(app)

        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            rotate(app, to: orientation)
            let name = orientation == .portrait ? "portrait" : "landscape"

            tab(app, named: "Home").tap()
            assertRendered(app.staticTexts["Select a Host"], in: app, "Home detail title, \(name)")
            assertRendered(app.descendants(matching: .any).matching(identifier: "home.detailPlaceholder").firstMatch,
                           in: app, "Home detail placeholder, \(name)")
            attach("Home detail placeholder \(name)")

            tab(app, named: "Settings").tap()
            assertRendered(app.staticTexts["Select a Setting"], in: app, "Settings detail title, \(name)")
            attach("Settings detail placeholder \(name)")
        }
    }

    @MainActor
    func testPluginsBrowserAndDataUseSheetDismissal() {
        XCUIDevice.shared.orientation = .portrait
        let app = makeApp()
        app.launch()
        defer { app.terminate() }
        openSettings(app)

        reach(app.buttons["settings.plugins"], in: app).tap()
        let sources = pluginDestination("sources", title: "Sources", in: app)
        XCTAssertTrue(sources.waitForExistence(timeout: 5))
        let packages = pluginDestination("packages", title: "Packages", in: app)
        XCTAssertTrue(packages.waitForExistence(timeout: 5))
        XCTAssertTrue(element("plugins.sources", in: app).waitForExistence(timeout: 5))
        attach("Plugins Sources")
        packages.tap()
        XCTAssertTrue(element("plugins.packages", in: app).waitForExistence(timeout: 5))
        attach("Plugins Packages")

        let pluginsClose = app.buttons.matching(identifier: "plugins.close")
        XCTAssertTrue(pluginsClose.firstMatch.waitForExistence(timeout: 5))
        guard let closeBrowser = pluginsClose.allElementsBoundByIndex.first(where: \.isHittable) else {
            XCTFail("The plugin browser must offer a hittable Close button")
            return
        }
        closeBrowser.tap()
        XCTAssertTrue(pluginsClose.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))

        reach(app.buttons["Data Use & Consent"], in: app).tap()
        XCTAssertTrue(app.navigationBars["Data Use & Consent"].waitForExistence(timeout: 5))
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        attach("Data Use sheet")
        close.tap()
        XCTAssertTrue(app.navigationBars["Data Use & Consent"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Agree"].exists, "Closing the sheet must retain consent")
    }

    // MARK: - Helpers

    /// English launch with proxy list and plugin storage isolated from other runs.
    @MainActor
    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication()
        let suite = "Interceptor.UITests.\(UUID().uuidString)"
        app.launchEnvironment["INTERCEPTOR_TEST_PROXY_SUITE"] = suite
        app.launchEnvironment["INTERCEPTOR_TEST_AUTOMATION_STORE"] = suite
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        return app
    }

    /// Withdraws any earlier consent, then relaunches so that tab selection starts fresh as on a first launch.
    @MainActor
    private func returnToConsentGate(_ app: XCUIApplication) {
        let agree = app.buttons["Agree"]
        if agree.waitForExistence(timeout: 3) {
            return
        }
        openSettings(app)
        reach(app.buttons["Data Use & Consent"], in: app).tap()
        let disagree = app.navigationBars.buttons["consent.withdraw"]
        XCTAssertTrue(disagree.waitForExistence(timeout: 5))
        XCTAssertEqual(disagree.label, "Disagree")
        disagree.tap()
        let confirm = app.alerts.buttons["Withdraw Consent"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(agree.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(agree.waitForExistence(timeout: 5), "Withdrawal must persist across launches")
    }

    /// iPadOS exposes its top tabs as ordinary buttons, rather than a TabBar.
    @MainActor
    private func tab(_ app: XCUIApplication, named name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch
    }

    @MainActor
    private func agreeIfNeeded(_ app: XCUIApplication) {
        let agree = app.buttons["Agree"]
        if agree.waitForExistence(timeout: 3) {
            agree.tap()
        }
        XCTAssertTrue(tab(app, named: "Settings").waitForExistence(timeout: 5))
    }

    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        agreeIfNeeded(app)
        tab(app, named: "Settings").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    /// The first page offers a permission choice, or only Next once the simulator has already decided it.
    @MainActor
    private func assertNotificationStage(_ app: XCUIApplication) {
        let allow = app.buttons["Allow Notifications"]
        let next = app.buttons["Next"]
        let resolved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            allow.exists || next.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resolved], timeout: 5), .completed)
        if next.exists {
            XCTAssertFalse(allow.exists)
            XCTAssertFalse(app.buttons["Skip for Now"].exists)
        } else {
            XCTAssertTrue(allow.isHittable)
            XCTAssertTrue(app.buttons["Skip for Now"].isHittable)
        }
    }

    /// Scrolls the lazily loaded Settings form down, then back up, until the row is usable.
    @MainActor
    @discardableResult
    private func reach(_ row: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        for attempt in 0 ..< 20 {
            if row.exists && row.isHittable {
                return row
            }
            // Keep the gesture inside the visible part of iPad's sidebar.
            let lower = form.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75))
            let upper = form.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.25))
            if attempt < 10 {
                lower.press(forDuration: 0.05, thenDragTo: upper)
            } else {
                upper.press(forDuration: 0.05, thenDragTo: lower)
            }
        }
        XCTAssertTrue(row.exists && row.isHittable, "Settings must allow scrolling to \(row)")
        return row
    }

    @MainActor
    private func rotate(_ app: XCUIApplication, to orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (app.frame.width > app.frame.height) == (orientation == .landscapeLeft)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
    }

    /// Requires a non-empty element whose centre is on screen, not merely present in the hierarchy.
    @MainActor
    private func assertRendered(_ element: XCUIElement, in app: XCUIApplication, _ message: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), message)
        let frame = element.frame
        XCTAssertGreaterThan(frame.width, 0, message)
        XCTAssertGreaterThan(frame.height, 0, message)
        XCTAssertTrue(app.frame.contains(CGPoint(x: frame.midX, y: frame.midY)), message)
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// The browser uses a sidebar on iPad and a tab bar on iPhone.
    @MainActor
    private func pluginDestination(_ id: String, title: String, in app: XCUIApplication) -> XCUIElement {
        guard isPad else {
            return app.tabBars.buttons[title]
        }
        let row = app.staticTexts["plugins.tab." + id]
        if !row.waitForExistence(timeout: 3) || !row.isHittable,
           let toggle = app.buttons.matching(identifier: "ToggleSidebar").allElementsBoundByIndex.first(where: \.isHittable)
        {
            toggle.tap()
        }
        return row
    }

    @MainActor
    private func attach(_ name: String) {
        // Device screenshots keep the landscape bounds that application screenshots can lose.
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
