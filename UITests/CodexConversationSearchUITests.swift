import XCTest

final class CodexConversationSearchUITests: XCTestCase {
    @MainActor
    func testSwitcherFindsAChatByConversationText() throws {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_CHAT_MANAGEMENT_PORT"] else {
            throw XCTSkip("Requires the Codex chat-management fixture.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
        app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
        app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        app.launch()

        XCTAssertTrue(app.buttons["sidebar-agents"].waitForExistence(timeout: 8))
        app.buttons["sidebar-agents"].tap()
        app.buttons["sidebar-agent-local-codex"].tap()
        let actions = app.buttons["codex-chat-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 8))
        actions.tap()
        app.buttons["workspace-search"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("mangrove")
        let match = app.buttons["switch-content-match-local-codex-fixture-side-thread"]
        XCTAssertTrue(match.waitForExistence(timeout: 8))
        XCTAssertTrue(match.label.contains("mangrove"))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Conversation search across Codex projects"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        match.tap()
        XCTAssertTrue(app.staticTexts["The mangrove budget belongs to the November plan."].waitForExistence(timeout: 8))
    }
}
