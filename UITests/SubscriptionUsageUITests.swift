import XCTest

final class SubscriptionUsageUITests: XCTestCase {
    @MainActor
    func testPerExecutorUsageSwitchesBetweenAntigravityAndCodexInHermesChat() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ANTIGRAVITY_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_CONTEXT_COMPACTION"] = "1"
        app.launch()

        app.openAgentMainChat("antigravity")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        // 1. Open Usage via the chat ellipsis menu while Google Antigravity is active.
        let actions = app.buttons["chat-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        let usageMenu = app.buttons["chat-usage"]
        XCTAssertTrue(usageMenu.waitForExistence(timeout: 5))
        capture(app, as: "01-hermes-ellipsis-menu")
        usageMenu.tap()

        // 2. Half-height Antigravity Usage drawer with multi-pool quotas and current model highlight.
        let planLabel = app.staticTexts["usage-plan-label"]
        XCTAssertTrue(planLabel.waitForExistence(timeout: 5))
        XCTAssertEqual(planLabel.label, "Google AI Ultra")
        let activeBadge = app.staticTexts["usage-current-model-badge"]
        XCTAssertTrue(activeBadge.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["usage-window-gemini-pro-5h"].firstMatch.waitForExistence(timeout: 5))
        capture(app, as: "02-antigravity-usage-drawer-medium")

        let navBar = app.navigationBars["Antigravity Usage"]
        if navBar.exists { navBar.swipeUp() }
        let partnerWindow = app.descendants(matching: .any)["usage-window-claude-3p-5h"].firstMatch
        if !partnerWindow.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(partnerWindow.waitForExistence(timeout: 5))
        capture(app, as: "03-antigravity-usage-drawer-expanded")

        app.buttons["usage-done"].tap()
        XCTAssertTrue(planLabel.waitForNonExistence(timeout: 5))

        // 3. Context ring popover shows context + 1-tap Antigravity usage bridge.
        let contextRing = app.buttons["context-usage"]
        XCTAssertTrue(contextRing.waitForExistence(timeout: 5))
        contextRing.tap()
        XCTAssertTrue(app.staticTexts["context-values"].waitForExistence(timeout: 5))
        let openUsageFromContext = app.buttons["context-open-usage"]
        XCTAssertTrue(openUsageFromContext.waitForExistence(timeout: 5))
        capture(app, as: "04-context-popover-usage-bridge")

        openUsageFromContext.tap()
        XCTAssertTrue(planLabel.waitForExistence(timeout: 5))
        app.buttons["usage-done"].tap()
        XCTAssertTrue(planLabel.waitForNonExistence(timeout: 5))

        // 4. Switch execution runtime in the SAME Hermes chat from Antigravity to Codex and open Usage.
        let modelButton = app.buttons["model-options"]
        XCTAssertTrue(modelButton.waitForExistence(timeout: 5))
        modelButton.tap()
        let runtimeRow = app.buttons["config-picker-execution_runtime"]
        XCTAssertTrue(runtimeRow.waitForExistence(timeout: 5))
        runtimeRow.tap()
        let codexChoice = app.buttons["config-execution_runtime-codex_app_server"]
        XCTAssertTrue(codexChoice.waitForExistence(timeout: 5))
        codexChoice.tap()
        if app.buttons["Done"].waitForExistence(timeout: 2) { app.buttons["Done"].tap() }

        actions.tap()
        XCTAssertTrue(usageMenu.waitForExistence(timeout: 5))
        usageMenu.tap()

        XCTAssertTrue(app.navigationBars["Codex Usage"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["usage-window-codex:primary"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["usage-window-codex:secondary"].firstMatch.waitForExistence(timeout: 5))
        capture(app, as: "05-codex-usage-drawer")
        app.buttons["usage-done"].tap()
    }

    @MainActor
    func testAntigravityAutoCompactionRendersInTranscript() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ANTIGRAVITY_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_CONTEXT_COMPACTION"] = "1"
        app.launch()

        app.openAgentMainChat("antigravity")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        editor.tap()
        editor.typeText("Summarize the architecture notes")
        app.buttons["send-message"].tap()
        let allowOnce = app.buttons["Allow once"]
        if allowOnce.waitForExistence(timeout: 5) { allowOnce.tap() }
        let liveRunning = app.staticTexts["context-compaction-running"]
        XCTAssertTrue(liveRunning.waitForExistence(timeout: 6))
        let liveCompacted = app.staticTexts.matching(
            NSPredicate(format: "identifier == 'context-compaction-completed' AND label CONTAINS '·'")
        ).firstMatch
        XCTAssertTrue(liveCompacted.waitForExistence(timeout: 14))
        capture(app, as: "06-antigravity-auto-compaction")
    }

    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
