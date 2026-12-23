import XCTest

final class ActionCardUITests: XCTestCase {
    @MainActor
    func testMultiCardDigestInlineEditAndResolvedTransition() throws {
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ACTION_CARD_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_LOCAL_SENDER"] = "Skye"
        app.launch()

        app.openAgentMainChat("sable-socials")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8), app.debugDescription)

        // 1. Verify pending card + peer-resolved card render cleanly with zero raw control tags.
        let approveButton = app.buttons["action-card-card_launch_post-button-approve_schedule"]
        let editButton = app.buttons["action-card-card_launch_post-button-edit"]
        let skipButton = app.buttons["action-card-card_launch_post-button-skip"]
        XCTAssertTrue(approveButton.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(editButton.exists, app.debugDescription)
        XCTAssertTrue(skipButton.exists, app.debugDescription)

        let peerResolved = app.descendants(matching: .any)["action-card-resolved-card_changelog_brief"].firstMatch
        XCTAssertTrue(peerResolved.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Approve · Eric'")).firstMatch.exists
                || peerResolved.label.contains("Approve · Eric"),
            app.debugDescription
        )
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS '[Riptide action:'")).firstMatch.exists,
            "Raw action control tags must never appear in the transcript."
        )
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS '[Riptide sender:'")).firstMatch.exists,
            "Raw sender control tags must never appear in the transcript."
        )
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "01-action-card-multi-card-pending")

        // 2. Tap Edit to reveal the pre-filled inline native editor.
        editButton.tap()
        let editor = app.textViews["action-card-card_launch_post-editor"]
        let textFieldEditor = app.textFields["action-card-card_launch_post-editor"]
        let editorFound = editor.waitForExistence(timeout: 5) || textFieldEditor.waitForExistence(timeout: 2)
        XCTAssertTrue(editorFound, app.debugDescription)

        let activeEditor = editor.exists ? editor : textFieldEditor
        let prefilled = (activeEditor.value as? String) ?? ""
        XCTAssertTrue(prefilled.contains("2x zoom"), "Expected pre-filled editable_text in inline editor, got: \(prefilled)")

        let submitButton = app.buttons["action-card-card_launch_post-submit"]
        let cancelButton = app.buttons["action-card-card_launch_post-cancel"]
        XCTAssertTrue(submitButton.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(cancelButton.exists, app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "02-action-card-inline-edit")

        // 3. Submit the inline edit and confirm the card collapses into its resolved state.
        submitButton.tap()
        let resolvedLaunch = app.descendants(matching: .any)["action-card-resolved-card_launch_post"].firstMatch
        XCTAssertTrue(resolvedLaunch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(approveButton.waitForNonExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(editButton.waitForNonExistence(timeout: 6), app.debugDescription)

        // Wait briefly for the fixture agent confirmation turn to land cleanly.
        let confirmation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Saved'")).firstMatch
        _ = confirmation.waitForExistence(timeout: 6)
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS '[Riptide action:'")).firstMatch.exists,
            "Raw action control tags must never appear after submission."
        )
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, as: "03-action-card-resolved")
    }

    @MainActor
    func testInterruptedActionCardRecoversNativeCardAndResolvesCleanly() throws {
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_ACTION_CARD_RECOVERY"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_LOCAL_SENDER"] = "Skye"
        app.launch()

        app.openAgentMainChat("sable-socials")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8), app.debugDescription)

        let approveButton = app.buttons["action-card-card_invoice_006-button-approve_send"]
        let editButton = app.buttons["action-card-card_invoice_006-button-edit_details"]
        let cancelButton = app.buttons["action-card-card_invoice_006-button-cancel"]
        XCTAssertTrue(approveButton.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(editButton.exists, app.debugDescription)
        XCTAssertTrue(cancelButton.exists, app.debugDescription)

        // Confirm no raw broken action-card code block leaked into the transcript.
        XCTAssertFalse(
            app.buttons["copy-code"].exists,
            "Recovered action-card must render natively rather than falling back to a raw code block."
        )
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS '\"card_id\"'")).firstMatch.exists,
            "Raw action-card JSON must not appear in the transcript."
        )
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "04-action-card-recovered-pending")

        approveButton.tap()
        let resolvedCard = app.descendants(matching: .any)["action-card-resolved-card_invoice_006"].firstMatch
        XCTAssertTrue(resolvedCard.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(approveButton.waitForNonExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, as: "05-action-card-recovered-resolved")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let dir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"], !dir.isEmpty {
            let folder = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fileURL = folder.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL)
        }
    }
}
