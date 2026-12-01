import XCTest

final class RetiredCodexUITests: XCTestCase {
    @MainActor
    func testFirstPairingOffersOnlySupportedACPAgents() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launch()

        XCTAssertTrue(app.buttons["connect-hermes"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["connect-openClaw"].exists)
        XCTAssertTrue(app.buttons["connect-devinCLI"].exists)
        XCTAssertTrue(app.buttons["connect-grokBuild"].exists)
        XCTAssertTrue(app.buttons["connect-acp"].exists)
        XCTAssertFalse(app.buttons["connect-codex"].exists)
        XCTAssertFalse(app.buttons["open-codex-projects"].exists)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Supported ACP agent choices without Codex"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
