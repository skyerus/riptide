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

        // Tap a job with rich Markdown output to inspect details
        briefRow.tap()
        let toggleButton = app.buttons["job-detail-toggle"]
        XCTAssertTrue(toggleButton.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.buttons["job-detail-edit-chat"].exists, app.debugDescription)
        XCTAssertTrue(app.staticTexts["Latest output"].waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Overnight Highlights"].waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(app.staticTexts["delivery_queued"].exists, app.debugDescription)
        XCTAssertFalse(app.staticTexts["# Cron Job: Morning GitHub & Gmail briefing"].exists, app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "02-job-detail-sheet")

        // Scroll down to verify Activity, Technical details, and Delete job
        let scroll = app.scrollViews.firstMatch
        if scroll.exists {
            scroll.swipeUp()
            Thread.sleep(forTimeInterval: 0.35)
            XCTAssertTrue(app.staticTexts["Delivery queued"].waitForExistence(timeout: 4), app.debugDescription)
            let techDetails = app.buttons["Technical details"].firstMatch
            if techDetails.exists {
                techDetails.tap()
                Thread.sleep(forTimeInterval: 0.25)
                scroll.swipeUp()
                Thread.sleep(forTimeInterval: 0.25)
            }
            capture(app, as: "02b-job-detail-sheet-activity")
            scroll.swipeDown()
            scroll.swipeDown()
            Thread.sleep(forTimeInterval: 0.25)
        }

        // Pause and resume live
        toggleButton.tap()
        XCTAssertTrue(app.staticTexts["Paused"].waitForExistence(timeout: 5), app.debugDescription)
        toggleButton.tap()
        XCTAssertTrue(app.staticTexts["Active"].waitForExistence(timeout: 5), app.debugDescription)

        // Dismiss detail sheet
        app.buttons["job-detail-done"].tap()
        XCTAssertTrue(briefRow.waitForExistence(timeout: 5), app.debugDescription)

        // Scroll list so Supabase row is clear of the bottom floating bar, then open it
        let jobsList = app.collectionViews["workspace-jobs-list"].firstMatch
        if jobsList.exists {
            jobsList.swipeUp()
            Thread.sleep(forTimeInterval: 0.3)
        }
        let healthRow = app.buttons["job-row-job_supabase_health"]
        XCTAssertTrue(healthRow.waitForExistence(timeout: 5), app.debugDescription)
        healthRow.tap()
        XCTAssertTrue(app.buttons["job-detail-toggle"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Every 12 hours · UTC"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Bot chat"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Delivery queued"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Every 720 minutes · UTC"].exists, app.debugDescription)
        XCTAssertFalse(app.staticTexts["Bot-chat · default"].exists, app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "02c-job-detail-script-hermes")

        app.buttons["job-detail-done"].tap()
        XCTAssertTrue(app.collectionViews["workspace-jobs-list"].waitForExistence(timeout: 5), app.debugDescription)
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

        let cronCard = app.descendants(matching: .any)["cron-invocation-card"].firstMatch
        XCTAssertTrue(cronCard.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Scheduled run"].waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(cronCard.staticTexts["Seen"].exists, "Cron invocation should not display a Seen receipt")
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "scheduled job, not the user")).firstMatch.exists,
            "Raw cron invocation boilerplate should not be rendered"
        )
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, as: "03-chat-job-cards-and-cron-invoked")

        // Expand the cron invocation output inline
        let toggleOutput = app.buttons["cron-invocation-toggle-output"].firstMatch
        XCTAssertTrue(toggleOutput.waitForExistence(timeout: 4), app.debugDescription)
        toggleOutput.tap()
        XCTAssertTrue(app.staticTexts["Overnight Highlights"].waitForExistence(timeout: 4), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "03b-chat-cron-invoked-expanded")

        // Jump straight to the matched job detail from the cron invocation card
        let openJobButton = app.buttons["cron-invocation-open-job"].firstMatch
        XCTAssertTrue(openJobButton.waitForExistence(timeout: 4), app.debugDescription)
        openJobButton.tap()
        XCTAssertTrue(app.buttons["job-detail-toggle"].waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "03c-cron-invoked-job-detail")
        app.buttons["agent-jobs-done"].tap()
        XCTAssertTrue(cronCard.waitForExistence(timeout: 5), app.debugDescription)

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
