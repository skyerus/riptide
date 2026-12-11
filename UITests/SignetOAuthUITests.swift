import XCTest

final class SignetOAuthUITests: XCTestCase {
    @MainActor
    func testInlineSignetOAuthConnectAndFullControlPlane() throws {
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
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "00-signet-connect-card-inline")
        connectButton.tap()

        let connectedBadge = app.otherElements["signet-connect-connected-github"]
        let connectedText = app.staticTexts["github/personal · Signet Vault"]
        XCTAssertTrue(
            connectedText.waitForExistence(timeout: 10) || connectedBadge.waitForExistence(timeout: 2),
            app.debugDescription
        )

        // 2. Navigate back to Home -> Settings -> Agent Signet (Connections tab)
        let backButton = app.navigationBars.buttons.firstMatch
        if backButton.waitForExistence(timeout: 4) {
            backButton.tap()
        }
        let settingsButton = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        settingsButton.tap()

        let signetRow = app.buttons["settings-signet-accounts"]
        if !signetRow.waitForExistence(timeout: 5) {
            settingsButton.tap()
        }
        XCTAssertTrue(signetRow.waitForExistence(timeout: 8), app.debugDescription)
        signetRow.tap()

        let signetScreen = app.collectionViews["signet-accounts-screen"]
        let signetTable = app.tables["signet-accounts-screen"]
        XCTAssertTrue(
            signetScreen.waitForExistence(timeout: 8) || signetTable.waitForExistence(timeout: 2),
            app.debugDescription
        )
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "github/personal")).firstMatch.waitForExistence(timeout: 8),
            app.debugDescription
        )
        // Verify ZERO "Host setup" dead ends exist anywhere!
        XCTAssertFalse(app.staticTexts["Host setup"].exists)
        Thread.sleep(forTimeInterval: 0.3)

        // Expand Google Workspace connected row to inspect granted scopes (Google Drive, Docs, Calendar, etc.)
        let workspaceConnected = app.buttons["signet-connected-google-workspace"].exists
            ? app.buttons["signet-connected-google-workspace"]
            : app.otherElements["signet-connected-google-workspace"]
        XCTAssertTrue(workspaceConnected.waitForExistence(timeout: 6), app.debugDescription)
        workspaceConnected.tap()
        XCTAssertTrue(app.staticTexts["Google Drive"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Google Docs"].waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Google Calendar"].waitForExistence(timeout: 4), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "01-signet-connections-expanded")

        // Scroll down to verify Google Drive catalog item clearly shows "Included in Google Workspace"
        app.swipeUp()
        Thread.sleep(forTimeInterval: 0.3)
        if !app.staticTexts["Included in Google Workspace"].exists {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue(app.staticTexts["Included in Google Workspace"].waitForExistence(timeout: 6), app.debugDescription)
        capture(app, as: "02-signet-included-in-workspace")

        // Scroll back up to locate FreeAgent "Set up"
        var setupFreeAgent = app.buttons["signet-settings-setup-freeagent"]
        for _ in 0..<4 where !setupFreeAgent.isHittable {
            app.swipeDown()
            Thread.sleep(forTimeInterval: 0.25)
            setupFreeAgent = app.buttons["signet-settings-setup-freeagent"]
        }
        XCTAssertTrue(setupFreeAgent.waitForExistence(timeout: 6), app.debugDescription)
        setupFreeAgent.tap()

        let clientIDField = app.textFields["signet-setup-client-id"]
        XCTAssertTrue(clientIDField.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "03-signet-oauth-setup-sheet")

        clientIDField.tap()
        clientIDField.typeText("fa_mobile_client_123")
        app.buttons["signet-setup-submit"].tap()

        // Scroll back to top of Connections list to confirm freeagent/personal appears in Connected section
        Thread.sleep(forTimeInterval: 0.6)
        app.swipeDown()
        app.swipeDown()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "freeagent/personal")).firstMatch.waitForExistence(timeout: 8),
            app.debugDescription
        )

        // 4. Switch to Agents tab -> verify Hermes + grants
        let agentsTab = app.buttons["signet-tab-agents"]
        XCTAssertTrue(agentsTab.waitForExistence(timeout: 6), app.debugDescription)
        agentsTab.tap()
        XCTAssertTrue(app.buttons["signet-agent-hermes"].waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "03-signet-agents")

        // 5. Switch to Judge tab -> Run Live Test
        let judgeTab = app.buttons["signet-tab-judge"]
        XCTAssertTrue(judgeTab.waitForExistence(timeout: 6), app.debugDescription)
        judgeTab.tap()
        let testJudgeBtn = app.buttons["signet-test-judge"]
        XCTAssertTrue(testJudgeBtn.waitForExistence(timeout: 6), app.debugDescription)
        testJudgeBtn.tap()
        XCTAssertTrue(app.staticTexts["Verdict: ALLOW"].waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "04-signet-judge")
    }

    @MainActor
    func testMultiClientOAuthPickerSelection() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_SIGNET_OAUTH_DEMO"] = "1"
        app.launch()

        let settingsButton = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        settingsButton.tap()

        let signetRow = app.buttons["settings-signet-accounts"]
        if !signetRow.waitForExistence(timeout: 5) {
            settingsButton.tap()
        }
        XCTAssertTrue(signetRow.waitForExistence(timeout: 8), app.debugDescription)
        signetRow.tap()

        var colabConnect = app.buttons["signet-settings-connect-google-colab"]
        for _ in 0..<5 where !colabConnect.isHittable {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.25)
            colabConnect = app.buttons["signet-settings-connect-google-colab"]
        }
        XCTAssertTrue(colabConnect.waitForExistence(timeout: 6), app.debugDescription)
        colabConnect.tap()

        // Multi-client OAuth opens the setup sheet with the native OAuth app picker
        let picker = app.buttons["signet-setup-oauth-client-picker"]
        let pickerOther = app.otherElements["signet-setup-oauth-client-picker"]
        let pickerControl = picker.waitForExistence(timeout: 6) ? picker : pickerOther
        XCTAssertTrue(pickerControl.exists, app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "05-signet-oauth-client-picker-initial")

        pickerControl.tap()
        let sableOption = app.buttons["Sable House Workspace (sable-house)"]
        XCTAssertTrue(sableOption.waitForExistence(timeout: 6), app.debugDescription)
        capture(app, as: "06-signet-oauth-client-picker-menu")
        sableOption.tap()

        let instanceField = app.textFields["signet-setup-instance"]
        XCTAssertTrue(instanceField.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertEqual(instanceField.value as? String, "sable-house")
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "07-signet-oauth-client-picker-selected")

        app.buttons["signet-setup-submit"].tap()
        Thread.sleep(forTimeInterval: 0.6)
        app.swipeDown()
        app.swipeDown()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "google-colab/sable-house")).firstMatch.waitForExistence(timeout: 8),
            app.debugDescription
        )
    }

    @MainActor
    func testReconnectConnectedOAuthAccount() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_SIGNET_OAUTH_DEMO"] = "1"
        app.launch()

        let settingsButton = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        settingsButton.tap()

        let signetRow = app.buttons["settings-signet-accounts"]
        if !signetRow.waitForExistence(timeout: 5) {
            settingsButton.tap()
        }
        XCTAssertTrue(signetRow.waitForExistence(timeout: 8), app.debugDescription)
        signetRow.tap()

        // Expand the connected Gmail row
        let gmailConnected = app.buttons["signet-connected-google-gmail"].exists
            ? app.buttons["signet-connected-google-gmail"]
            : app.otherElements["signet-connected-google-gmail"]
        XCTAssertTrue(gmailConnected.waitForExistence(timeout: 8), app.debugDescription)
        gmailConnected.tap()

        let reconnectButton = app.buttons["signet-reconnect-google-gmail/studio"]
        XCTAssertTrue(reconnectButton.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "08-signet-gmail-expanded-reconnect")

        // Open Reconnect sheet and verify pre-filled instance, label, OAuth client, and reconnect copy
        reconnectButton.tap()

        XCTAssertTrue(app.navigationBars["Reconnect Gmail"].waitForExistence(timeout: 6), app.debugDescription)

        let instanceField = app.textFields["signet-setup-instance"]
        XCTAssertTrue(instanceField.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertEqual(instanceField.value as? String, "studio")

        let labelField = app.textFields["signet-setup-label"]
        XCTAssertTrue(labelField.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertEqual(labelField.value as? String, "Studio Gmail (studio)")

        let picker = app.buttons["signet-setup-oauth-client-picker"]
        let pickerOther = app.otherElements["signet-setup-oauth-client-picker"]
        let pickerControl = picker.waitForExistence(timeout: 6) ? picker : pickerOther
        XCTAssertTrue(pickerControl.exists, app.debugDescription)
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Studio Gmail (studio)", "Studio Gmail (studio)"))
                .firstMatch
                .waitForExistence(timeout: 4),
            app.debugDescription
        )

        let submitButton = app.buttons["signet-setup-submit"]
        XCTAssertTrue(submitButton.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(submitButton.label.contains("Reconnect Gmail"), "Expected 'Reconnect Gmail' button, got: \(submitButton.label)")
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "09-signet-gmail-reconnect-sheet")

        // Switching OAuth app in Reconnect mode must not clobber explicit instance ID
        pickerControl.tap()
        let sableOption = app.buttons["Sable House Workspace (sable-house)"]
        XCTAssertTrue(sableOption.waitForExistence(timeout: 6), app.debugDescription)
        sableOption.tap()
        XCTAssertEqual(instanceField.value as? String, "studio")

        // Switch back to Studio Gmail client and submit reconnect
        pickerControl.tap()
        let studioOption = app.buttons["Studio Gmail (studio)"]
        XCTAssertTrue(studioOption.waitForExistence(timeout: 6), app.debugDescription)
        studioOption.tap()
        XCTAssertEqual(instanceField.value as? String, "studio")

        submitButton.tap()
        XCTAssertTrue(
            app.staticTexts["Reconnected google-gmail/studio in Agent Signet Vault."].waitForExistence(timeout: 8),
            app.debugDescription
        )
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "10-signet-gmail-reconnected-banner")
    }

    @MainActor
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
