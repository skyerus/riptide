import XCTest

/// Exercises native pairing against authenticated loopback WebSocket endpoints.
final class UniversalAgentUITests: XCTestCase {
    private let workspace = "/riptide-unified-agent-fixture"
    private let mainID = "overlapping-main-session"
    private let token = "fixture-" + String(repeating: "x", count: 40)

    @MainActor
    func testPairsGenericACPReplaysHistoryStreamsAndNamespacesOverlappingSessions() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let acpPort = environment["RIPTIDE_UNIVERSAL_AGENT_ACP_PORT"],
              let grokPort = environment["RIPTIDE_UNIVERSAL_AGENT_GROK_PORT"] else {
            throw XCTSkip("Start two trusted loopback Host/ux_acp_fixture.py hosts and set RIPTIDE_UNIVERSAL_AGENT_ACP_PORT and RIPTIDE_UNIVERSAL_AGENT_GROK_PORT.")
        }
        continueAfterFailure = false
        let app = freshApp()

        // These are intentionally product identifiers: the route has no special-case fixture backend.
        for identifier in ["connect-acp", "connect-grokBuild", "connect-devinCLI"] {
            XCTAssertTrue(app.buttons[identifier].waitForExistence(timeout: 8), "Missing \(identifier)")
        }
        capture(app, named: "agent-connectors")

        pair(app, connect: "connect-acp", name: "ACP-compatible agent", port: acpPort, first: true,
             formCapture: "pair-acp")
        open(app, agent: "ACP-compatible agent")
        let acpHistory = app.staticTexts["The release draft is ready to review."]
        XCTAssertTrue(acpHistory.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["native-call-in-chat"].exists)
        XCTAssertFalse(app.buttons["dictation-start"].exists)

        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("What should we check before release?")
        app.buttons["send-message"].tap()
        let streamed = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Run the smoke tests")).firstMatch
        XCTAssertTrue(streamed.waitForExistence(timeout: 15))
        let completed = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Then verify the rollback steps.")).firstMatch
        XCTAssertTrue(completed.waitForExistence(timeout: 8))
        capture(app, named: "unified-agent-chat")

        // A second provider deliberately shares the wire session ID.  Its local profile namespace must not
        // overwrite the first provider's saved chat after a relaunch.
        app.navigationBars.buttons["BackButton"].tap()
        app.showAgentGrid()
        app.buttons["edit-roster"].tap()
        app.buttons["pair-remote"].tap()
        pair(app, connect: "connect-grokBuild", name: "Grok Build", port: grokPort, first: false)
        app.navigationBars["Manage agents"].buttons["Done"].tap()
        open(app, agent: "Grok Build")
        let grokHistory = app.staticTexts["Grok Build saved history."]
        XCTAssertTrue(grokHistory.waitForExistence(timeout: 12))
        XCTAssertFalse(streamed.exists, "An overlapping wire session ID leaked the ACP-compatible history into Grok Build.")

