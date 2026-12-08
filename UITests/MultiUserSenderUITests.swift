import XCTest

final class MultiUserSenderUITests: XCTestCase {
    @MainActor
    func testMultiUserTranscriptSkyeAndEricPerspectivesAndSingleUserCompatibility() throws {
        continueAfterFailure = false

        // 1. Skye's view of the shared Sable Socials conversation:
        //    - Eric's messages render on the left with the "Eric" sender label.
        //    - Skye's messages render on the right as own outgoing bubbles with no raw wire prefix.
        //    - Agent replies render unboxed on the left.
        let skyeApp = XCUIApplication()
        skyeApp.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        skyeApp.launchEnvironment["RIPTIDE_DEMO"] = "1"
        skyeApp.launchEnvironment["RIPTIDE_FIXTURE_MULTI_USER_DEMO"] = "1"
        skyeApp.launchEnvironment["RIPTIDE_FIXTURE_LOCAL_SENDER"] = "Skye"
        skyeApp.launch()

        skyeApp.openAgentMainChat("sable-socials")
        XCTAssertTrue(skyeApp.chatHeading.waitForExistence(timeout: 8), skyeApp.debugDescription)

        let ericLabel = skyeApp.staticTexts["peer-sender-label"].firstMatch
        XCTAssertTrue(ericLabel.waitForExistence(timeout: 8), skyeApp.debugDescription)
        XCTAssertEqual(ericLabel.label, "Eric")
        XCTAssertFalse(
            skyeApp.staticTexts.matching(NSPredicate(format: "label CONTAINS '[Riptide sender:'")).firstMatch.exists,
            "Raw wire sender prefix must never leak into the transcript UI."
        )
        Thread.sleep(forTimeInterval: 0.4)
        capture(skyeApp, as: "01-multi-user-skye-view")

        // Open Chat actions menu to verify the authenticated local sender label is surfaced.
        let actionsButton = skyeApp.buttons["chat-actions"]
        XCTAssertTrue(actionsButton.waitForExistence(timeout: 5), skyeApp.debugDescription)
        actionsButton.tap()
        let sendingAsSkye = skyeApp.buttons.matching(NSPredicate(format: "label CONTAINS 'Sending as Skye'")).firstMatch
        let sendingAsSkyeText = skyeApp.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Sending as Skye'")).firstMatch
        XCTAssertTrue(
            sendingAsSkye.waitForExistence(timeout: 4) || sendingAsSkyeText.waitForExistence(timeout: 2),
            skyeApp.debugDescription
        )
        Thread.sleep(forTimeInterval: 0.3)
        capture(skyeApp, as: "02-multi-user-chat-actions-sender")
        skyeApp.terminate()

        // 2. Eric's view of the exact same shared transcript:
        //    - Skye's message renders on the left with the "Skye" sender label.
        //    - Eric's messages render on the right as own outgoing bubbles.
        let ericApp = XCUIApplication()
        ericApp.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        ericApp.launchEnvironment["RIPTIDE_DEMO"] = "1"
        ericApp.launchEnvironment["RIPTIDE_FIXTURE_MULTI_USER_DEMO"] = "1"
        ericApp.launchEnvironment["RIPTIDE_FIXTURE_LOCAL_SENDER"] = "Eric"
        ericApp.launch()

        ericApp.openAgentMainChat("sable-socials")
        XCTAssertTrue(ericApp.chatHeading.waitForExistence(timeout: 8), ericApp.debugDescription)

        let skyeLabel = ericApp.staticTexts["peer-sender-label"].firstMatch
        XCTAssertTrue(skyeLabel.waitForExistence(timeout: 8), ericApp.debugDescription)
        XCTAssertEqual(skyeLabel.label, "Skye")
        XCTAssertFalse(
            ericApp.staticTexts.matching(NSPredicate(format: "label CONTAINS '[Riptide sender:'")).firstMatch.exists
        )
        Thread.sleep(forTimeInterval: 0.4)
        capture(ericApp, as: "03-multi-user-eric-view")
        ericApp.terminate()

        // 3. Single-user chat without --sender remains unchanged visually.
        let soloApp = XCUIApplication()
        soloApp.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        soloApp.launchEnvironment["RIPTIDE_DEMO"] = "1"
        soloApp.launch()

        soloApp.openAgentMainChat("hermes")
        XCTAssertTrue(soloApp.chatHeading.waitForExistence(timeout: 8), soloApp.debugDescription)
        XCTAssertFalse(soloApp.staticTexts["peer-sender-label"].firstMatch.exists)
        Thread.sleep(forTimeInterval: 0.4)
        capture(soloApp, as: "04-single-user-unchanged")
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
