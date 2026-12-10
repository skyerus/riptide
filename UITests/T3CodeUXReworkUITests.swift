import XCTest

final class T3CodeUXReworkUITests: XCTestCase {
    @MainActor
    func testT3CodeUXWorkflowAndCaptureScreens() throws {
        continueAfterFailure = false
        let captureDir = ProcessInfo.processInfo.environment["RIPTIDE_UX_CAPTURE_DIR"] ?? "/tmp/riptide-ux-captures"
        try FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)

        func saveScreenshot(_ name: String, app: XCUIApplication) {
            let png = app.screenshot().pngRepresentation
            let path = (captureDir as NSString).appendingPathComponent(name)
            try? png.write(to: URL(fileURLWithPath: path))
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        app.launchEnvironment["RIPTIDE_BUSY_INBOX"] = "1"
        app.launch()

        // 1. Verify Threads Home (unified home with Needs You + Active shelves + Filter pills + 3-tab dock)
        XCTAssertTrue(app.buttons["sidebar-inbox"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)
        XCTAssertTrue(app.buttons["sidebar-agents"].exists)
        XCTAssertFalse(app.buttons["sidebar-group-chats"].exists)
        XCTAssertTrue(app.buttons["sidebar-settings"].exists)
        XCTAssertTrue(app.buttons["new-thread-button"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-agent"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-status-all"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-status-needs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-status-working"].waitForExistence(timeout: 5))
        // Let busy approvals finish seeding
        let approvalRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "thread-row-")).firstMatch
        XCTAssertTrue(approvalRow.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 1.0)
        saveScreenshot("01-threads-home.png", app: app)

        // 2. Open Agents (Environments) tab
        app.buttons["sidebar-agents"].tap()
        let agentGrid = app.scrollViews["agent-grid"]
        XCTAssertTrue(agentGrid.waitForExistence(timeout: 8), app.debugDescription)
        let hermesAgent = app.buttons["sidebar-agent-hermes"]
        XCTAssertTrue(hermesAgent.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("02-agents-environments.png", app: app)

        // 3. Open Hermes Main Chat -> verify instant open, header, composer, context ring, send prompt + approval
        hermesAgent.tap()
        let heading = app.descendants(matching: .any).matching(identifier: "chat-heading").firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 8), app.debugDescription)
        let contextRing = app.buttons["context-usage"]
        XCTAssertTrue(contextRing.waitForExistence(timeout: 8), app.debugDescription)
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        editor.tap()
        editor.typeText("Run approval check and summarize status")
        app.buttons["send-message"].tap()
        let allowButton = app.buttons["approval-allow_once"]
        XCTAssertTrue(allowButton.waitForExistence(timeout: 10), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.5)
        saveScreenshot("03-thread-detail-chat.png", app: app)

        // 4. Open New Thread sheet directly from chat toolbar
        let newThreadBtn = app.buttons["chat-new-thread"]
        XCTAssertTrue(newThreadBtn.waitForExistence(timeout: 5), app.debugDescription)
        newThreadBtn.tap()
        XCTAssertTrue(app.buttons["new-thread-submit"].waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("04-new-thread-sheet.png", app: app)

        // Dismiss New Thread sheet and navigate back to root -> Settings tab
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["new-thread-submit"].waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // 5. Open Settings tab
        let settingsTab = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 8), app.debugDescription)
        settingsTab.tap()
        XCTAssertTrue(app.staticTexts["Storage"].waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("05-settings.png", app: app)
    }
}
