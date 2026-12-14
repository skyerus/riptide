import XCTest

final class SignetCronMandatesUITests: XCTestCase {
    @MainActor
    func testInlineCronMandateSealAndNativeSignetCronsUI() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_CRON_MANDATE_DEMO"] = "1"
        app.launch()

        // 1. Open Hermes Main Chat showing structured ```signet-cron-mandate``` proposal card
        app.openAgentMainChat("hermes")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))

        let sealButton = app.buttons["cron-mandate-seal-job_morning_brief"]
        XCTAssertTrue(sealButton.waitForExistence(timeout: 10), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "01-chat-cron-mandate-proposal")

        // 2. Tap "Seal with Face ID" -> verifies instant transition to "Sealed · Active"
        sealButton.tap()
        let sealedBadge = app.staticTexts["Sealed · Active"]
        XCTAssertTrue(
            sealedBadge.waitForExistence(timeout: 8)
                || app.otherElements["cron-mandate-sealed-job_morning_brief"].waitForExistence(timeout: 2),
            app.debugDescription
        )
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "02-chat-cron-mandate-sealed")

        // 3. Navigate to Settings -> Agent Signet -> Crons tab
        let backButton = app.navigationBars.buttons.firstMatch
        if backButton.waitForExistence(timeout: 4) {
            backButton.tap()
        }
        let settingsButton = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.35)
        settingsButton.tap()

        let signetRow = app.buttons["settings-signet-accounts"]
        if !signetRow.waitForExistence(timeout: 5) {
            settingsButton.tap()
        }
        XCTAssertTrue(signetRow.waitForExistence(timeout: 8), app.debugDescription)
        signetRow.tap()

        let cronsTab = app.buttons["signet-tab-crons"]
        XCTAssertTrue(cronsTab.waitForExistence(timeout: 8), app.debugDescription)
        cronsTab.tap()

        let sealedRow = app.buttons["signet-cron-row-job_morning_brief"]
        XCTAssertTrue(sealedRow.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "03-signet-crons-tab")

        // 4. Tap the sealed mandate row to inspect the native Cron Mandate Editor Sheet
        sealedRow.tap()
        let saveEditorBtn = app.buttons["cron-mandate-editor-save"]
        XCTAssertTrue(saveEditorBtn.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "04-signet-cron-mandate-editor")

        let cancelBtn = app.navigationBars.buttons["Cancel"]
        if cancelBtn.waitForExistence(timeout: 3) {
            cancelBtn.tap()
        }

        // 5. Return to Home -> Jobs tab -> inspect Signet Mandate section on Job Detail
        let doneSettings = app.navigationBars.buttons.firstMatch
        if doneSettings.waitForExistence(timeout: 3) {
            doneSettings.tap()
        }
        Thread.sleep(forTimeInterval: 0.25)
        let closeSettings = app.navigationBars.buttons["Done"]
        if closeSettings.waitForExistence(timeout: 3) {
            closeSettings.tap()
        }
        let jobsTab = app.buttons["sidebar-jobs"]
        XCTAssertTrue(jobsTab.waitForExistence(timeout: 6), app.debugDescription)
        jobsTab.tap()
        let briefRow = app.buttons["job-row-job_morning_brief"]
        XCTAssertTrue(briefRow.waitForExistence(timeout: 6), app.debugDescription)
        briefRow.tap()
        XCTAssertTrue(app.buttons["job-detail-toggle"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Signet Mandate"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Sealed with Face ID"].waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.35)
        capture(app, as: "05-job-detail-signet-mandate")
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
