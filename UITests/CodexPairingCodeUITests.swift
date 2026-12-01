import XCTest

final class CodexPairingCodeUITests: XCTestCase {
    @MainActor
    func testPinnedSSHShowsTheHostAndDeviceKeyBeforeContinuing() throws {
        let environment = ProcessInfo.processInfo.environment
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launch()

        let codex = app.buttons["connect-codex"]
        XCTAssertTrue(codex.waitForExistence(timeout: 8))
        codex.tap()
        app.buttons["pair-code-enter"].tap()
        let entry = app.secureTextFields["pair-code-text"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        let fixturePort = environment["RIPTIDE_UX_CODEX_SSH_PORT"]
        let fixtureUser = environment["RIPTIDE_UX_CODEX_SSH_USER"] ?? "codex"
        let address = fixturePort.map { "ssh://\(fixtureUser)@127.0.0.1:\($0)" } ?? "ssh://codex@relay.example.invalid"
        let pin = environment["RIPTIDE_UX_CODEX_SSH_PIN"] ?? "SHA256:" + String(repeating: "A", count: 43)
        let invite = environment["RIPTIDE_UX_CODEX_SSH_INVITATION"] ?? String(repeating: "A", count: 43)
        let code = #"riptide-codex-pairing/3:{"endpoint":"\#(address)","name":"Fixture Mac","sshHostFingerprint":"\#(pin)","invitation":"\#(invite)"}"#
        entry.tap()
        entry.typeText(code)
        app.buttons["pair-code-submit"].tap()

        XCTAssertTrue(app.staticTexts["pair-code-imported"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["pair-invitation-address"].firstMatch.value as? String, address)
        XCTAssertTrue(app.descendants(matching: .any)["pair-codex-ssh-fingerprint"].firstMatch.exists)
        XCTAssertFalse(app.secureTextFields["pair-token"].exists)
        XCTAssertFalse(app.navigationBars["Choose a project"].exists)
        let copy = app.buttons["pair-ssh-public-key"]
        XCTAssertTrue(copy.exists)
        capture("Codex pinned SSH pairing review", app)
        copy.tap()
        XCTAssertTrue(copy.label.contains("Public key copied"))
        guard fixturePort != nil else { return }

        app.buttons["pair-submit"].tap()
        let project = app.buttons["pair-project-studio"]
        XCTAssertTrue(project.waitForExistence(timeout: 15))
        capture("Codex project choices after pinned SSH pairing", app)
        project.tap()
        XCTAssertTrue(app.buttons["sidebar-agents"].waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        let agents = app.buttons["sidebar-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 8))
        agents.tap()
        app.buttons["open-codex-projects"].tap()
        XCTAssertTrue(app.buttons["codex-project-studio"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testTextFallbackRejectsInvalidCodeAndFillsSecureFormWithoutPairing() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launch()

        let codex = app.buttons["connect-codex"]
        XCTAssertTrue(codex.waitForExistence(timeout: 8))
        codex.tap()
        let pairingForm = app.navigationBars["Pair remote"]
        XCTAssertTrue(pairingForm.waitForExistence(timeout: 5))
        app.buttons["pair-code-enter"].tap()
        let entry = app.secureTextFields["pair-code-text"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        capture("Codex pairing code entry", app)

        entry.tap()
        entry.typeText("wrong")
        app.buttons["pair-code-submit"].tap()
        XCTAssertTrue(app.staticTexts["pair-code-error"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Enter pairing code"].exists)
        app.navigationBars["Enter pairing code"].buttons["Cancel"].tap()
        XCTAssertTrue(pairingForm.waitForExistence(timeout: 5))
        app.buttons["pair-code-enter"].tap()

        let address = "wss://codex-pairing.example.invalid/agent"
        let token = "fixture-" + String(repeating: "x", count: 40)
        let code = #"riptide-codex-pairing/1:{"endpoint":"\#(address)","name":"Fixture Mac","token":"\#(token)"}"#
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText(code)
        app.buttons["pair-code-submit"].tap()

        let imported = app.staticTexts["pair-code-imported"]
        XCTAssertTrue(imported.waitForExistence(timeout: 5))
        XCTAssertTrue(pairingForm.exists)
        XCTAssertEqual(app.textFields["pair-name"].value as? String, "Fixture Mac")
        XCTAssertEqual(app.textFields["pair-address"].value as? String, address)
        let credential = app.secureTextFields["pair-token"]
        XCTAssertTrue(credential.exists)
        XCTAssertNotEqual(credential.value as? String, token)
        XCTAssertNotEqual(credential.value as? String, credential.placeholderValue)
        XCTAssertTrue(app.buttons["pair-submit"].isEnabled)
        XCTAssertFalse(app.navigationBars["Choose a project"].exists)
        XCTAssertFalse(app.buttons["sidebar-inbox"].exists)
        capture("Codex pairing review", app)
    }

    @MainActor
    func testOneTimeCodeWaitsForConsentAndRetriesWithTheSameCredential() throws {
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_PAIRING_FIXTURE_PORT"] else {
            throw XCTSkip("Requires Host/ux_codex_pairing_fixture.py with a trusted simulator certificate.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "0"
        app.launch()

        let codex = app.buttons["connect-codex"]
        XCTAssertTrue(codex.waitForExistence(timeout: 8))
        codex.tap()
        app.buttons["pair-code-enter"].tap()

        let address = "wss://localhost:\(port)/codex"
        let bridgeInvitation = ProcessInfo.processInfo.environment["RIPTIDE_UX_DEVICE_PAIRING_INVITATION"]
        let invitation = bridgeInvitation ?? String(repeating: "A", count: 43)
        let code = #"riptide-codex-pairing/2:{"endpoint":"\#(address)","name":"Fixture Mac","invitation":"\#(invitation)"}"#
        let entry = app.secureTextFields["pair-code-text"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText(code)
        app.buttons["pair-code-submit"].tap()

        XCTAssertTrue(app.staticTexts["pair-code-imported"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["pair-name"].value as? String, "Fixture Mac")
        let hostAddress = app.descendants(matching: .any).matching(identifier: "pair-invitation-address").firstMatch
        XCTAssertEqual(hostAddress.value as? String, address)
        XCTAssertFalse(app.textFields["pair-address"].exists)
        XCTAssertFalse(app.secureTextFields["pair-token"].exists)
        XCTAssertFalse(app.navigationBars["Choose a project"].exists)
        capture("Review one-time Codex pairing", app)

        let submit = app.buttons["pair-submit"]
        submit.tap()
        if bridgeInvitation == nil {
            let failure = app.staticTexts["pair-error"]
            XCTAssertTrue(failure.waitForExistence(timeout: 16))
            XCTAssertTrue(failure.label.contains("pairing service"))
            submit.tap()
            XCTAssertTrue(failure.waitForExistence(timeout: 18))
            XCTAssertFalse(failure.label.contains("pairing service"))
            submit.tap()
        }

        let studio = app.buttons["pair-project-studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 12))
        capture("Choose a project after verifying the Codex account", app)
        studio.tap()
        let pairError = app.staticTexts["pair-error"]
        if pairError.exists {
            XCTFail(pairError.label)
            return
        }
        XCTAssertTrue(app.buttons["sidebar-agents"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars["Choose a project"].exists)

        app.terminate()
        app.launch()
        let agents = app.buttons["sidebar-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 8))
        agents.tap()
        app.buttons["open-codex-projects"].tap()
        XCTAssertTrue(app.buttons["codex-project-studio"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
