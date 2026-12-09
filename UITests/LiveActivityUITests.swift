import XCTest

final class LiveActivityUITests: XCTestCase {
    @MainActor
    func testLiveActivityBannerDynamicIslandSettingsAndDeepLink() throws {
        continueAfterFailure = false

        let screenshotDir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"]

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_LIVE_ACTIVITY_DEMO"] = "1"
        app.launch()

        // 1. Open Notifications settings and verify the Live Activity toggle exists and is ON.
        let settingsButton = app.buttons["sidebar-settings"].firstMatch
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 6), app.debugDescription)
        settingsButton.tap()
        let notificationsRow = app.buttons["settings-notifications"].firstMatch
        XCTAssertTrue(notificationsRow.waitForExistence(timeout: 6), app.debugDescription)
        notificationsRow.tap()

        let liveActivityToggle = app.switches["alerts-live-activity"].firstMatch
        XCTAssertTrue(liveActivityToggle.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertEqual(liveActivityToggle.value as? String, "1")
        saveScreen("03-notifications-settings.png", to: screenshotDir)

        app.buttons["Done"].firstMatch.tap()

        // 2. Return to Home Screen so the Dynamic Island appears, then long-press it to expand.
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        sleep(2)

        // Long-press the Dynamic Island pill at top-center (x=0.5, y=0.032) to show Expanded Dynamic Island.
        let islandCenter = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.032))
        islandCenter.press(forDuration: 0.9)
        sleep(1)
        saveScreen("04-dynamic-island-expanded.png", to: screenshotDir)

        // Tap outside to collapse Dynamic Island back to Home Screen.
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)).tap()
        sleep(1)

        // 3. Swipe down from top-left to reveal Notification Center / Lock Screen Live Activity banner.
        let topLeft = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.01))
        let midScreen = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.72))
        topLeft.press(forDuration: 0.05, thenDragTo: midScreen)
        sleep(2)
        saveScreen("05-lock-screen-banner.png", to: screenshotDir)

        let bannerHeader = springboard.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] 'active agent'")
        ).firstMatch
        let deployRow = springboard.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] 'Deploy staging build'")
        ).firstMatch
        XCTAssertTrue(
            bannerHeader.waitForExistence(timeout: 6) || deployRow.waitForExistence(timeout: 6),
            "Expected Live Activity banner in Notification Center / Lock Screen."
        )

        // 4. Tap the Live Activity banner and verify it deep-links into Riptide's Hermes chat.
        if deployRow.exists {
            deployRow.tap()
        } else {
            bannerHeader.tap()
        }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        let heading = app.descendants(matching: .any)["chat-heading"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 8), app.debugDescription)
        saveScreen("06-deeplink-opened.png", to: screenshotDir)
    }

    @MainActor
    private func saveScreen(_ name: String, to directory: String?) {
        guard let directory, !directory.isEmpty else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }
}
