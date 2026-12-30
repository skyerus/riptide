import XCTest

final class SkeletonLoadersUITests: XCTestCase {
    @MainActor
    func testChatImageShowsSkeletonThenResolves() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_CHAT_IMAGE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_DELAYED_CHAT_IMAGES"] = "1"
        app.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        app.launch()

        app.openAgentMainChat("hermes")
        let reply = app.staticTexts["Here is the twilight concept render:"]
        XCTAssertTrue(reply.waitForExistence(timeout: 8), app.debugDescription)

        let skeleton = app.descendants(matching: .any).matching(identifier: "assistant-photo-skeleton").firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Loading image…"].exists)
        capture(app, as: "01-chat-image-skeleton")

        let loadedImage = app.buttons["generated-image"]
        XCTAssertTrue(loadedImage.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 2))
        capture(app, as: "02-chat-image-loaded")
    }

    @MainActor
    func testJobsTabShowsSkeletonThenPopulates() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_INITIAL_TAB"] = "jobs"
        app.launchEnvironment["RIPTIDE_DELAYED_JOBS"] = "1"
        app.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        app.launch()

        let skeleton = app.descendants(matching: .any).matching(identifier: "jobs-list-skeleton").firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Loading scheduled jobs…"].exists)
        capture(app, as: "03-jobs-skeleton")

        let briefRow = app.buttons["job-row-job_morning_brief"]
        XCTAssertTrue(briefRow.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 2))
    }

    @MainActor
    func testUsageSheetShowsSkeletonThenPopulates() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_ANTIGRAVITY_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_DELAYED_USAGE"] = "1"
        app.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        app.launch()

        app.openAgentMainChat("antigravity")
        let actions = app.buttons["chat-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 8), app.debugDescription)
        actions.tap()
        let usageMenu = app.buttons["chat-usage"]
        XCTAssertTrue(usageMenu.waitForExistence(timeout: 5), app.debugDescription)
        usageMenu.tap()

        let skeleton = app.descendants(matching: .any).matching(identifier: "usage-loading").firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Checking Antigravity usage…"].exists)
        capture(app, as: "04-usage-skeleton")

        let planLabel = app.staticTexts["usage-plan-label"]
        XCTAssertTrue(planLabel.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 2))
    }

    @MainActor
    func testSignetAccountsShowsSkeletonThenPopulates() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DELAYED_SIGNET"] = "1"
        app.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        app.launch()

        let settingsButton = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        settingsButton.tap()

        let signetRow = app.buttons["settings-signet-accounts"]
        XCTAssertTrue(signetRow.waitForExistence(timeout: 8), app.debugDescription)
        signetRow.tap()

        let skeleton = app.descendants(matching: .any).matching(identifier: "signet-overview-skeleton").firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Loading Agent Signet…"].exists)
        capture(app, as: "05-signet-skeleton")

        let connected = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Google Workspace"))
            .firstMatch
        XCTAssertTrue(connected.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 2))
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
