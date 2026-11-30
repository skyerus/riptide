import XCTest

final class CodexWorkflowUITests: XCTestCase {
    @MainActor
    func testPlanGoalHistoryReviewAndCompactionInSavedChat() throws {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_WORKFLOW_FIXTURE_PORT"] else {
            throw XCTSkip("Requires the loopback Codex workflow fixture.")
        }

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
        app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
        app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        app.launch()
        app.openAgentMainChat("local-codex")

        let action = app.buttons["codex-chat-actions"]
        let transcript = app.scrollViews["codex-saved-transcript"]
        let editor = app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        func select(_ label: String) {
            action.tap()
            let tools = app.buttons["codex-workflow-tools"]
            XCTAssertTrue(tools.waitForExistence(timeout: 5))
            tools.tap()
            let choice = app.buttons[label]
            XCTAssertTrue(choice.waitForExistence(timeout: 5), label)
            choice.tap()
        }

        let older = app.buttons["codex-load-older-turns"]
        for _ in 0..<4 where !older.isHittable { transcript.swipeDown() }
        XCTAssertTrue(older.isHittable)
        older.tap()
        let earliest = app.staticTexts["An earlier fixture message."]
        for _ in 0..<4 where !earliest.isHittable { transcript.swipeDown() }
        XCTAssertTrue(earliest.isHittable)
        capture(app, as: "Codex earlier transcript")

        select("Chat Status")
        let context = app.descendants(matching: .any)["codex-status-context"].firstMatch
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertEqual(context.value as? String, "8,000 of 32,000")
        let primaryLimit = app.descendants(matching: .any)["codex-status-rate-limit-codex:primary"].firstMatch
        if !primaryLimit.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(primaryLimit.waitForExistence(timeout: 5))
        XCTAssertEqual(primaryLimit.value as? String, "32% used")
        capture(app, as: "Codex chat status")
        app.buttons["Done"].tap()

        select("Goal")
        let objective = app.descendants(matching: .any).matching(identifier: "codex-goal-objective").firstMatch
        XCTAssertTrue(objective.waitForExistence(timeout: 5))
        objective.tap()
        objective.typeText("Finish the release draft")
        app.buttons["codex-start-goal"].tap()
        let pause = app.buttons["Pause Goal"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        capture(app, as: "Codex active goal")
        pause.tap()
        let resume = app.buttons["Resume Goal"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        app.buttons["Clear Goal"].tap()
        app.buttons["Clear Goal"].firstMatch.tap()
        XCTAssertTrue(objective.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()

        select("Plan Mode")
        let mode = app.descendants(matching: .any).matching(identifier: "codex-plan-indicator").firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("Plan the release review.")
        app.buttons["send-message"].tap()
        XCTAssertTrue(app.staticTexts["Proposed Plan"].waitForExistence(timeout: 5))
        capture(app, as: "Codex proposed plan")
        select("Plan Mode")
        XCTAssertTrue(mode.waitForNonExistence(timeout: 5))

        select("Review Changes")
        let branchChoice = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Base Branch")).firstMatch
        XCTAssertTrue(branchChoice.waitForExistence(timeout: 5))
        branchChoice.tap()
        let branch = app.textFields["codex-review-base-branch"]
        XCTAssertTrue(branch.waitForExistence(timeout: 5))
        branch.tap()
        branch.typeText("main")
        capture(app, as: "Codex review against a branch")
        app.buttons["codex-start-review"].tap()
        XCTAssertTrue(app.staticTexts["No findings in these changes."].waitForExistence(timeout: 5))
        capture(app, as: "Codex inline review result")

        select("Compact Context")
        XCTAssertTrue(app.staticTexts["context-compaction-running"].waitForExistence(timeout: 5))
        capture(app, as: "Codex compacting context")
        XCTAssertTrue(app.staticTexts["context-compaction-completed"].waitForExistence(timeout: 8))
        capture(app, as: "Codex context compacted")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
