import XCTest

final class CodexPromptEditUITests: XCTestCase {
    @MainActor
    func testEditedPromptIsDraftedInAForkAndSentOnlyOnRequest() throws {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_PROMPT_EDIT_FIXTURE_PORT"] else {
            throw XCTSkip("Requires the loopback Codex prompt edit fixture.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
        app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
        app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        app.launch()
        app.openAgentMainChat("local-codex")

        let original = app.staticTexts["Draft a short release note."]
        let edit = app.buttons["codex-edit-latest-prompt"]
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertTrue(edit.waitForExistence(timeout: 8))
        let sourceEditor = app.descendants(matching: .any)["codex-composer"].firstMatch
        sourceEditor.tap()
        sourceEditor.typeText("Keep this separate draft")
        edit.tap()

        let prompt = app.textViews["codex-prompt-edit-text"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "Draft a short release note.")
        capture(app, as: "Codex edit a sent prompt")
        prompt.tap()
        prompt.typeText(" revised")
        let revised = try XCTUnwrap(prompt.value as? String)
        XCTAssertNotEqual(revised, "Draft a short release note.")
        app.buttons["codex-prompt-edit-open"].tap()

        XCTAssertTrue(app.staticTexts["The release improves draft review."].waitForExistence(timeout: 8))
        XCTAssertFalse(original.exists)
        let forkEditor = app.descendants(matching: .any)["codex-composer"].firstMatch
        XCTAssertTrue(forkEditor.waitForExistence(timeout: 8))
        XCTAssertEqual(forkEditor.value as? String, revised)
        let sentReply = app.staticTexts["The fixture received the edited prompt."]
        XCTAssertFalse(sentReply.exists)
        capture(app, as: "Codex edited prompt draft in new chat")
        app.buttons["send-message"].tap()
        XCTAssertTrue(sentReply.waitForExistence(timeout: 8))

        app.returnToMainChat()
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertEqual(sourceEditor.value as? String, "Keep this separate draft")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
