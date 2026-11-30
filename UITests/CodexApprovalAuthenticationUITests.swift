import XCTest

final class CodexApprovalAuthenticationUITests: XCTestCase {
    @MainActor
    func testAuthorizedChatGrantPreservesScopeConfirmation() throws {
        let app = try openApprovalFixture(authentication: "success")
        defer { setAuthentication(false, in: app) }
        let allowChat = app.buttons["codex-approval-acceptForSession"]
        allowChat.tap()
        let confirmation = app.alerts["Allow for this chat?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Keep asking"].tap()
        XCTAssertTrue(allowChat.exists)
        XCTAssertFalse(app.buttons["codex-approval-review-files"].exists)

        allowChat.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Confirm chat access"].tap()
        XCTAssertTrue(app.buttons["codex-approval-review-files"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["codex-approval-authentication-issue"].exists)
        app.buttons["codex-approval-cancel"].tap()
        XCTAssertTrue(app.buttons["codex-approval-tool-arguments"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testCancelledAuthenticationKeepsRequestPendingAndDeclineImmediate() throws {
        try verifyBlockedGrant(authentication: "cancelled", issue: "Device authentication was cancelled.",
                               decision: "decline")
    }

    @MainActor
    func testUnavailableAuthenticationKeepsRequestPendingAndCancelImmediate() throws {
        try verifyBlockedGrant(authentication: "unavailable",
                               issue: "Device authentication is unavailable. Set up a device passcode to approve here.",
                               decision: "cancel")
    }

    @MainActor
    private func verifyBlockedGrant(authentication: String, issue: String, decision: String) throws {
        let app = try openApprovalFixture(authentication: authentication)
        defer { setAuthentication(false, in: app) }
        let allow = app.buttons["codex-approval-accept"]
        allow.tap()
        let failure = app.staticTexts["codex-approval-authentication-issue"]
        XCTAssertTrue(failure.waitForExistence(timeout: 5))
        XCTAssertEqual(failure.label, issue)
        XCTAssertTrue(allow.exists)
        if authentication == "unavailable" { capture(app, as: "Device authentication unavailable for a Codex approval") }
        app.buttons["codex-approval-\(decision)"].tap()
        XCTAssertTrue(app.staticTexts["Fixture received network decision: \(decision)."].waitForExistence(timeout: 8))
    }

    @MainActor
    private func openApprovalFixture(authentication: String) throws -> XCUIApplication {
        continueAfterFailure = false
        guard let port = ProcessInfo.processInfo.environment["RIPTIDE_UX_APPROVAL_FIXTURE_PORT"] else {
            throw XCTSkip("Requires Host/ux_codex_fixture.py --approval-parity.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_CODEX_URL"] = "ws://127.0.0.1:\(port)"
        app.launchEnvironment["RIPTIDE_CODEX_BEARER"] = "fixture-" + String(repeating: "x", count: 40)
        app.launchEnvironment["RIPTIDE_CODEX_WORKSPACE"] = "/riptide-ux-fixture"
        app.launchEnvironment["RIPTIDE_CODEX_APPROVAL_AUTH_FIXTURE"] = authentication
        app.launch()
        app.openAgentMainChat("local-codex")
        XCTAssertTrue(setAuthentication(true, in: app, capture: authentication == "success"))

        let editor = app.descendants(matching: .any).matching(identifier: "codex-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Review the release notes.")
        app.buttons["send-message"].tap()
        let gate = app.descendants(matching: .any)["codex-approval-authentication-required"].firstMatch
        XCTAssertTrue(gate.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["codex-approval-accept"].exists)
        if authentication == "success" { capture(app, as: "Codex approval showing device authentication is required") }
        return app
    }

    @MainActor @discardableResult
    private func setAuthentication(_ enabled: Bool, in app: XCUIApplication, capture shouldCapture: Bool = false) -> Bool {
        let actions = app.buttons["codex-chat-actions"]
        guard actions.waitForExistence(timeout: 5) else { return false }
        actions.tap()
        app.buttons["codex-follow-up-settings"].tap()
        let toggle = app.switches["codex-approval-authentication-setting"]
        guard toggle.waitForExistence(timeout: 5) else { return false }
        let value = enabled ? "1" : "0"
        if toggle.value as? String != value {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        let matches = XCTWaiter.wait(for: [
            XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: toggle)
        ], timeout: 3) == .completed
        if shouldCapture { capture(app, as: "Codex approval authentication setting enabled") }
        app.buttons["Done"].tap()
        return matches
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
