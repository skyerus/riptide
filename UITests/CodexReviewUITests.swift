import XCTest

final class CodexReviewUITests: XCTestCase {
    @MainActor
    func testReviewChangesAttachesLineCommentsToTheCurrentChat() throws {
        continueAfterFailure = false
        let app = try launchReviewChat()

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
    func testOpensFullChangedSourceAndAddsFileReferenceToTheCurrentDraft() throws {
        continueAfterFailure = false
        let app = try launchReviewChat()
        let editor = app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Could you check the full greeting?")
        let review = app.buttons["open-code-review"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        if !review.isHittable { app.scrollViews["codex-saved-transcript"].swipeDown() }
        review.tap()

        let deleted = app.buttons["code-review-file-2"]
        XCTAssertTrue(deleted.waitForExistence(timeout: 5))
        deleted.tap()
        let openSource = app.descendants(matching: .any).matching(identifier: "view-code-review-source").firstMatch
        XCTAssertTrue(openSource.waitForExistence(timeout: 5))
        openSource.tap()
        XCTAssertTrue(app.staticTexts["This file was deleted. Its previous contents are available in the diff."].waitForExistence(timeout: 5))
        capture(app, as: "Deleted source unavailable")
        back(in: app, to: "Legacy.swift").tap()
        back(in: app, to: "Changed files").tap()

        let greeting = app.buttons["code-review-file-0"]
        XCTAssertTrue(greeting.waitForExistence(timeout: 5))
        greeting.tap()
        XCTAssertTrue(openSource.waitForExistence(timeout: 5))
        openSource.tap()
        let surroundingSource = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "personalizedGreeting"))
        XCTAssertTrue(surroundingSource.firstMatch.waitForExistence(timeout: 5))
        capture(app, as: "Full source with surrounding context")

        app.buttons["code-review-source-options"].tap()
        app.buttons["attach-code-review-source"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let draft = editor.value as? String ?? ""
        XCTAssertTrue(draft.contains("Could you check the full greeting?"))
        XCTAssertTrue(draft.contains("File reference: \"Sources/Greeting.swift\""))
        XCTAssertFalse(draft.contains("personalizedGreeting"))
        let received = app.staticTexts["Source reference received in this chat."]
        XCTAssertFalse(received.exists)
        capture(app, as: "File reference in the original chat draft")
        app.buttons["send-message"].tap()
        XCTAssertTrue(received.waitForExistence(timeout: 10))
    }

    @MainActor
    private func launchReviewChat() throws -> XCUIApplication {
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
        return app
    }

    @MainActor
    private func back(in app: XCUIApplication, to previousTitle: String) -> XCUIElement {
        app.navigationBars.buttons.matching(NSPredicate(format: "label == %@ OR label == 'Back'", previousTitle)).firstMatch
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