        app.terminate()
        app.launch()
        open(app, agent: "ACP-compatible agent")
        XCTAssertTrue(acpHistory.waitForExistence(timeout: 12))
        XCTAssertTrue(streamed.waitForExistence(timeout: 15), "The first provider did not reopen its own replayed history.")
        XCTAssertFalse(grokHistory.exists, "Grok Build history leaked into ACP-compatible agent after relaunch.")
        app.navigationBars.buttons["BackButton"].tap()
        open(app, agent: "Grok Build")
        XCTAssertTrue(grokHistory.waitForExistence(timeout: 12), "The overlapping session ID crossed provider namespaces.")
        XCTAssertFalse(streamed.exists, "ACP-compatible agent reply leaked into Grok Build after relaunch.")
    }

    @MainActor
    func testExecutionRuntimeSwitchRetainsTheExistingChat() throws {
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_EXECUTION_RUNTIME_PORT"] else {
            throw XCTSkip("Start the loopback fixture with --execution-runtime.")
        }
        continueAfterFailure = false
        let app = freshApp()
        pair(app, connect: "connect-acp", name: "Hermes QA", port: port, first: true)
        open(app, agent: "Hermes QA")
        let history = app.staticTexts["A reply from the original Codex turn."]
        XCTAssertTrue(history.waitForExistence(timeout: 12))
        let settings = app.buttons["model-options"]
        XCTAssertTrue(waitForValue("Atlas", in: settings))
        settings.tap()
        let model = app.buttons["config-picker-fixture_model"]
        let runtime = app.buttons["config-picker-execution_runtime"]
        XCTAssertTrue(waitForValue("Atlas", in: model))
        XCTAssertTrue(waitForValue("Codex", in: runtime))
        capture(app, named: "hermes-model-and-runtime-drawer")

        model.tap()
        let mini = app.buttons["config-fixture_model-mini"]
        XCTAssertTrue(mini.waitForExistence(timeout: 5))
        capture(app, named: "hermes-model-choices")
        mini.tap()
        XCTAssertTrue(waitForValue("Atlas Mini", in: settings))

        settings.tap()
        XCTAssertTrue(waitForValue("Codex", in: runtime))
        runtime.tap()
        let antigravity = app.buttons["config-execution_runtime-antigravity_acp"]
        XCTAssertTrue(antigravity.waitForExistence(timeout: 5))
        capture(app, named: "hermes-execution-runtime-choices")
        antigravity.tap()
        XCTAssertTrue(waitForValue("Gemini 4 Neon, High", in: settings))
        XCTAssertTrue(history.exists)

        settings.tap()
        XCTAssertTrue(waitForValue("Google Antigravity", in: runtime))
        let geminiModel = app.buttons["config-picker-antigravity_model"]
        XCTAssertTrue(waitForValue("Gemini 4 Neon", in: geminiModel))
        XCTAssertFalse(model.exists)
        let effort = app.descendants(matching: .any).matching(identifier: "intelligence-steps").firstMatch
        XCTAssertTrue(waitForValue("High", in: effort))
        XCTAssertFalse(app.buttons["advanced-model-controls"].exists)
        effort.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5)).tap()
        XCTAssertTrue(waitForValue("Low", in: effort))
        capture(app, named: "hermes-antigravity-drawer-without-duplicate-advanced")
        geminiModel.tap()
        let carbon = app.buttons["config-antigravity_model-gemini-4-carbon"]
        XCTAssertTrue(carbon.waitForExistence(timeout: 5))
        capture(app, named: "hermes-antigravity-model-choices")
        carbon.tap()
        XCTAssertTrue(waitForValue("Gemini 4 Carbon, Low", in: settings))

        settings.tap()
        XCTAssertTrue(waitForValue("Gemini 4 Carbon", in: geminiModel))
        runtime.tap()
        let codex = app.buttons["config-execution_runtime-codex_app_server"]
        XCTAssertTrue(codex.waitForExistence(timeout: 5))
        codex.tap()
        XCTAssertTrue(waitForValue("Atlas Mini", in: settings))
        XCTAssertTrue(history.exists)

        settings.tap()
        runtime.tap()
        XCTAssertTrue(antigravity.waitForExistence(timeout: 5))
        antigravity.tap()
        XCTAssertTrue(waitForValue("Gemini 4 Carbon, Low", in: settings))
        XCTAssertTrue(history.exists)
    }

    @MainActor
    func testDevinCLISharesNativeFastModeAndDictation() throws {
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UNIVERSAL_AGENT_DEVIN_PORT"] else {
            throw XCTSkip("Start the trusted loopback ACP fixture for the Devin CLI preset.")
        }
        continueAfterFailure = false
        let app = freshApp(relayAudio: true)
        pair(app, connect: "connect-devinCLI", name: "Devin CLI", port: port, first: true)
        open(app, agent: "Devin CLI")
        XCTAssertTrue(app.staticTexts["Devin CLI saved history."].waitForExistence(timeout: 12))
        let fast = app.buttons["fast-mode"]
        XCTAssertTrue(fast.waitForExistence(timeout: 8))
        XCTAssertEqual(fast.value as? String, "Off")
        fast.tap()
        XCTAssertTrue(waitForValue("On", in: fast))

        let dictate = app.buttons["dictation-start"]
        XCTAssertTrue(dictate.waitForExistence(timeout: 8))
        dictate.tap()
        let stop = app.buttons["dictation-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        stop.tap()
        let composer = app.textViews["chat-composer"]
        XCTAssertTrue(waitForValue("Check the rollback steps.", in: composer))
        capture(app, named: "agent-composer-parity")
    }

    @MainActor
    private func waitForValue(_ value: String, in element: XCUIElement) -> Bool {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter.wait(for: [expected], timeout: 8) == .completed
    }

    @MainActor
    private func freshApp(relayAudio: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        if relayAudio { app.launchEnvironment["RIPTIDE_DICTATION_RELAY_FIXTURE"] = "1" }
        app.launch()
        return app
    }

    @MainActor
    private func pair(_ app: XCUIApplication, connect: String, name: String, port: String, first: Bool,
                      formCapture: String? = nil) {
        if first {
            XCTAssertTrue(app.buttons[connect].waitForExistence(timeout: 8))
            app.buttons[connect].tap()
        }
        let form = app.navigationBars["Pair remote"]
        XCTAssertTrue(form.waitForExistence(timeout: 8))
        if !first {
            let backend = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Backend")).firstMatch
            XCTAssertTrue(backend.waitForExistence(timeout: 5))
            backend.tap()
            XCTAssertTrue(app.buttons[name].waitForExistence(timeout: 5))
            app.buttons[name].tap()
        }
        if let formCapture { capture(app, named: formCapture) }
        func fill(_ field: XCUIElement, _ value: String) {
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText(value)
        }
        fill(app.textFields["Name"], name)
        fill(app.textFields["pair-address"], "wss://127.0.0.1:\(port)")
        fill(app.textFields["Absolute workspace path"], workspace)
        fill(app.textFields["pair-main-id"], mainID)
        fill(app.secureTextFields["pair-token"], token)
        form.buttons["Pair"].tap()
        if !form.waitForNonExistence(timeout: 30) {
            let error = app.staticTexts["pair-error"]
            XCTFail(error.exists ? error.label : "Pairing form did not close.")
        }
    }

    @MainActor
    private func open(_ app: XCUIApplication, agent: String) {
        let button = app.showAgentGrid().buttons[agent]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 12))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
