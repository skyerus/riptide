import XCTest

final class CodexReviewUITests: XCTestCase {
    @MainActor
    func testReviewChangesAttachesLineCommentsToTheCurrentChat() throws {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_REVIEW_FIXTURE_PORT"] else {
            throw XCTSkip("Start the Codex UX fixture with --review and pass RIPTIDE_UX_REVIEW_FIXTURE_PORT.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
        app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
        app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        app.launch()
        app.openAgentMainChat("local-codex")

        let editor = app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Please keep the heading.")
        let review = app.buttons["open-code-review"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        if !review.isHittable { app.scrollViews["codex-saved-transcript"].swipeDown() }
        review.tap()

        let greeting = app.buttons["code-review-file-0"]
        XCTAssertTrue(greeting.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["code-review-file-1"].exists)
        capture(app, as: "Changed files")
        greeting.tap()

        let options = app.buttons["code-review-options"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        app.buttons["Collapse patch"].tap()
        let expand = app.buttons["expand-code-review-patch"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        expand.tap()
        let added = app.buttons["code-review-line-new-4"]
        XCTAssertTrue(added.waitForExistence(timeout: 5))
        let wrappedHeight = added.frame.height
        options.tap()
        let wrap = app.descendants(matching: .any).matching(identifier: "wrap-code-review-lines").firstMatch
        XCTAssertTrue(wrap.waitForExistence(timeout: 5))
        wrap.tap()
        XCTAssertTrue(added.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(added.frame.height, wrappedHeight)
        options.tap()
        wrap.tap()
        capture(app, as: "File diff with wrapped lines")

        added.tap()
        let location = app.staticTexts["code-review-comment-location"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertEqual(location.label, "Sources/Greeting.swift (new line 4)")
        let comment = app.textViews["code-review-comment"]
        XCTAssertTrue(comment.waitForExistence(timeout: 5))
        comment.tap()
        comment.typeText("Restore the shorter greeting.")
        capture(app, as: "Inline review comment")
        app.buttons["save-code-review-comment"].tap()

        let attach = app.buttons["attach-review-comments"]
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        attach.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let draft = editor.value as? String ?? ""
        XCTAssertTrue(draft.contains("Please keep the heading."))
        XCTAssertTrue(draft.contains("Sources/Greeting.swift"))
        XCTAssertTrue(draft.contains("Restore the shorter greeting."))
        let received = app.staticTexts["Review received in this chat."]
        XCTAssertFalse(received.exists)
        capture(app, as: "Review comments in the original chat draft")
        app.buttons["send-message"].tap()
        XCTAssertTrue(received.waitForExistence(timeout: 10))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
