import XCTest

final class CodexProjectsUITests: XCTestCase {
    @MainActor
    func testPairsOnceSwitchesProjectsAndAddsFolder() throws {
        continueAfterFailure = false
        let app = try pairStudio(capturePairing: true)
        app.buttons["sidebar-agents"].tap()
        let projects = app.buttons["open-codex-projects"]
        XCTAssertTrue(projects.waitForExistence(timeout: 5))
        projects.tap()
        let selectedStudio = app.buttons["codex-project-studio"]
        XCTAssertTrue(selectedStudio.waitForExistence(timeout: 6))
        capture(app, "Projects from the paired Codex host")
        selectedStudio.tap()
        XCTAssertTrue(app.staticTexts["Reply from Studio."].waitForExistence(timeout: 6))

        openProjectPicker(app)
        let research = app.buttons["codex-project-research"]
        XCTAssertTrue(research.waitForExistence(timeout: 6))
        research.tap()
        XCTAssertTrue(app.staticTexts["Reply from Research."].waitForExistence(timeout: 6))
        capture(app, "Switched to Research on the same host")

        openProjectPicker(app)
        let add = app.buttons["codex-add-project"]
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        add.tap()
        let name = app.textFields["codex-project-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Fieldwork")
        let folder = app.textFields["codex-project-folder"]
        folder.tap()
        folder.typeText("/fixtures")
        app.buttons["Browse this folder"].tap()
        let subfolder = app.buttons["fieldwork"]
        XCTAssertTrue(subfolder.waitForExistence(timeout: 6))
        capture(app, "Choosing an existing folder on the host")
        subfolder.tap()
        let useFolder = app.buttons["Use this folder"]
        XCTAssertTrue(app.staticTexts["/fixtures/fieldwork"].waitForExistence(timeout: 6))
        useFolder.tap()
        app.buttons["codex-save-project"].tap()
        let added = app.buttons["codex-project-fieldwork"]
        XCTAssertTrue(added.waitForExistence(timeout: 6))
        added.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch.waitForExistence(timeout: 6))
        capture(app, "Newly registered Codex project ready for a chat")

        openProjectPicker(app)
        XCTAssertTrue(added.waitForExistence(timeout: 6))
        added.press(forDuration: 1)
        app.buttons["Rename"].tap()
        let rename = app.navigationBars["Rename project"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "Fieldwork")
        name.tap()
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Fieldwork".count) + "Field notes")
        capture(app, "Rename a Codex project")
        app.buttons["codex-save-project"].tap()
        let renamed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Field notes"),
                                                object: added)
        XCTAssertEqual(XCTWaiter.wait(for: [renamed], timeout: 8), .completed)

        selectedStudio.tap()
        XCTAssertTrue(app.staticTexts["Reply from Studio."].waitForExistence(timeout: 8))
        openProjectPicker(app)
        XCTAssertTrue(added.waitForExistence(timeout: 6))
        added.press(forDuration: 1)
        app.buttons["Remove from Codex"].tap()
        let remove = app.buttons["Remove project"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        capture(app, "Remove a Codex project registration")
        remove.tap()
        XCTAssertTrue(added.waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testStartsProjectChatInWorktreeAndCapturesRunLocation() throws {
        continueAfterFailure = false
        let app = try pairStudio()
        openNewChat(app)

        let start = app.buttons["codex-run-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 6))
        capture(app, "Project chat run location")
        let worktree = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "New worktree")).firstMatch
        XCTAssertTrue(worktree.waitForExistence(timeout: 5))
        worktree.tap()
        let branch = app.buttons["codex-run-branch"]
        XCTAssertTrue(branch.waitForExistence(timeout: 6))
        branch.tap()
        app.buttons["release"].tap()
        capture(app, "Worktree and selected base branch")
        start.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch.waitForExistence(timeout: 8))
        capture(app, "Project chat opened in the new worktree")
        app.buttons["codex-chat-actions"].tap()
        app.buttons["codex-workflow-tools"].tap()
        app.buttons["Chat Status"].tap()
        let directory = app.descendants(matching: .any)["codex-status-workspace"].firstMatch
        XCTAssertTrue(directory.waitForExistence(timeout: 5))
        XCTAssertTrue((directory.value as? String)?.hasPrefix("/fixtures/codex-home/worktrees/riptide-") == true)
        capture(app, "Codex worktree status")
    }

    @MainActor
    func testStartsProjectChatAtAnotherRegisteredRoot() throws {
        continueAfterFailure = false
        let app = try pairStudio()
        openNewChat(app)
        let folder = app.buttons["codex-run-folder"]
        XCTAssertTrue(folder.waitForExistence(timeout: 6))
        folder.tap()
        app.buttons["/fixtures/studio/docs"].tap()
        let approvalPicker = app.buttons["codex-run-approval-policy"]
        XCTAssertTrue(approvalPicker.waitForExistence(timeout: 8))
        approvalPicker.tap()
        let approval = app.buttons["Ask before untrusted actions"]
        XCTAssertTrue(approval.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Never request approval"].exists)
        capture(app, "Approval policies allowed by the Codex host")
        approval.tap()
        app.buttons["codex-run-start"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch.waitForExistence(timeout: 8))
    }

    @MainActor
    private func pairStudio(capturePairing: Bool = false) throws -> XCUIApplication {
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_PROJECTS_FIXTURE_PORT"] else {
            throw XCTSkip("Requires Host/ux_codex_projects_fixture.py.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launchEnvironment["RIPTIDE_PROJECTS_FIXTURE_URL"] = "ws://127.0.0.1:\(port)"
        app.launch()

        app.buttons["connect-codex"].tap()
        let address = app.textFields["pair-address"]
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        app.textFields["pair-name"].tap()
        app.textFields["pair-name"].typeText("Design Mac")
        address.tap()
        address.typeText("wss://codex-projects.example.invalid")
        let token = app.secureTextFields["pair-token"]
        token.tap()
        token.typeText("projects-fixture-" + String(repeating: "x", count: 32))
        app.buttons["pair-submit"].tap()

        let studio = app.buttons["pair-project-studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 6))
        if capturePairing { capture(app, "Pairing with Codex projects on one host") }
        studio.tap()
        return app
    }

    private func openNewChat(_ app: XCUIApplication) {
        let agents = app.buttons["sidebar-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 8))
        agents.tap()
        app.buttons["open-codex-projects"].tap()
        let studio = app.buttons["codex-project-studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 8))
        studio.tap()
        XCTAssertTrue(app.staticTexts["Reply from Studio."].waitForExistence(timeout: 8))
        app.buttons["codex-chat-actions"].tap()
        app.buttons["open-side-chats"].tap()
        let newChat = app.buttons["new-chat"]
        XCTAssertTrue(newChat.waitForExistence(timeout: 6))
        newChat.tap()
    }

    private func openProjectPicker(_ app: XCUIApplication) {
        app.buttons["codex-chat-actions"].tap()
        app.buttons["workspace-search"].tap()
        app.buttons["switcher-codex-projects"].tap()
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
