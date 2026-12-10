import XCTest

final class DeviceTerminalUITests: XCTestCase {
    @MainActor
    func testOpenDeviceTerminalRunCommandsAndAttachOutput() throws {
        continueAfterFailure = false
        let captureDir = ProcessInfo.processInfo.environment["RIPTIDE_TERMINAL_CAPTURE_DIR"]
            ?? "/tmp/riptide-terminal-captures"
        try FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)

        func saveScreenshot(_ name: String, app: XCUIApplication) {
            let shot = app.screenshot()
            let path = (captureDir as NSString).appendingPathComponent(name)
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: path))
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        func tapSoftKeys(_ command: String, app: XCUIApplication) {
            for ch in command {
                if ch == " " {
                    app.keys["space"].tap()
                } else {
                    app.keys[String(ch)].tap()
                }
            }
            app.keyboards.buttons["Send"].tap()
        }

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()

        // 1. Verify Unified Home with calm agent strip, then long-press Hermes to verify Terminal in context menu
        let hermesCard = app.buttons["sidebar-agent-hermes"]
        XCTAssertTrue(hermesCard.waitForExistence(timeout: 10), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("01-unified-home-calm.png", app: app)

        hermesCard.press(forDuration: 1.0)
        let contextTerminalBtn = app.buttons["agent-context-open-terminal-hermes"]
        XCTAssertTrue(contextTerminalBtn.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        saveScreenshot("01b-agent-longpress-menu.png", app: app)

        // Dismiss context menu by tapping outside and open Hermes chat
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.9)).tap()
        XCTAssertTrue(hermesCard.waitForExistence(timeout: 5))

        // 2. Open Hermes chat and verify terminal lives in the ellipsis menu (keeping header clean for Call)
        hermesCard.tap()

        let chatActionsBtn = app.buttons["chat-actions"]
        XCTAssertTrue(chatActionsBtn.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["chat-open-terminal"].exists)
        chatActionsBtn.tap()

        let menuTerminalBtn = app.buttons["chat-menu-open-terminal"]
        XCTAssertTrue(menuTerminalBtn.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("02-chat-ellipsis-menu-terminal.png", app: app)

        // 3. Tap Open terminal from ellipsis menu -> open GhosttyVt terminal screen with keyboard + T3 accessory bar
        menuTerminalBtn.tap()
        let terminalHeader = app.descendants(matching: .any).matching(identifier: "terminal-header-title").firstMatch
        XCTAssertTrue(terminalHeader.waitForExistence(timeout: 8), app.debugDescription)
        let optionsBtn = app.buttons["terminal-options-menu"]
        XCTAssertTrue(optionsBtn.waitForExistence(timeout: 8), app.debugDescription)

        // Wait for software keyboard + T3 accessory bar to appear
        XCTAssertTrue(app.keys["l"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["CTRL"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["esc"].exists)
        XCTAssertTrue(app.buttons["Paste"].exists)
        Thread.sleep(forTimeInterval: 0.4)

        // Run real commands through the soft keyboard -> TerminalInputField -> GhosttyVt renderer
        tapSoftKeys("ls", app: app)
        Thread.sleep(forTimeInterval: 0.35)
        tapSoftKeys("git status", app: app)
        Thread.sleep(forTimeInterval: 0.45)
        saveScreenshot("03-terminal-live-output.png", app: app)

        // 4. Open Terminal options menu (sessions, font size, attach output, new/close terminal)
        optionsBtn.tap()
        let captureBtn = app.buttons["terminal-capture-output"]
        XCTAssertTrue(captureBtn.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.3)
        saveScreenshot("04-terminal-options-menu.png", app: app)

        // 5. Capture visible output and verify captured sheet + Attach to chat
        captureBtn.tap()
        let attachBtn = app.buttons["terminal-captured-attach"]
        XCTAssertTrue(attachBtn.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("05-terminal-captured-output.png", app: app)

        attachBtn.tap()
        // Dismisses terminal and returns to chat with attached terminal output in composer
        XCTAssertTrue(chatActionsBtn.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        saveScreenshot("06-chat-with-attached-output.png", app: app)
    }
}
