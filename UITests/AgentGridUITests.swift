import XCTest

final class AgentGridUITests: XCTestCase {
    @MainActor
    func testAgentsGridOpensWorkspaceAndEditsItsPhoto() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        continueAfterFailure = false
        app.launch()

        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)
        XCTAssertFalse(app.buttons["sidebar-group-chats"].exists)
        let grid = app.showAgentGrid()
        let agentsTab = app.buttons["sidebar-agents"]
        XCTAssertGreaterThan(agentsTab.frame.minY, app.frame.midY)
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
        XCTAssertFalse(agentsTab.exists)
        app.buttons["BackButton"].tap()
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
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", "Photo,")).firstMatch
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
        photo.tap()
        let reset = app.buttons["reset-agent-photo"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "agents-custom-photo")
        app.navigationBars["Profile photo"].buttons["Done"].tap()
        XCTAssertTrue(hermes.isHittable)
        capture(app, "agents-grid-customized")

        app.terminate()
        app.launch()
        _ = app.showAgentGrid()
        openPhotoEditor()
        XCTAssertTrue(reset.exists)
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.buttons["choose-agent-photo"].label, "Choose photo")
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
        let tab = buttons["sidebar-agents"]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        if !tab.isSelected { tab.tap() }
        let grid = scrollViews["agent-grid"]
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
