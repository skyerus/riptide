import XCTest

final class CodexComposerToolsUITests: XCTestCase {
    @MainActor
    func testSelectsAndSendsNativeSkillAndPluginFromTheCodexComposer() throws {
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

        func openPicker() {
            let attachments = app.buttons["add-attachments"]
            XCTAssertTrue(attachments.waitForExistence(timeout: 8))
            attachments.tap()
            let tools = app.buttons["Skills and plugins"]
            XCTAssertTrue(tools.waitForExistence(timeout: 5))
            tools.tap()
        }

        openPicker()
        let skill = app.buttons["codex-tool-skill-Release Check"]
        let plugin = app.buttons["codex-tool-plugin-Issue Board"]
        XCTAssertTrue(skill.waitForExistence(timeout: 5))
        XCTAssertTrue(plugin.exists)
        XCTAssertFalse(app.staticTexts["disabled-skill"].exists)
        XCTAssertFalse(app.staticTexts["Catalog Only"].exists)
        capture(app, as: "Codex skills and plugins picker")
        skill.tap()
        plugin.tap()
        app.buttons["Done"].tap()

        let remove = app.buttons["Remove Release Check"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Remove Issue Board"].exists)
        capture(app, as: "Codex composer with selected skill and plugin")
        remove.tap()
        XCTAssertFalse(remove.exists)
        openPicker()
        // Re-select both in a deliberate order, independently of the existing selection.
        XCTAssertTrue(skill.waitForExistence(timeout: 5))
        plugin.tap()
        skill.tap()
        plugin.tap()
        app.buttons["Done"].tap()

        let send = app.buttons["send-message"]
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(app.staticTexts["The fixture received the skill and plugin selections."].waitForExistence(timeout: 8))
        XCTAssertFalse(remove.exists)
        capture(app, as: "Codex chat after sending skill and plugin")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
