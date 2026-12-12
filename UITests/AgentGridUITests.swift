import XCTest

final class AgentGridUITests: XCTestCase {
    @MainActor
    func testAgentsGridOpensWorkspaceAndEditsItsPhoto() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ASSISTANT_PROGRESS"] = "1"
        continueAfterFailure = false
        app.launch()

        XCTAssertFalse(app.buttons["sidebar-group-chats"].exists)
        XCTAssertTrue(app.buttons["sidebar-agents"].waitForExistence(timeout: 8))
        let grid = app.showAgentGrid()
        let openClaw = grid.buttons["sidebar-agent-openclaw"]
        let hermes = grid.buttons["sidebar-agent-hermes"]
        XCTAssertTrue(openClaw.waitForExistence(timeout: 8))
        XCTAssertTrue(hermes.waitForExistence(timeout: 8))
        capture(app, "agents-gradient-grid")

        hermes.tap()
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))
        XCTAssertEqual(app.chatHeading.label, "Main Chat")
        XCTAssertTrue((app.chatHeading.value as? String)?.hasPrefix("Hermes") == true,
                      "Unexpected chat heading value: \(String(describing: app.chatHeading.value))")
        XCTAssertFalse(app.scrollViews["main-chat-agents"].exists)
        XCTAssertFalse(app.buttons["open-side-chats"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(hermes.waitForExistence(timeout: 8))

        func openPhotoEditor() {
            hermes.press(forDuration: 1)
            let edit = app.buttons["edit-agent-photo"]
            XCTAssertTrue(edit.waitForExistence(timeout: 5))
            edit.tap()
            XCTAssertTrue(app.buttons["choose-agent-photo"].waitForExistence(timeout: 5))
        }

        openPhotoEditor()
        capture(app, "agents-photo-editor")
        let choose = app.buttons["choose-agent-photo"]
        let hasSeededPhoto = ProcessInfo.processInfo.environment["RIPTIDE_AVATAR_PHOTO_SEEDED"] == "1"
        let label = ProcessInfo.processInfo.environment["RIPTIDE_AVATAR_PHOTO_LABEL"] ?? "Photo,"
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        choose.tap()
        if hasSeededPhoto { XCTAssertTrue(photo.waitForExistence(timeout: 12), app.debugDescription) }
        let close = app.buttons["Cancel"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "agents-system-photo-picker")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(choose.isHittable)
        XCTAssertEqual(choose.label, "Choose photo")
        capture(app, "agents-photo-picker-dismissed")

        guard hasSeededPhoto else { return }
        choose.tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 12), app.debugDescription)
        if photo.isHittable {
            photo.tap()
        } else {
            // The system Photos process can expose visible cells without an XCTest hit point.
            let frame = photo.frame
            XCTAssertTrue(app.frame.contains(frame) && !frame.isEmpty)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        }
        let reset = app.buttons["reset-agent-photo"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "agents-custom-photo")
        app.navigationBars["Profile photo"].buttons["Done"].tap()
        XCTAssertTrue(hermes.isHittable)
        capture(app, "agents-grid-customized")

        // Reopen the saved portrait directly in a call, before visiting the roster.
        app.terminate()
        app.launchEnvironment["RIPTIDE_MOONPOOL_CALL"] = "1"
        app.launchEnvironment["RIPTIDE_MOONPOOL_THINKING"] = "1"
        app.launch()
        let minimize = app.buttons["minimize-voice-call"]
        XCTAssertTrue(minimize.waitForExistence(timeout: 10))
        capture(app, "agents-portrait-thinking")
        minimize.tap()
        app.openAgentMainChat("hermes")
        app.openSideChats()
        app.buttons["new-chat"].tap()
        XCTAssertTrue(app.staticTexts["empty-chat"].waitForExistence(timeout: 8))
        capture(app, "agents-portrait-ready")
        let field = app.descendants(matching: .any)["chat-composer"]
        field.tap()
        field.typeText("Check the workspace")
        app.buttons["send-message"].tap()
        let stop = app.buttons["stop-reply"]
        XCTAssertTrue(stop.waitForExistence(timeout: 6))
        capture(app, "agents-portrait-working")
        XCTAssertTrue(stop.waitForNonExistence(timeout: 15))
        capture(app, "agents-portrait-reply")
        app.navigationBars.buttons.firstMatch.tap()
        _ = app.showAgentGrid()
        openPhotoEditor()
        XCTAssertTrue(reset.exists)
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.buttons["choose-agent-photo"].label, "Choose photo")
        capture(app, "agents-portrait-removed")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
extension XCUIApplication {
    var chatHeading: XCUIElement { descendants(matching: .any).matching(identifier: "chat-heading").firstMatch }

    @discardableResult
    func showAgentGrid() -> XCUIElement {
        let grid = scrollViews["agent-grid"]
        if !grid.exists {
            let tab = buttons["sidebar-agents"]
            XCTAssertTrue(tab.waitForExistence(timeout: 8))
            tab.tap()
        }
        XCTAssertTrue(grid.waitForExistence(timeout: 8))
        return grid
    }

    func openAgentMainChat(_ id: String) {
        let agent = showAgentGrid().buttons["sidebar-agent-\(id)"]
        XCTAssertTrue(agent.waitForExistence(timeout: 10))
        agent.tap()
    }

    var chatActions: XCUIElement {
        buttons.matching(NSPredicate(format: "identifier IN %@", ["chat-actions", "codex-chat-actions"])).firstMatch
    }

    func openSideChats(timeout: TimeInterval = 8) {
        let menu = chatActions
        XCTAssertTrue(menu.waitForExistence(timeout: timeout))
        menu.tap()
        let button = buttons["open-side-chats"]
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        button.tap()
        XCTAssertTrue(buttons["close-chats"].waitForExistence(timeout: 8))
    }

    func returnToMainChat() {
        let button = buttons["return-to-main-chat"]
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        button.tap()
        XCTAssertTrue(chatActions.waitForExistence(timeout: 8))
    }
}
