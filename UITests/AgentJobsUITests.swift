import XCTest

final class AgentJobsUITests: XCTestCase {
    @MainActor
    func testJobsTabAndJobDetailFlow() throws {
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_INITIAL_TAB"] = "jobs"
        app.launch()

        let jobsTab = app.buttons["sidebar-jobs"]
        XCTAssertTrue(jobsTab.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(jobsTab.isSelected, app.debugDescription)

        let briefRow = app.buttons["job-row-job_morning_brief"]
        XCTAssertTrue(briefRow.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["job-row-job_supabase_health"].exists, app.debugDescription)
        XCTAssertTrue(app.buttons["job-row-job_ci_watchdog"].waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "01-jobs-tab-all-agents")

        // Tap a job to inspect details
        briefRow.tap()
        let toggleButton = app.buttons["job-detail-toggle"]
        XCTAssertTrue(toggleButton.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.buttons["job-detail-edit-chat"].exists, app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "02-job-detail-sheet")

        // Pause and resume live
        toggleButton.tap()
        XCTAssertTrue(app.staticTexts["Paused"].waitForExistence(timeout: 5), app.debugDescription)
        toggleButton.tap()
        XCTAssertTrue(app.staticTexts["Active"].waitForExistence(timeout: 5), app.debugDescription)

        // Dismiss detail sheet
        app.buttons["job-detail-done"].tap()
        XCTAssertTrue(briefRow.waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor
    func testInlineCreatedAndEditedJobCardsAndPerAgentSheet() throws {
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_JOBS_DEMO"] = "1"
        app.launch()

        let editedCard = app.descendants(matching: .any)["job-card-job_morning_brief-updated"].firstMatch
        XCTAssertTrue(editedCard.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Edited"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Weekdays at 8:30 AM · London"].exists || app.staticTexts["Weekdays at 8:30 AM"].exists, app.debugDescription)
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, as: "03-chat-job-cards-created-edited")

        // Open per-agent Jobs sheet directly from the chat menu
        app.buttons["chat-actions"].tap()
        let jobsMenuButton = app.buttons["chat-jobs"]
        XCTAssertTrue(jobsMenuButton.waitForExistence(timeout: 5), app.debugDescription)
        jobsMenuButton.tap()

        let doneButton = app.buttons["agent-jobs-done"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.buttons["job-row-job_morning_brief"].waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "04-agent-jobs-sheet-from-chat")

        doneButton.tap()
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
