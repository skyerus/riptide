import XCTest

final class CodexProjectsUITests: XCTestCase {
    @MainActor
    func testOpensRecentReplyAndComposerBeforeDetailedHistory() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RIPTIDE_CODEX_SLOW_DETAILS_FIXTURE"] == "1")
        continueAfterFailure = false
        let app = try pairHost()
        app.buttons["codex-project-studio"].tap()
        let briefing = app.buttons["sidebar-chat-studio-main"]
        XCTAssertTrue(briefing.waitForExistence(timeout: 8))

        let openedAt = ProcessInfo.processInfo.systemUptime
        briefing.tap()
        let reply = app.staticTexts["Reply from Studio."]
        let composer = app.descendants(matching: .any)["codex-composer"].firstMatch
        let review = app.buttons["open-code-review"]
        XCTAssertTrue(composer.waitForExistence(timeout: 2))
        XCTAssertTrue(reply.exists)
        XCTAssertFalse(review.exists)
        print("Recent reply and composer visible after \(ProcessInfo.processInfo.systemUptime - openedAt) seconds")
        capture(app, "Recent reply and composer while detailed history loads")

        XCTAssertTrue(review.waitForExistence(timeout: 7))
        XCTAssertTrue(reply.exists)
        XCTAssertTrue(composer.exists)
        print("Detailed history visible after \(ProcessInfo.processInfo.systemUptime - openedAt) seconds")
        capture(app, "Recent reply and composer with review changes")
    }

    @MainActor
    func testShowsRecentHistoryWhileTheWriterConnectsThenCanRetry() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RIPTIDE_CODEX_WRITER_LOCK_FIXTURE"] == "1")
        continueAfterFailure = false
        let app = try pairHost()
        app.buttons["codex-project-studio"].tap()
        let briefing = app.buttons["sidebar-chat-studio-main"]
        XCTAssertTrue(briefing.waitForExistence(timeout: 8))
        briefing.tap()

        let reply = app.staticTexts["Reply from Studio."]
        let retry = app.buttons["Try connecting for editing"]
        let composer = app.descendants(matching: .any)["codex-composer"].firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 2))
        XCTAssertFalse(retry.exists)
        XCTAssertFalse(composer.exists)
        XCTAssertTrue(retry.waitForExistence(timeout: 6))
        XCTAssertTrue(reply.exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "active writer")).firstMatch.exists)
        capture(app, "Saved chat while another Codex session is editing")

        app.buttons["codex-load-older-turns"].tap()
        XCTAssertTrue(app.staticTexts["The earlier Studio reply."].waitForExistence(timeout: 5))
        retry.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertTrue(reply.exists)
        XCTAssertFalse(retry.exists)
    }

    @MainActor
    func testProjectChatListSearchesActiveChatsAndArchivesFromRowMenu() throws {
        continueAfterFailure = false
        let app = try pairHost()
        app.buttons["codex-project-studio"].tap()

        let briefing = app.buttons["sidebar-chat-studio-main"]
        let checklist = app.buttons["sidebar-chat-studio-checklist"]
        let search = app.textFields["chat-picker-search"]
        XCTAssertTrue(briefing.waitForExistence(timeout: 8))
        XCTAssertTrue(checklist.exists)
        XCTAssertTrue(app.buttons["new-chat"].exists)
        XCTAssertFalse(app.segmentedControls["codex-chat-catalog"].exists)
        capture(app, "Active chats in a Codex project")

        search.tap()
        search.typeText("briefing")
        XCTAssertTrue(briefing.exists)
        XCTAssertTrue(checklist.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sidebar-chat-research-main"].exists)
        capture(app, "Searching active project chats")

        app.buttons["Clear chat search"].tap()
        let actions = app.buttons["codex-chat-row-actions-studio-checklist"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        app.buttons["Archive chat"].tap()
        app.alerts["Archive chat?"].buttons["Archive"].tap()
        XCTAssertTrue(checklist.waitForNonExistence(timeout: 8))
        XCTAssertTrue(briefing.exists)

        search.tap()
        search.typeText("Retired checklist")
        XCTAssertTrue(app.descendants(matching: .any)["chat-picker-no-results"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(checklist.exists)
    }

    @MainActor
    func testPairsOnceSwitchesProjectsAndAddsFolder() throws {
        continueAfterFailure = false
        let app = try pairHost()
        capture(app, "Projects from the paired Codex host")
        back(app)
        let projects = app.buttons["open-codex-projects"]
        XCTAssertTrue(projects.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "open-codex-projects").count, 1)
        capture(app, "One Codex connector in Agents")
        projects.tap()

        let selectedStudio = app.buttons["codex-project-studio"]
        XCTAssertTrue(selectedStudio.waitForExistence(timeout: 6))
        selectedStudio.tap()
        let studioChat = app.buttons["sidebar-chat-studio-main"]
        let olderChat = app.buttons["sidebar-chat-studio-legacy"]
        let researchChat = app.buttons["sidebar-chat-research-main"]
        XCTAssertTrue(studioChat.waitForExistence(timeout: 8))
        XCTAssertTrue(olderChat.waitForExistence(timeout: 8))
        XCTAssertFalse(researchChat.exists)
        XCTAssertFalse(app.buttons["sidebar-chat-research-shared-folder"].exists)
        XCTAssertFalse(app.buttons["sidebar-chat-unassigned-other"].exists)
        XCTAssertFalse(app.staticTexts["Reply from Studio."].exists)
        capture(app, "Chats in the Studio project")
        studioChat.tap()
        XCTAssertTrue(app.staticTexts["Reply from Studio."].waitForExistence(timeout: 8))
        capture(app, "Opened the Studio briefing")

        back(app)
        XCTAssertTrue(olderChat.waitForExistence(timeout: 6))
        olderChat.tap()
        XCTAssertTrue(app.staticTexts["Reply from the earlier studio chat."].waitForExistence(timeout: 8))
        back(app)
        XCTAssertTrue(olderChat.waitForExistence(timeout: 6))
        back(app)
        let research = app.buttons["codex-project-research"]
        XCTAssertTrue(research.waitForExistence(timeout: 6))
        research.tap()
        XCTAssertTrue(researchChat.waitForExistence(timeout: 8))
        XCTAssertFalse(studioChat.exists)
        researchChat.tap()
        XCTAssertTrue(app.staticTexts["Reply from Research."].waitForExistence(timeout: 8))
        capture(app, "Opened a Research chat on the same host")

        back(app)
        XCTAssertTrue(researchChat.waitForExistence(timeout: 6))
        back(app)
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
        XCTAssertTrue(app.navigationBars["Fieldwork"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["new-chat"].exists)
        capture(app, "Newly registered Codex project ready for a chat")

        back(app)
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

        XCTAssertTrue(added.waitForExistence(timeout: 6))
        added.press(forDuration: 1)
        app.buttons["Remove from Codex"].tap()
        let remove = app.buttons["Remove project"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        capture(app, "Remove a Codex project registration")
        remove.tap()
        XCTAssertTrue(added.waitForNonExistence(timeout: 8))

        app.terminate()
        app.launch()
        let agents = app.buttons["sidebar-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 8))
        agents.tap()
        XCTAssertEqual(app.buttons.matching(identifier: "open-codex-projects").count, 1)
        XCTAssertFalse(app.buttons["Studio"].exists)
        XCTAssertFalse(app.buttons["Research"].exists)
        projects.tap()
        XCTAssertTrue(selectedStudio.waitForExistence(timeout: 8))
    }

    @MainActor
    func testStartsProjectChatInWorktreeAndCapturesRunLocation() throws {
        continueAfterFailure = false
        let app = try pairHost()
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
        let app = try pairHost()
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
    func testBuild29PairingOpensProjectChatsAfterUpgrade() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let namespace = environment["RIPTIDE_UX_BUILD29_FIXTURE_NAMESPACE"],
              let port = environment["RIPTIDE_UX_PROJECTS_FIXTURE_PORT"] else {
            throw XCTSkip("Requires a Codex pairing saved by build 29 on this simulator.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = namespace
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launchEnvironment["RIPTIDE_PROJECTS_FIXTURE_URL"] = "ws://127.0.0.1:\(port)"
        app.launch()

        let agents = app.buttons["sidebar-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 8))
        agents.tap()
        let codex = app.buttons["open-codex-projects"]
        XCTAssertTrue(codex.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "open-codex-projects").count, 1)
        XCTAssertFalse(app.buttons["connect-codex"].exists)
        codex.tap()

        let project = app.buttons["codex-project-studio"]
        XCTAssertTrue(project.waitForExistence(timeout: 8))
        project.tap()
        let chat = app.buttons["sidebar-chat-studio-main"]
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        chat.tap()
        XCTAssertTrue(app.staticTexts["Reply from Studio."].waitForExistence(timeout: 8))
        capture(app, "Opened a saved Codex chat after upgrading from build 29")
    }

    @MainActor
    private func pairHost() throws -> XCUIApplication {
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

        XCTAssertTrue(app.buttons["codex-project-studio"].waitForExistence(timeout: 8))
        return app
    }

    private func openNewChat(_ app: XCUIApplication) {
        let studio = app.buttons["codex-project-studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 8))
        studio.tap()
        XCTAssertTrue(app.buttons["sidebar-chat-studio-main"].waitForExistence(timeout: 8))
        let newChat = app.buttons["new-chat"]
        XCTAssertTrue(newChat.waitForExistence(timeout: 6))
        newChat.tap()
    }

    private func back(_ app: XCUIApplication) {
        let button = app.navigationBars.buttons["BackButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
