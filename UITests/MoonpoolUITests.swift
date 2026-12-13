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
        let location = app.switches["appearance-location"].firstMatch
        XCTAssertTrue(location.waitForExistence(timeout: 3))
        XCTAssertEqual(location.value as? String, "0")
        capture(app, "appearance-solar")
        follow.switches.firstMatch.tap()
        app.buttons["appearance-dusk"].tap()
        XCTAssertTrue(app.buttons["appearance-dusk"].isSelected)
        capture(app, "appearance-dusk")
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

    @MainActor
    func testCompactComposerExpandsOnTypingAndOmitsAssistantHeader() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ANTIGRAVITY_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE"] = "1"
        app.launchEnvironment["RIPTIDE_MOONPOOL_MINUTE"] = "720"
        app.launch()

        app.openAgentMainChat("antigravity")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        let modelOptions = app.buttons["model-options"]
        XCTAssertTrue(modelOptions.waitForExistence(timeout: 5))
        XCTAssertEqual(modelOptions.value as? String, "Gemini 4 Neon, High")
        XCTAssertTrue(app.buttons["context-usage"].exists)

        // Focus empty composer: stays on 1 compact line (like T3 Code).
        let idleModelY = modelOptions.frame.midY
        let idleEditorY = editor.frame.midY
        XCTAssertLessThan(abs(idleModelY - idleEditorY), 16, "Compact composer controls should sit on the same line as the editor.")
        editor.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertLessThan(abs(modelOptions.frame.midY - editor.frame.midY), 16, "Focused empty composer should stay single-line.")
        capture(app, "antigravity-compact-focused")

        // Typing expands the composer into 2 rows with model controls below the text editor.
        editor.typeText("Check the latest deployment status")
        XCTAssertGreaterThan(modelOptions.frame.minY, editor.frame.maxY - 6, "Typing should expand model controls onto the bottom row.")
        capture(app, "antigravity-expanded-typing")

        // Send a streaming reply so we verify both no assistant agent header and full-bleed bottom scroll.
        app.buttons["send-message"].tap()
        let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Check the latest deployment status")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["send-message"].waitForExistence(timeout: 10))
        // Assistant replies must not repeat the agent name header in the transcript.
        let transcript = app.scrollViews["chat-transcript"]
        XCTAssertFalse(transcript.staticTexts["Antigravity"].exists, "Assistant messages should not repeat the agent header.")
        capture(app, "antigravity-chat-no-header")

        // Verify Hermes with dictation + fast mode + model options all fit cleanly on 1 compact line.
        app.navigationBars.buttons.firstMatch.tap()
        app.openAgentMainChat("hermes")
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["dictation-start"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["fast-mode"].exists)
        XCTAssertLessThan(abs(app.buttons["model-options"].frame.midY - editor.frame.midY), 16)
        capture(app, "hermes-full-bar-compact")

        // Also capture dark appearance with long scrolled content + compact & expanded composer.
        app.terminate()
        app.launchEnvironment["RIPTIDE_MOONPOOL_MINUTE"] = "0"
        app.launch()
        app.openAgentMainChat("antigravity")
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("streaming demo")
        app.buttons["send-message"].tap()
        let complete = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch
        XCTAssertTrue(complete.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        transcript.swipeDown()
        capture(app, "antigravity-dark-scrolled-compact")

        editor.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        capture(app, "antigravity-dark-focused-compact")
        editor.typeText("Hmmmmm what’s happening here")
        capture(app, "antigravity-dark-expanded-typing")
    }
}
