import XCTest

final class T3CodeUXReworkUITests: XCTestCase {
    @MainActor
    func testT3CodeUXWorkflowAndCaptureScreens() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let explicitCaptureDir = env["RIPTIDE_UX_CAPTURE_DIR"]
        let captureDir: String? = if let explicitCaptureDir, !explicitCaptureDir.isEmpty {
            explicitCaptureDir
        } else if env["RIPTIDE_DUMP_UI_SCREENSHOTS"] == "1" {
            "/tmp/riptide-ux-captures"
        } else {
            nil
        }
        if let captureDir {
            try FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)
        }

        func saveScreenshot(_ name: String, app: XCUIApplication) {
            let shot = app.screenshot()
            if let captureDir {
                let path = (captureDir as NSString).appendingPathComponent(name)
                try? shot.pngRepresentation.write(to: URL(fileURLWithPath: path))
            }
            let attachment = XCTAttachment(screenshot: shot)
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

        // 1. The inbox is the default. Agents and filters open on demand.
        XCTAssertTrue(app.buttons["sidebar-inbox"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["sidebar-agents"].exists)
        XCTAssertFalse(app.buttons["sidebar-group-chats"].exists)
        XCTAssertTrue(app.buttons["sidebar-settings"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["new-thread-button"].waitForExistence(timeout: 5))
        let searchToggle = app.buttons["threads-search-toggle"]
        XCTAssertTrue(searchToggle.waitForExistence(timeout: 5))
        XCTAssertFalse(app.scrollViews["agent-grid"].exists)
        // Filters stay tucked away until requested
        XCTAssertFalse(app.buttons["thread-filter-status-all"].exists)
        // Let busy approvals finish seeding
        let approvalRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "thread-row-")).firstMatch
        XCTAssertTrue(approvalRow.waitForExistence(timeout: 8))
        saveScreenshot("01-threads-home.png", app: app)

        // Reveal on-demand search and filters, verify all filter controls exist, then collapse cleanly
        searchToggle.tap()
        XCTAssertTrue(app.buttons["thread-filter-agent"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-status-all"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-status-needs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-filter-status-working"].waitForExistence(timeout: 5))
        saveScreenshot("02-threads-search-filters.png", app: app)
        searchToggle.tap()
        XCTAssertTrue(app.buttons["thread-filter-status-all"].waitForNonExistence(timeout: 5))

        // 2. Open Hermes Main Chat straight from Agents -> verify header, composer, context ring, approval
        let agentList = app.showAgentGrid()
        let hermesAgent = agentList.buttons["sidebar-agent-hermes"]
        for _ in 0..<8 where !hermesAgent.isHittable {
            agentList.swipeUp()
        }
        XCTAssertTrue(hermesAgent.waitForExistence(timeout: 5), app.debugDescription)
        hermesAgent.tap()
        let heading = app.descendants(matching: .any).matching(identifier: "chat-heading").firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 8), app.debugDescription)
        let contextRing = app.buttons["context-usage"]
        XCTAssertTrue(contextRing.waitForExistence(timeout: 8), app.debugDescription)
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        saveScreenshot("02b-chat-idle-composer.png", app: app)
        editor.tap()
        editor.typeText("Run approval check and summarize status")
        app.buttons["send-message"].tap()
        let allowButton = app.buttons["approval-allow_once"]
        XCTAssertTrue(allowButton.waitForExistence(timeout: 10), app.debugDescription)
        saveScreenshot("03-thread-detail-chat.png", app: app)

        // 3. Open New Thread sheet directly from chat toolbar
        let newThreadBtn = app.buttons["chat-new-thread"]
        XCTAssertTrue(newThreadBtn.waitForExistence(timeout: 5), app.debugDescription)
        newThreadBtn.tap()
        XCTAssertTrue(app.buttons["new-thread-submit"].waitForExistence(timeout: 8), app.debugDescription)
        saveScreenshot("04-new-thread-sheet.png", app: app)

        // Dismiss New Thread sheet and navigate back to Unified Home -> open Settings sheet
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["new-thread-submit"].waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // 4. Open Settings sheet from top-right header
        let settingsBtn = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 8), app.debugDescription)
        settingsBtn.tap()
        XCTAssertTrue(app.staticTexts["Storage"].waitForExistence(timeout: 8), app.debugDescription)
        saveScreenshot("05-settings.png", app: app)
        app.buttons["settings-done"].tap()
    }

    @MainActor
    func testResponseWaitingShowsEmeraldGlow() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let explicitCaptureDir = env["RIPTIDE_UX_CAPTURE_DIR"]
        let captureDir: String? = if let explicitCaptureDir, !explicitCaptureDir.isEmpty {
            explicitCaptureDir
        } else if env["RIPTIDE_DUMP_UI_SCREENSHOTS"] == "1" {
            "/tmp/riptide-ux-captures"
        } else {
            nil
        }
        if let captureDir {
            try FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)
        }

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_ASSISTANT_PROGRESS"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_REPLY_WAITING"] = "1"
        app.launch()

        let hermes = app.showAgentGrid().buttons["sidebar-agent-hermes"]
        XCTAssertTrue(hermes.waitForExistence(timeout: 10), app.debugDescription)
        hermes.tap()

        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        editor.tap()
        editor.typeText("Summarize the latest deploy status")
        app.buttons["send-message"].tap()

        // Navigate back to Unified Home while Hermes is still generating so the reply arrives unread
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(hermes.waitForExistence(timeout: 8), app.debugDescription)

        let replyReady = NSPredicate(format: "value CONTAINS %@", "Reply waiting")
        let expectation = XCTNSPredicateExpectation(predicate: replyReady, object: hermes)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 14), .completed, app.debugDescription)

        let shot = app.screenshot()
        if let captureDir {
            let path = (captureDir as NSString).appendingPathComponent("06-response-waiting.png")
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: path))
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "06-response-waiting.png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
