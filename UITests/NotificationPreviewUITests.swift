import XCTest

final class NotificationPreviewUITests: XCTestCase {
    @MainActor
    func testNotificationBannerRendersCleanMarkdownWithoutRawSyntax() throws {
        continueAfterFailure = false

        let screenshotDir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"]
        let rawMarkdown = "### 1. Cron Signet permissions — **No mandates needed for my crons**"
        let expectedRendered = "1. Cron Signet permissions — No mandates needed for my crons"

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NOTIFICATION_MARKDOWN"] = rawMarkdown
        app.launch()

        // Open Notifications settings and enable alerts so iOS authorizes banners on this simulator.
        let settingsButton = app.buttons["sidebar-settings"].firstMatch
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 8), app.debugDescription)
        settingsButton.tap()

        let notificationsRow = app.buttons["settings-notifications"].firstMatch
        XCTAssertTrue(notificationsRow.waitForExistence(timeout: 6), app.debugDescription)
        notificationsRow.tap()

        let deliverAlerts = app.buttons["Deliver alerts"].firstMatch
        if deliverAlerts.waitForExistence(timeout: 4) {
            deliverAlerts.tap()
        } else {
            let pickerCell = app.cells.containing(.staticText, identifier: "Deliver alerts").firstMatch
            XCTAssertTrue(pickerCell.waitForExistence(timeout: 6), app.debugDescription)
            pickerCell.tap()
        }

        let alwaysOption = app.buttons["Always"].firstMatch
        XCTAssertTrue(alwaysOption.waitForExistence(timeout: 6), app.debugDescription)
        alwaysOption.tap()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowButton = springboard.alerts.buttons["Allow"].firstMatch
        if allowButton.waitForExistence(timeout: 4) {
            allowButton.tap()
        }

        // Background the app so the scheduled fixture notification drops down as a live SpringBoard banner.
        XCUIDevice.shared.press(.home)

        let renderedBannerText = springboard.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", expectedRendered)
        ).firstMatch
        let notificationBanner = springboard.otherElements["NotificationShortLookView"].firstMatch
        let appeared = renderedBannerText.waitForExistence(timeout: 8) || notificationBanner.waitForExistence(timeout: 4)
        XCTAssertTrue(appeared, "Expected notification banner to appear on SpringBoard.")

        if let screenshotDir, !screenshotDir.isEmpty {
            let data = XCUIScreen.main.screenshot().pngRepresentation
            let url = URL(fileURLWithPath: screenshotDir).appending(path: "01-notification-banner.png")
            try? data.write(to: url)
        }

        let rawMarkdownLeak = springboard.staticTexts.matching(
            NSPredicate(format: "label CONTAINS '###' OR label CONTAINS '**'")
        ).firstMatch
        XCTAssertFalse(rawMarkdownLeak.exists, "Notification banner must not display raw Markdown syntax.")
    }
}
