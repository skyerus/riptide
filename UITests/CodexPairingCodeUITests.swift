import XCTest

final class CodexPairingCodeUITests: XCTestCase {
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
    private func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
