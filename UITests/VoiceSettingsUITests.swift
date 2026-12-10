import XCTest

final class VoiceSettingsUITests: XCTestCase {
    @MainActor
    func testConfigureAndPreviewVoicesForAntigravityAndCodex() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ANTIGRAVITY_DEMO"] = "1"
        app.launch()

        app.openAgentMainChat("antigravity")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        // Open Voice settings from the chat actions menu while Antigravity is the active harness.
        let actions = app.buttons["chat-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        let voiceSettings = app.buttons["chat-voice-settings"]
        XCTAssertTrue(voiceSettings.waitForExistence(timeout: 5))
        voiceSettings.tap()

        // 1. Antigravity voice selector opens automatically on Fola ("Clear and friendly").
        let title = app.staticTexts["voice-selector-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Choose Antigravity’s Voice")
        XCTAssertEqual(app.staticTexts["voice-current-name"].label, "Fola")
        XCTAssertEqual(app.staticTexts["voice-current-description"].label, "Clear and friendly")
        capture(app, as: "01-antigravity-voice-selector")

        // 2. Step to Arlo, preview the voice, and select it.
        let nextButton = app.buttons["voice-next"]
        XCTAssertTrue(nextButton.waitForExistence(timeout: 5))
        nextButton.tap()
        let currentName = app.staticTexts["voice-current-name"]
        XCTAssertTrue(currentName.waitForLabel("Arlo", timeout: 3))

        let previewButton = app.buttons["voice-preview-button"]
        XCTAssertTrue(previewButton.waitForExistence(timeout: 5))
        previewButton.tap()
        XCTAssertTrue(previewButton.waitForLabel("Playing · Tap to stop", timeout: 3))
        capture(app, as: "02-antigravity-voice-preview")

        let selectButton = app.buttons["voice-select-button"]
        XCTAssertTrue(selectButton.waitForExistence(timeout: 5))
        selectButton.tap()
        XCTAssertTrue(selectButton.waitForLabel("Using Arlo", timeout: 3))

        // 3. Switch to Codex via the segmented harness picker.
        let codexSegment = app.segmentedControls["voice-harness-picker"].buttons["Codex"]
        XCTAssertTrue(codexSegment.waitForExistence(timeout: 5))
        codexSegment.tap()
        XCTAssertTrue(title.waitForLabel("Choose Codex’s Voice", timeout: 3))
        XCTAssertTrue(currentName.waitForLabel("Cove", timeout: 3))
        XCTAssertEqual(app.staticTexts["voice-current-description"].label, "Composed and direct")
        capture(app, as: "03-codex-voice-selector")

        // 4. Jump to Juniper via page dot, hear sample, and select it.
        let juniperDot = app.buttons["voice-dot-juniper"]
        XCTAssertTrue(juniperDot.waitForExistence(timeout: 5))
        juniperDot.tap()
        XCTAssertTrue(currentName.waitForLabel("Juniper", timeout: 3))
        XCTAssertEqual(app.staticTexts["voice-current-description"].label, "Open and upbeat")
        previewButton.tap()
        XCTAssertTrue(previewButton.waitForLabel("Playing · Tap to stop", timeout: 3))
        selectButton.tap()
        XCTAssertTrue(selectButton.waitForLabel("Using Juniper", timeout: 3))
        capture(app, as: "04-codex-voice-selected")

        // 5. Dismiss and reopen to verify both harness selections persist independently.
        app.buttons["voice-settings-done"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))

        actions.tap()
        XCTAssertTrue(voiceSettings.waitForExistence(timeout: 5))
        voiceSettings.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Choose Antigravity’s Voice")
        XCTAssertTrue(currentName.waitForLabel("Arlo", timeout: 3))
        XCTAssertTrue(selectButton.waitForLabel("Using Arlo", timeout: 3))

        codexSegment.tap()
        XCTAssertTrue(title.waitForLabel("Choose Codex’s Voice", timeout: 3))
        XCTAssertTrue(currentName.waitForLabel("Juniper", timeout: 3))
        XCTAssertTrue(selectButton.waitForLabel("Using Juniper", timeout: 3))

        // 6. Set Antigravity voice as default for all agents and verify it carries over to another agent.
        let agySegment = app.segmentedControls["voice-harness-picker"].buttons["Antigravity"]
        XCTAssertTrue(agySegment.waitForExistence(timeout: 5))
        agySegment.tap()
        XCTAssertTrue(currentName.waitForLabel("Arlo", timeout: 3))
        let defaultAllButton = app.buttons["voice-default-all-button"]
        XCTAssertTrue(defaultAllButton.waitForExistence(timeout: 5))
        defaultAllButton.tap()
        XCTAssertTrue(defaultAllButton.waitForLabel("Default for all agents", timeout: 3))
        capture(app, as: "05-antigravity-default-all-agents")
        app.buttons["voice-settings-done"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))

        // Navigate back to Home and open Hermes agent to verify Arlo landed there too.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.openAgentMainChat("hermes")
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        XCTAssertTrue(voiceSettings.waitForExistence(timeout: 5))
        voiceSettings.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let agySegmentOnHermes = app.segmentedControls["voice-harness-picker"].buttons["Antigravity"]
        if agySegmentOnHermes.waitForExistence(timeout: 3) {
            agySegmentOnHermes.tap()
        }
        XCTAssertTrue(currentName.waitForLabel("Arlo", timeout: 3))
        XCTAssertTrue(defaultAllButton.waitForLabel("Default for all agents", timeout: 3))
        capture(app, as: "06-hermes-inherits-default-voice")
        app.buttons["voice-settings-done"].tap()
    }

    private func capture(_ app: XCUIApplication, as name: String) {
        let screenshot = app.screenshot()
        if let dir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appending(path: "\(name).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private extension XCUIElement {
    func waitForLabel(_ expected: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
