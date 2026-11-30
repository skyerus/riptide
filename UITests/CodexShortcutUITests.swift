import XCTest

final class CodexShortcutUITests: XCTestCase {
    @MainActor
    func testColdOpenCodexShortcutWithoutHostShowsPairing() {
        let app = launchShortcut()
        XCTAssertTrue(app.textFields["pair-address"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["pair-code-enter"].exists)
        capture(app, "Open Codex with no paired host")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["connect-codex"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testOpenCodexShortcutAndHardwareChatCommands() throws {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_SHORTCUT_FIXTURE_PORT"] else {
            throw XCTSkip("Start Host/ux_codex_fixture.py --chat-management and pass RIPTIDE_UX_SHORTCUT_FIXTURE_PORT.")
        }
        let app = launchShortcut(port: port)
        let composer = app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        capture(app, "Open Codex goes directly to the connected workspace")

        app.typeKey("k", modifierFlags: [.command, .shift])
        let close = app.buttons["close-chats"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        capture(app, "Switch chats from the hardware keyboard")
        close.tap()

        app.typeKey("r", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.textFields["codex-chat-new-name"].waitForExistence(timeout: 5))
        capture(app, "Rename chat from the hardware keyboard")
        app.buttons["Cancel"].tap()

        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.navigationBars["Review Changes"].waitForExistence(timeout: 5))
        capture(app, "Review changes from the hardware keyboard")
        app.buttons["Cancel"].tap()

        app.typeKey("p", modifierFlags: [.command, .shift])
        app.buttons["codex-chat-actions"].tap()
        XCTAssertTrue(app.buttons["Unpin chat"].waitForExistence(timeout: 5))
        app.tap()

        app.typeKey("a", modifierFlags: [.command, .shift])
        let archive = app.alerts["Archive chat?"]
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        archive.buttons["Cancel"].tap()

        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.buttons["return-to-main-chat"].waitForExistence(timeout: 5))
        capture(app, "New chat from the hardware keyboard")
    }

    @MainActor
    private func launchShortcut(port: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launchEnvironment["RIPTIDE_TEST_OPEN_CODEX_SHORTCUT"] = "1"
        if let port {
            app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
            app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
            app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        }
        app.launch()
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
