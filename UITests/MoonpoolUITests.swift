import XCTest

final class MoonpoolUITests: XCTestCase {
    @MainActor
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launch()
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testAppearancePersistsAndUpdatesInsideSheets() {
        let app = launch()
        func openAppearance() {
            let settings = app.buttons["sidebar-settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 8))
            settings.tap()
            let appearance = app.descendants(matching: .any)["settings-appearance"]
            XCTAssertTrue(appearance.waitForExistence(timeout: 6), app.debugDescription)
            appearance.tap()
        }
        openAppearance()
        let follow = app.switches["appearance-automatic"].firstMatch
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertEqual(follow.value as? String, "1")
        follow.switches.firstMatch.tap()
        app.buttons["appearance-night"].tap()
        XCTAssertTrue(app.buttons["appearance-night"].isSelected)
        let motion = app.switches["appearance-motion"].firstMatch
        motion.switches.firstMatch.tap()
        XCTAssertEqual(motion.value as? String, "0")
        capture(app, "appearance-night")
        app.buttons["appearance-dawn"].tap()
        XCTAssertTrue(app.buttons["appearance-dawn"].isSelected)
        motion.switches.firstMatch.tap()
        XCTAssertEqual(motion.value as? String, "1")
        capture(app, "appearance-dawn")
        app.terminate()
        app.launch()
        openAppearance()
        XCTAssertTrue(app.buttons["appearance-dawn"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["appearance-dawn"].isSelected)
        follow.switches.firstMatch.tap()
        XCTAssertTrue(app.buttons["appearance-dawn"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testCallControlsAndLiveCaptions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_MOONPOOL_CALL"] = "1"
        app.launchEnvironment["RIPTIDE_MOONPOOL_MINUTE"] = "0"
        app.launch()
        XCTAssertTrue(app.buttons["native-voice-mute"].waitForExistence(timeout: 10))
        app.buttons["native-voice-captions"].tap()
        XCTAssertTrue(app.staticTexts["I’ve put the three sketches in your draft."].exists)
        app.buttons["native-voice-mute"].tap()
        XCTAssertEqual(app.buttons["native-voice-mute"].label, "Unmute")
        app.buttons["native-voice-audio"].tap()
        XCTAssertEqual(app.buttons["native-voice-audio"].value as? String, "Speaker")
        XCTAssertTrue(app.staticTexts["native-voice-duration"].exists)
        capture(app, "call-captions")
        app.buttons["native-voice-end"].tap()
        XCTAssertEqual(app.buttons["native-voice-end"].label, "Done")
        app.buttons["native-voice-end"].tap()
        XCTAssertTrue(app.buttons["sidebar-inbox"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testChatAndAgentNavigation() {
        let app = launch()
        let agents = app.showAgentGrid()
        XCTAssertTrue(agents.buttons["sidebar-agent-hermes"].waitForExistence(timeout: 6))
        capture(app, "agents")
        agents.buttons["sidebar-agent-hermes"].tap()
        XCTAssertTrue(app.buttons["context-usage"].waitForExistence(timeout: 10))
        let field = app.descendants(matching: .any)["chat-composer"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        capture(app, "chat")
        field.tap()
        field.typeText("What should we work on next?")
        app.buttons["send-message"].tap()
        XCTAssertTrue(app.staticTexts["What should we work on next?"].waitForExistence(timeout: 8))
        capture(app, "chat-sent")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(agents.waitForExistence(timeout: 5))
        app.buttons["sidebar-inbox"].tap()
        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)
    }
}
