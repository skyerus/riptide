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
