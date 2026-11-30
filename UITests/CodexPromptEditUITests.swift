import XCTest

final class CodexPromptEditUITests: XCTestCase {
    @MainActor
    func testPromptRevisionStaysInTheSameChatAndRequiresExplicitSend() throws {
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
        prompt.tap()
        app.typeKey("a", modifierFlags: .command)
        let revised = "Draft two concise release bullets."
        prompt.typeText(revised)
        XCTAssertEqual(prompt.value as? String, revised)
        capture(app, as: "Revise a sent Codex prompt as a follow-up")
        app.buttons["codex-prompt-edit-open"].tap()

        XCTAssertTrue(app.staticTexts["The release improves draft review."].waitForExistence(timeout: 8))
        XCTAssertTrue(original.exists)
        XCTAssertFalse(app.buttons["return-to-main-chat"].exists)
        let expected = "Keep this separate draft\n\n" + revised
        XCTAssertTrue(sourceEditor.waitForExistence(timeout: 8))
        XCTAssertEqual(sourceEditor.value as? String, expected)
        let sentReply = app.staticTexts["The fixture received the revised follow-up in this chat."]
        XCTAssertFalse(sentReply.exists)
        capture(app, as: "Unsent revised follow-up in the same Codex chat")
        app.buttons["send-message"].tap()
        XCTAssertTrue(sentReply.waitForExistence(timeout: 8))
        XCTAssertTrue(original.exists)
        XCTAssertFalse(app.buttons["return-to-main-chat"].exists)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
