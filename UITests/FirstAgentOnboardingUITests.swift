import XCTest

final class FirstAgentOnboardingUITests: XCTestCase {
    @MainActor
    func testFreshInstallStartsWithConnectorChoicesAndKeepsFailedPairingInSetup() {
        let app = freshApp()
        let title = app.staticTexts["Connect your first agent"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["sidebar-inbox"].exists)

        let form = app.navigationBars["Pair remote"]
        for connector in ["hermes", "openClaw"] {
            app.buttons["connect-\(connector)"].tap()
            XCTAssertTrue(form.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["pair-ssh-public-key"].exists)
            XCTAssertFalse(app.textFields["pair-ssh-fingerprint"].exists)
            form.buttons["Cancel"].tap()
            XCTAssertTrue(title.waitForExistence(timeout: 5))
        }
        app.buttons["connect-acp"].tap()
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["pair-token"].exists)
        app.buttons["pair-submit"].tap()
        XCTAssertTrue(app.staticTexts["pair-error"].waitForExistence(timeout: 5))
        XCTAssertTrue(form.exists)
        XCTAssertFalse(app.buttons["sidebar-inbox"].exists)
    }

    @MainActor
    private func freshApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launch()
        return app
    }
}
