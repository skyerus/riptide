import XCTest

final class CodexLinkedReplyUITests: XCTestCase {
    @MainActor
    func testSelectedReplyTextOpensAnUnsentLinkedChatDraft() throws {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_CHAT_MANAGEMENT_PORT"] else {
            throw XCTSkip("Requires the loopback Codex chat management fixture.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
        app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
        app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        app.launch()
        app.openAgentMainChat("local-codex")

        let editor = app.descendants(matching: .any)["codex-composer"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Keep my original draft.")

        let ask = app.buttons["codex-ask-in-linked-chat-management-reply"]
        XCTAssertTrue(ask.waitForExistence(timeout: 8))
        ask.tap()
        let selector = app.textViews["linked-reply-text"]
        XCTAssertTrue(selector.waitForExistence(timeout: 8))
        XCTAssertEqual(selector.value as? String, "Planning is ready.")
        selector.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 26, dy: 18)).doubleTap()
        let openDraft = app.buttons["open-linked-reply-draft"]
        let hasSelection = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Quote selection"),
                                                      object: openDraft)
        XCTAssertEqual(XCTWaiter.wait(for: [hasSelection], timeout: 5), .completed)
        capture(app, name: "Select a Codex reply excerpt")
        openDraft.tap()

        let returnToParent = app.buttons["return-to-main-chat"]
        XCTAssertTrue(returnToParent.waitForExistence(timeout: 8))
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, "> Planning\n\n")
        XCTAssertFalse(app.staticTexts["> Planning"].exists)
        capture(app, name: "Unsent excerpt in the linked Codex chat")
        returnToParent.tap()
        XCTAssertEqual(editor.value as? String, "Keep my original draft.")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
