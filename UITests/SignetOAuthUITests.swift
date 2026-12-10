import XCTest

final class SignetOAuthUITests: XCTestCase {
    @MainActor
    func testInlineSignetOAuthConnectAndSettingsVaultView() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_SIGNET_OAUTH_DEMO"] = "1"
        app.launch()

        // 1. Open Hermes Main Chat showing structured ```signet-connect``` card for GitHub
        app.openAgentMainChat("hermes")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))

        let connectButton = app.buttons["signet-connect-button-github"]
        XCTAssertTrue(connectButton.waitForExistence(timeout: 10), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "01-signet-connect-inline")

        // 2. Tap "Sign in with GitHub" -> completes OAuth PKCE roundtrip -> transitions live to Connected + github/personal · Signet Vault
        connectButton.tap()
        let connectedBadge = app.otherElements["signet-connect-connected-github"]
        let connectedText = app.staticTexts["github/personal · Signet Vault"]
        XCTAssertTrue(
            connectedText.waitForExistence(timeout: 10) || connectedBadge.waitForExistence(timeout: 2),
            app.debugDescription
        )
        Thread.sleep(forTimeInterval: 0.6)
        capture(app, as: "02-signet-connected-inline")

        // 3. Navigate back to Home -> Settings -> Agent Signet MCP to verify GitHub + Google Workspace connected & other OAuth providers available
        let backButton = app.navigationBars.buttons.firstMatch
        if backButton.waitForExistence(timeout: 4) {
            backButton.tap()
        }
        let settingsButton = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        settingsButton.tap()

        let signetRow = app.buttons["settings-signet-accounts"]
        XCTAssertTrue(signetRow.waitForExistence(timeout: 8), app.debugDescription)
        signetRow.tap()

        let signetScreen = app.collectionViews["signet-accounts-screen"]
        let signetTable = app.tables["signet-accounts-screen"]
        XCTAssertTrue(
            signetScreen.waitForExistence(timeout: 8) || signetTable.waitForExistence(timeout: 2),
            app.debugDescription
        )
        XCTAssertTrue(app.staticTexts["github/personal"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["google-workspace/sable-house"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.buttons["signet-settings-connect-google-gmail"].waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "03-signet-accounts-settings")
    }

    private func capture(_ app: XCUIApplication, as name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let dir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"], !dir.isEmpty {
            let folder = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fileURL = folder.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL)
        }
    }
}
