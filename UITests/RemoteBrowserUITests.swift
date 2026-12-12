import XCTest

final class RemoteBrowserUITests: XCTestCase {
    @MainActor
    func testInlineBrowserCardOpensNativeMobileBrowserAndReturnsOnDone() throws {
        continueAfterFailure = false
        let captureDir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"]
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_BROWSER_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()

        let hermes = app.showAgentGrid().buttons
            .matching(NSPredicate(format: "label == %@", "Hermes")).firstMatch
        XCTAssertTrue(hermes.waitForExistence(timeout: 12))
        hermes.tap()

        let openButton = app.buttons["action-card-open-browser-browser_github_login"]
        XCTAssertTrue(openButton.waitForExistence(timeout: 15))
        saveScreenshot(app, name: "01-chat-browser-card", to: captureDir)

        openButton.tap()

        let omnibox = app.buttons["remote-browser-omnibox"]
        XCTAssertTrue(omnibox.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["remote-browser-done"].exists)
        XCTAssertTrue(app.buttons["remote-browser-tabs"].exists)
        // Wait briefly for the rendered viewport frame to settle.
        Thread.sleep(forTimeInterval: 0.6)
        saveScreenshot(app, name: "02-native-mobile-browser", to: captureDir)

        // Open native keyboard + AutoFill bar
        app.buttons["remote-browser-keyboard"].tap()
        let passToggle = app.buttons["remote-browser-password-toggle"]
        XCTAssertTrue(passToggle.waitForExistence(timeout: 6))
        passToggle.tap()
        XCTAssertTrue(app.secureTextFields["remote-browser-password-field"].waitForExistence(timeout: 6))
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot(app, name: "03-browser-keyboard-autofill", to: captureDir)

        // Hide keyboard bar and open Tab Switcher
        app.buttons["Hide keyboard"].tap()
        app.buttons["remote-browser-tabs"].tap()
        let supabaseTab = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Supabase")).firstMatch
        XCTAssertTrue(supabaseTab.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 0.3)
        saveScreenshot(app, name: "04-browser-tab-switcher", to: captureDir)

        supabaseTab.tap()
        let supabaseHost = NSPredicate(format: "label CONTAINS %@", "supabase.com")
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: supabaseHost, object: omnibox)], timeout: 8),
            .completed
        )
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot(app, name: "05-browser-switched-tab", to: captureDir)

        // Tap Done to release control and notify the agent in chat
        app.buttons["remote-browser-done"].tap()
        XCTAssertTrue(omnibox.waitForNonExistence(timeout: 10))
        let resolvedText = app.staticTexts["Finished in browser"]
        XCTAssertTrue(resolvedText.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot(app, name: "06-chat-after-done", to: captureDir)
    }

    @MainActor
    func testSharedChromeTouchAndLiveKeyboardOverSSH() throws {
        guard let endpoint = ProcessInfo.processInfo.environment["RIPTIDE_BROWSER_TEST_SSH"] else {
            throw XCTSkip("Start Host/ux_browser_fixture.py and set TEST_RUNNER_RIPTIDE_BROWSER_TEST_SSH.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_BROWSER_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BROWSER_TEST_SSH"] = endpoint
        app.launch()
        let hermes = app.showAgentGrid().buttons.matching(NSPredicate(format: "label == %@", "Hermes")).firstMatch
        XCTAssertTrue(hermes.waitForExistence(timeout: 12))
        hermes.tap()
        let open = app.buttons["action-card-open-browser-browser_github_login"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        open.tap()
        let page = app.descendants(matching: .any)["remote-browser-surface"]
        XCTAssertTrue(page.waitForExistence(timeout: 12))
        let bar = app.buttons["remote-browser-omnibox"]
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        XCTAssertEqual(bar.label, "12 articles")
        XCTAssertFalse(app.buttons["remote-browser-keyboard"].exists)
        Thread.sleep(forTimeInterval: 0.5)
        saveScreenshot(app, name: "shared-chrome", to: nil)
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 254 / page.frame.height)).tap()
        let dialog = app.alerts.firstMatch
        XCTAssertTrue(dialog.waitForExistence(timeout: 6))
        XCTAssertTrue(dialog.staticTexts["Remove this article from your reading list?"].exists)
        saveScreenshot(app, name: "shared-chrome-prompt", to: nil)
        dialog.buttons["Cancel"].tap()
        XCTAssertTrue(dialog.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["remote-browser-back"].isEnabled)
        let edge = page.coordinate(withNormalizedOffset: CGVector(dx: 10 / page.frame.width, dy: 0.78))
        edge.press(forDuration: 0.06, thenDragTo: edge.withOffset(CGVector(dx: 2, dy: -230)))
        XCTAssertTrue(bar.wait(for: \.label, toEqual: "More articles", timeout: 5))
        page.swipeDown()
        XCTAssertTrue(bar.wait(for: \.label, toEqual: "12 articles", timeout: 5))
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 177 / page.frame.height)).tap()
        let input = app.textFields["browser-live-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["browser-paste"].exists)
        app.typeText("oceax")
        app.typeText(XCUIKeyboardKey.delete.rawValue + "n")
        Thread.sleep(forTimeInterval: 0.9)
        saveScreenshot(app, name: "shared-chrome-typing", to: nil)
        app.buttons["Hide keyboard"].tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        XCTAssertTrue(bar.wait(for: \.label, toEqual: "1 article", timeout: 5))
        app.buttons["remote-browser-tabs"].tap()
        app.buttons["remote-browser-new-tab"].tap()
        let cancel = app.buttons["remote-browser-address-cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        app.buttons["remote-browser-tabs"].tap()
        let original = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "1 article")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        original.tap()
        XCTAssertTrue(bar.wait(for: \.label, toEqual: "1 article", timeout: 5))
        app.buttons["remote-browser-done"].tap()
        XCTAssertTrue(app.staticTexts["Finished in browser"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testNativeVPSBrowserOpensInstantlyAndLoadsThroughSOCKS5Tunnel() throws {
        continueAfterFailure = false
        let captureDir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"]
        let fixtureURL = ProcessInfo.processInfo.environment["RIPTIDE_NATIVE_BROWSER_URL"]
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_BROWSER_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        if let fixtureURL, !fixtureURL.isEmpty {
            app.launchEnvironment["RIPTIDE_NATIVE_BROWSER_URL"] = fixtureURL
        }
        app.launch()

        let hermes = app.showAgentGrid().buttons
            .matching(NSPredicate(format: "label == %@", "Hermes")).firstMatch
        XCTAssertTrue(hermes.waitForExistence(timeout: 12))
        hermes.tap()

        let actions = app.buttons["chat-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 12))
        actions.tap()

        let openVPS = app.buttons["open-hermes-browser"]
        XCTAssertTrue(openVPS.waitForExistence(timeout: 8))
        openVPS.tap()

        let omnibox = app.buttons["remote-browser-omnibox"]
        XCTAssertTrue(omnibox.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["remote-browser-tabs"].exists)
        XCTAssertTrue(app.buttons["remote-browser-tunnel-menu"].exists)

        if let fixtureURL, !fixtureURL.isEmpty {
            let webView = app.webViews.firstMatch
            XCTAssertTrue(webView.waitForExistence(timeout: 10))
            Thread.sleep(forTimeInterval: 0.8)
            saveScreenshot(app, name: "native-vps-browser-loaded", to: captureDir)
        } else {
            XCTAssertTrue(app.buttons["native-browser-shortcut-github"].waitForExistence(timeout: 6))
            Thread.sleep(forTimeInterval: 0.4)
            saveScreenshot(app, name: "native-vps-browser-start", to: captureDir)
        }

        // Open tunnel menu to verify Native · VPS Tunnel status
        app.buttons["remote-browser-tunnel-menu"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        saveScreenshot(app, name: "native-vps-browser-menu", to: captureDir)

        // Dismiss menu and close cleanly
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(app.buttons["remote-browser-close"].waitForExistence(timeout: 5))
        app.buttons["remote-browser-close"].tap()
        XCTAssertTrue(omnibox.waitForNonExistence(timeout: 8))
    }

    @MainActor
    private func saveScreenshot(_ app: XCUIApplication, name: String, to dir: String?) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir, !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
            try? shot.pngRepresentation.write(to: url)
        }
    }
}
