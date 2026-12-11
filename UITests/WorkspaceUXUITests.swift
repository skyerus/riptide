import UIKit
import UniformTypeIdentifiers
import XCTest

final class WorkspaceUXUITests: XCTestCase {
    @MainActor
    func testSharedComposerPastesTextPhotoAndFile() {
        continueAfterFailure = false
        let app = freshApp()
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        editor.tap()
        func pasteFromEditMenu() {
            editor.press(forDuration: 0.65)
            let paste = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Paste")).firstMatch
            XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
            paste.tap()
        }

        UIPasteboard.general.string = "Please review"
        pasteFromEditMenu()
        let textPasted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Please review"),
                                                   object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [textPasted], timeout: 5), .completed, app.debugDescription)

        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        UIPasteboard.general.image = image
        pasteFromEditMenu()
        XCTAssertTrue(app.buttons["remove-attachment"].firstMatch.waitForExistence(timeout: 8))

        let document = NSItemProvider()
        document.suggestedName = "Fixture report.pdf"
        document.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { result in
            result(Data("%PDF-1.4 Riptide fixture".utf8), nil)
            return nil
        }
        UIPasteboard.general.setItemProviders([document], localOnly: true, expirationDate: nil)
        pasteFromEditMenu()
        let file = app.staticTexts["Fixture report.pdf"]
        XCTAssertTrue(file.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "remove-attachment").count, 2)
        XCTAssertEqual(editor.value as? String, "Please review")
        capture(app, as: "Image and PDF pasted into the shared Riptide composer")

        app.buttons["send-message"].tap()
        let sent = app.scrollViews["chat-transcript"].staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", "Attached: Fixture report.pdf")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["sent-photo-0"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["remove-attachment"].firstMatch.waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testSentPhotosScrollAboveMessageAndRemainAfterRelaunch() {
        continueAfterFailure = false
        let app = freshApp()
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        let text = "Please review these photos before approval"
        editor.typeText(text)
        pastePhotos([.systemTeal, .systemIndigo, .systemOrange, .systemPink], into: editor, in: app)
        XCTAssertEqual(app.buttons.matching(identifier: "remove-attachment").count, 4)

        app.buttons["send-message"].tap()
        let body = app.staticTexts[text]
        let first = app.buttons["sent-photo-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(body.exists)
        XCTAssertLessThan(first.frame.maxY, body.frame.minY)
        XCTAssertTrue(app.buttons["remove-attachment"].firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertNotEqual(editor.value as? String, text)
        XCTAssertTrue(app.staticTexts["Review sample context"].waitForExistence(timeout: 8))
        capture(app, as: "Riptide sent photos above the message and empty composer")
        let strip = app.scrollViews["sent-photos"]
        let fourth = app.buttons["sent-photo-3"]
        let lastPhoto = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        lastPhoto.press(forDuration: 0.05, thenDragTo: strip.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)))
        XCTAssertTrue(fourth.isHittable)
        fourth.tap()
        XCTAssertTrue(app.images["sent-photo-preview-image"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, as: "Riptide sent photo preview")
        app.buttons["Done"].tap()

        app.terminate()
        app.launch()
        if !app.buttons["sent-photo-0"].waitForExistence(timeout: 4) {
            openMainChat(in: app, agent: "hermes")
        }
        XCTAssertTrue(app.buttons["sent-photo-0"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts[text].exists)
    }

    @MainActor
    func testOpenClawPhotoAppearsAndOpensInTheTranscript() {
        continueAfterFailure = false
        let app = freshApp()
        openMainChat(in: app)
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        pastePhotos([.systemOrange], into: editor, in: app)
        app.buttons["send-message"].tap()
        let photo = app.buttons["sent-photo-0"]
        XCTAssertTrue(photo.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["remove-attachment"].firstMatch.waitForNonExistence(timeout: 5))
        photo.tap()
        XCTAssertTrue(app.images["sent-photo-preview-image"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor
    private func pastePhotos(_ colors: [UIColor], into editor: XCUIElement, in app: XCUIApplication) {
        let photos = colors.map { color in
            UIGraphicsImageRenderer(size: CGSize(width: 300, height: 210)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 300, height: 210))
                UIColor.white.withAlphaComponent(0.75).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 186, y: 26, width: 48, height: 48))
                UIColor.black.withAlphaComponent(0.25).setFill()
                let hills = UIBezierPath()
                hills.move(to: CGPoint(x: 0, y: 170))
                hills.addQuadCurve(to: CGPoint(x: 140, y: 145), controlPoint: CGPoint(x: 75, y: 75))
                hills.addQuadCurve(to: CGPoint(x: 300, y: 125), controlPoint: CGPoint(x: 210, y: 195))
                hills.addLine(to: CGPoint(x: 300, y: 210))
                hills.addLine(to: CGPoint(x: 0, y: 210))
                hills.close()
                hills.fill()
            }
        }
        UIPasteboard.general.images = photos
        editor.press(forDuration: 0.65)
        let paste = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Paste")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
        paste.tap()
        let attached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.buttons.matching(identifier: "remove-attachment").count == photos.count
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [attached], timeout: 8), .completed, app.debugDescription)
    }

    @MainActor
    func testHermesComposerOffersNativeAttachmentPickers() {
        let app = freshApp()
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Can you review this?")
        let add = app.buttons["add-attachments"]
        add.tap()
        XCTAssertTrue(app.buttons["Camera"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Photos"].exists)
        XCTAssertTrue(app.buttons["Files"].exists)
        captureMenu(as: "Riptide attachment menu")

        app.buttons["Files"].tap()
        let browse = app.buttons["Browse"]
        let recents = app.buttons["Recents"]
        XCTAssertTrue(browse.waitForExistence(timeout: 5) || recents.exists)
        capture(app, as: "Riptide Files picker")
    }

    @MainActor
    func testHermesPhotoAttachmentCanBeRemovedAndSentWithoutText() throws {
        guard ProcessInfo.processInfo.environment["RIPTIDE_ATTACHMENT_PHOTO_SEEDED"] == "1" else {
            throw XCTSkip("Seed one photo with simctl addmedia and set RIPTIDE_ATTACHMENT_PHOTO_SEEDED.")
        }
        continueAfterFailure = false
        let app = freshApp()
        openMainChat(in: app, agent: "hermes")
        let add = app.buttons["add-attachments"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))

        func selectPhoto() {
            add.tap()
            app.buttons["Photos"].tap()
            let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", "Photo,")).firstMatch
            XCTAssertTrue(photo.waitForExistence(timeout: 8), app.debugDescription)
            photo.tap()
            let done = app.navigationBars["Photos"].buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 4), app.debugDescription)
            XCTAssertTrue(done.isEnabled, app.debugDescription)
            done.tap()
            XCTAssertTrue(app.buttons["remove-attachment"].waitForExistence(timeout: 10), app.debugDescription)
        }

        selectPhoto()
        capture(app, as: "Riptide photo attachment ready to send")
        XCTAssertTrue(app.buttons["send-message"].isEnabled)
        app.buttons["remove-attachment"].tap()
        XCTAssertFalse(app.buttons["send-message"].isEnabled)
        selectPhoto()
        app.buttons["send-message"].tap()
        XCTAssertTrue(app.buttons["sent-photo-0"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["remove-attachment"].waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testHermesComposerChangesFastMode() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(in: app, agent: "hermes")
        let fast = app.buttons["fast-mode"]
        XCTAssertTrue(fast.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["context-usage"].exists)
        XCTAssertTrue(app.buttons["model-options"].exists)
        XCTAssertEqual(fast.value as? String, "Off")
        for value in ["On", "Off"] {
            fast.tap()
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: fast)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
            if value == "On" { capture(app, as: "Hermes Fast mode on") }
        }
    }

    @MainActor
    func testHermesDictationCancelAndStopPreserveAnEditableDraft() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Please review this.")
        let dictate = app.buttons["dictation-start"]
        dictate.tap()
        let stop = app.buttons["dictation-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["dictation-send"].isEnabled)
        capture(app, as: "Dictation with Stop and Send")
        app.buttons["dictation-cancel"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "Please review this.")

        dictate.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, "Please review this. Add a quick summary of the open items.")
        XCTAssertTrue(app.buttons["send-message"].isEnabled)
        XCTAssertFalse(app.staticTexts["Please review this. Add a quick summary of the open items."].exists)
        capture(app, as: "Dictation in editable draft")
        editor.tap()
        editor.typeText(" Edited.")
        XCTAssertTrue((editor.value as? String)?.contains("Edited.") == true)
    }

    @MainActor
    func testHermesSendsDictationInOneTap() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Please review this.")
        app.buttons["dictation-start"].tap()

        let send = app.buttons["dictation-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()
        let transcript = app.scrollViews["chat-transcript"]
        let message = transcript.staticTexts["Please review this. Add a quick summary of the open items."]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertFalse((editor.value as? String)?.contains("Please review this.") ?? false)
        XCTAssertEqual(transcript.staticTexts.matching(identifier: message.label).count, 1)
        capture(app, as: "Dictation sent directly")
    }

    @MainActor
    func testHermesDictationStillNeedsConfirmationAtTheRecordingLimit() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE"] = "1"
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE_LIMIT"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(in: app, agent: "hermes")
        let dictate = app.buttons["dictation-start"]
        XCTAssertTrue(dictate.waitForExistence(timeout: 8))
        dictate.tap()
        let status = app.descendants(matching: .any).matching(identifier: "dictation-status").firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Recording ready"),
                                              object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertFalse(editor.exists)
        app.buttons["dictation-stop"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, "Add a quick summary of the open items.")
    }

    @MainActor
    func testTheTranscriptFollowsNewLinesBeforeTheReplyFinishes() {
        let app = freshApp()
        openMainChat(in: app)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("streaming demo")
        capture(app, as: "Composer with send enabled")
        app.buttons["send-message"].tap()

        let transcript = app.scrollViews["chat-transcript"]
        let earlyUpdate = app.staticTexts["Update 8"]
        XCTAssertTrue(earlyUpdate.waitForExistence(timeout: 6))
        XCTAssertTrue(isVisible(earlyUpdate, in: transcript), "Autofollow did not move with the growing reply.")
        XCTAssertTrue(app.buttons["stop-reply"].exists, "The transcript did not follow until completion.")
        transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.43)).press(forDuration: 2)

        let final = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch
        XCTAssertTrue(final.waitForExistence(timeout: 9))
        XCTAssertTrue(isVisible(final, in: transcript), "Releasing a stationary touch did not catch up to the live edge.")
        XCTAssertFalse(app.buttons["jump-to-latest"].exists)
        capture(app, as: "Chat follows incoming text")
    }

    @MainActor
    func testHermesKeepsTheReadingPositionAndHidesLatestAtTheBottom() {
        continueAfterFailure = false
        let app = freshApp()
        openMainChat(in: app, agent: "hermes")
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("streaming demo")
        app.buttons["send-message"].tap()

        let latest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch
        let transcript = app.scrollViews["chat-transcript"]
        let jump = app.buttons["jump-to-latest"]
        XCTAssertTrue(latest.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(isVisible(latest, in: transcript))
        let initialY = latest.frame.midY

        let start = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.45))
        let end = start.withOffset(CGVector(dx: 0, dy: 48))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)

        XCTAssertTrue(jump.waitForExistence(timeout: 3), "A small scroll should pause following the latest reply.")
        let displacement = latest.frame.midY - initialY
        XCTAssertGreaterThan(displacement, 10, "The transcript snapped back to the bottom.")
        XCTAssertLessThan(displacement, 112, "The gesture should stay inside the old auto-follow range.")
        capture(app, as: "Chat stays in place after a short scroll")

        jump.tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        XCTAssertEqual(latest.frame.midY, initialY, accuracy: 2)
        capture(app, as: "Chat returns to the latest reply")

        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(jump.waitForExistence(timeout: 3))
        transcript.swipeUp(velocity: .slow)
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "Scrolling back to the bottom should resume following.")
        XCTAssertEqual(latest.frame.midY, initialY, accuracy: 2)
        capture(app, as: "Chat at the bottom after scrolling")
    }

    @MainActor
    func testReadingHistoryStaysInPlaceDuringAReplyAndReopensAtTheLatestMessage() {
        continueAfterFailure = false
        let app = freshApp()
        openMainChat(in: app)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("streaming demo")
        app.buttons["send-message"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let transcript = app.scrollViews["chat-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Update 4"].waitForExistence(timeout: 6))
        transcript.swipeDown()
        let jump = app.buttons["jump-to-latest"]
        XCTAssertTrue(jump.waitForExistence(timeout: 8))
        let latest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 10))
        XCTAssertTrue(jump.exists)
        XCTAssertFalse(isVisible(latest, in: transcript))
        transcript.swipeUp(velocity: .slow)
        XCTAssertTrue(jump.exists, "Leave the chat while reading its history.")
        app.buttons["BackButton"].tap()
        openMainChat(in: app)
        XCTAssertTrue(latest.waitForExistence(timeout: 8))
        XCTAssertTrue(isVisible(latest, in: transcript), "Reopening the chat should show the newest message.")
        XCTAssertFalse(jump.exists)
        capture(app, as: "Reopened chat at the latest message")
    }

    @MainActor
    func testBusySwitcherFindsAnUnopenedChatAcrossFourteenWorkspaces() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        app.launch()
        openMainChat(in: app)
        app.buttons["chat-actions"].tap()
        let switcher = app.buttons["workspace-search"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 8))
        switcher.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("Ops 12 incident 23")
        let matching = app.buttons["switch-chat-ops-12-ops-12-sample-23"]
        guard matching.waitForExistence(timeout: 10) else {
            XCTFail("The workspace switcher did not find a chat on an unopened workspace.")
            return
        }
        matching.tap()
        XCTAssertTrue(app.staticTexts["Fixture chat: Incident 23 review"].waitForExistence(timeout: 8))
        let title = app.chatHeading
        XCTAssertEqual(title.value as? String, "Ops 12")
        capture(app, as: "Found a chat across a busy workspace")
    }

    @MainActor
    func testTheAgentsGridReachesTheLastAgentAndListsItsChats() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)
        let grid = app.showAgentGrid()
        let last = grid.buttons["sidebar-agent-ops-12"]
        for _ in 0..<8 where !last.isHittable { grid.swipeUp() }
        XCTAssertTrue(last.isHittable)
        last.tap()
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))
        XCTAssertEqual(app.chatHeading.label, "Main Chat")
        XCTAssertEqual(app.chatHeading.value as? String, "Ops 12")
        app.openSideChats()
        let history = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sidebar-chat-ops-12-sample-")).firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Side chats"].exists)
        capture(app, as: "Agent side chats")
        app.buttons["close-chats"].tap()
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(grid.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["sidebar-agents"].isSelected)
    }

    @MainActor
    func testHomeInboxOpensTheSelectedChatAndUpdatesTheBadge() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        app.launchEnvironment["RIPTIDE_BUSY_INBOX"] = "1"
        app.launch()
        let inbox = app.buttons["sidebar-inbox"]
        let waiting = NSPredicate(format: "value == %@", "12 waiting")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: waiting, object: inbox)], timeout: 8), .completed)

        XCTAssertTrue(inbox.isSelected)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "inbox-approval-"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 8))
        let item = app.buttons[rows.firstMatch.identifier]
        let name = item.staticTexts.firstMatch.label
        item.tap()
        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 8))
        XCTAssertEqual(app.chatHeading.value as? String, name)
        deny.tap()
        XCTAssertTrue(app.staticTexts["I skipped the sample action. Nothing was run."].waitForExistence(timeout: 8))
        app.navigationBars.buttons["BackButton"].tap()
        let reduced = NSPredicate(format: "value == %@", "11 waiting")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reduced, object: inbox)], timeout: 8), .completed)
        XCTAssertFalse(item.exists)
        let lastOpened = app.buttons["inbox-last-opened-chat"]
        XCTAssertTrue(lastOpened.waitForExistence(timeout: 5))
        XCTAssertTrue(lastOpened.staticTexts["Main Chat"].exists)
        XCTAssertTrue(lastOpened.staticTexts[name].exists)
        XCTAssertTrue(rows.firstMatch.isHittable)
        capture(app, as: "Last opened main chat alongside pending approvals")
    }

    @MainActor
    func testBusyInboxFiltersAndOnlyResolvesTheChosenApproval() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_BUSY_WORKSPACE"] = "1"
        app.launchEnvironment["RIPTIDE_BUSY_INBOX"] = "1"
        app.launch()
        let inbox = app.buttons["sidebar-inbox"]
        let waiting = NSPredicate(format: "value == %@", "12 waiting")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: waiting, object: inbox)], timeout: 8), .completed)
        capture(app, as: "Workspaces with 12 waiting approvals")
        let search = app.textFields["inbox-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("Ops 8")
        let target = app.buttons["inbox-approval-ops-8"]
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(target.staticTexts["Ops 8"].exists)
        XCTAssertFalse(app.buttons["inbox-approval-ops-9"].exists)
        target.tap()
        let decline = app.buttons["approval-reject_once"]
        XCTAssertTrue(decline.waitForExistence(timeout: 8))
        decline.tap()
        XCTAssertTrue(app.staticTexts["I skipped the sample action. Nothing was run."].waitForExistence(timeout: 8))
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        XCTAssertEqual(search.value as? String, "Ops 8")
        XCTAssertFalse(app.buttons["inbox-last-opened-chat"].exists)
        search.tap()
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Ops 8".count) + "Ops 9")
        XCTAssertTrue(app.buttons["inbox-approval-ops-9"].waitForExistence(timeout: 8))
        XCTAssertFalse(target.exists)
        capture(app, as: "Busy Inbox keeps unrelated approvals")
    }

    @MainActor
    func testHermesTapSteersAndDictationCanQueue() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Show an approval")
        let send = app.buttons["send-message"]
        send.tap()
        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 8))
        let stop = app.buttons["stop-reply"]
        XCTAssertTrue(stop.exists)
        XCTAssertFalse(send.exists)
        capture(app, as: "Empty running composer shows Stop")
        editor.tap()
        editor.typeText("a")
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(stop.exists)
        editor.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(stop.exists)
        XCTAssertFalse(send.exists)
        editor.typeText("Focus on the draft")
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(stop.exists)
        capture(app, as: "Running composer with a draft shows Send")
        send.tap()
        let transcript = app.scrollViews["chat-transcript"]
        let steeringMessage = transcript.staticTexts["Focus on the draft"]
        XCTAssertTrue(steeringMessage.waitForExistence(timeout: 5))
        XCTAssertTrue(deny.exists)
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertFalse(send.exists)
        let receipts = transcript.staticTexts.matching(identifier: "message-receipt")
        XCTAssertTrue(isVisible(transcript.staticTexts["Show an approval"], in: transcript))
        XCTAssertEqual(receipts.count, 1)
        XCTAssertGreaterThanOrEqual(receipts.firstMatch.frame.minY, steeringMessage.frame.maxY)
        capture(app, as: "One Hermes receipt under the latest message")

        app.buttons["dictation-start"].tap()
        let dictationSend = app.buttons["dictation-send"]
        XCTAssertTrue(dictationSend.waitForExistence(timeout: 5))
        dictationSend.press(forDuration: 1)
        let queue = app.buttons["queue-follow-up"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        capture(app, as: "Hermes dictation queue option")
        queue.tap()
        let queued = app.buttons["queued-messages"]
        XCTAssertTrue(queued.waitForExistence(timeout: 8))
        let dictated = transcript.staticTexts["Add a quick summary of the open items."]
        XCTAssertFalse(dictated.exists)
        deny.tap()
        XCTAssertTrue(dictated.waitForExistence(timeout: 8))
        XCTAssertTrue(queued.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testHermesTimeoutKeepsTheDraftAndOffersContinue() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_TIMEOUT_ON_STEER"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_OBSERVED_TURN"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(in: app, agent: "hermes")

        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["approval-reject_once"].waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText("Check the existing integration")
        let send = app.buttons["send-message"]
        XCTAssertEqual(send.label, "Steer")
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let recovery = app.buttons["chat-continue-after-timeout"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Reply timed out"].exists)
        XCTAssertFalse(app.buttons["approval-reject_once"].exists)
        XCTAssertEqual(editor.value as? String, "Check the existing integration")
        capture(app, as: "Hermes timeout with the follow-up preserved")

        recovery.tap()
        let continuation = app.staticTexts.containing(NSPredicate(format:
            "label CONTAINS %@", "My follow-up was:\nCheck the existing integration")).firstMatch
        XCTAssertTrue(continuation.waitForExistence(timeout: 8))
        XCTAssertFalse(recovery.exists)
    }

    @MainActor
    func testHermesCanSteerAnAlreadyRunningReplyAndExplicitlyQueue() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_OBSERVED_TURN"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(in: app, agent: "hermes")

        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["stop-reply"].exists)
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        editor.tap()
        editor.typeText("Focus on the draft")
        let send = app.buttons["send-message"]
        XCTAssertEqual(send.label, "Steer")
        capture(app, as: "Steer an existing Hermes reply")
        send.tap()
        let transcript = app.scrollViews["chat-transcript"]
        XCTAssertTrue(transcript.staticTexts["Focus on the draft"].waitForExistence(timeout: 5))
        XCTAssertTrue(deny.exists)

        editor.tap()
        editor.typeText("Send a separate follow-up")
        send.press(forDuration: 1)
        let queue = app.buttons["queue-follow-up"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        capture(app, as: "Hold to queue a Hermes follow-up")
        queue.tap()
        let followUp = transcript.staticTexts["Send a separate follow-up"]
        XCTAssertTrue(app.buttons["queued-messages"].waitForExistence(timeout: 5))
        XCTAssertFalse(followUp.exists)
        deny.tap()
        XCTAssertTrue(followUp.waitForExistence(timeout: 8))
    }

    @MainActor
    func testAlwaysSteerSettingDisablesQueueAndSteersFollowUps() throws {
        let captureDir = ProcessInfo.processInfo.environment["RIPTIDE_ALWAYS_STEER_CAPTURE_DIR"]
        if let captureDir {
            try FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)
        }
        func saveCapture(_ name: String, app: XCUIApplication) {
            capture(app, as: name)
            if let captureDir {
                let path = (captureDir as NSString).appendingPathComponent(name)
                try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: path))
            }
        }

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DICTATION_FIXTURE"] = "1"
        continueAfterFailure = false
        app.terminate()
        app.launch()
        if !app.buttons["sidebar-settings"].waitForExistence(timeout: 4) {
            app.terminate()
            app.launch()
        }

        // 1. Open Settings tab and enable "Always steer".
        let settingsTab = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 8), app.debugDescription)
        settingsTab.tap()

        let toggle = app.switches["settings-always-steer"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "0")
        let switchControl = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        switchControl.tap()
        let turnedOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [turnedOn], timeout: 5), .completed, app.debugDescription)
        saveCapture("01-settings-always-steer-on.png", app: app)
        if app.buttons["settings-done"].waitForExistence(timeout: 2) {
            app.buttons["settings-done"].tap()
        }

        // 2. Open Hermes main chat and start an active reply.
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        editor.tap()
        editor.typeText("Show an approval")
        let send = app.buttons["send-message"]
        send.tap()
        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 8), app.debugDescription)

        // 3. Type a follow-up: Send button is Steer, and long-pressing Send steers directly without offering Queue.
        editor.tap()
        editor.typeText("Steer directly without queuing")
        XCTAssertTrue(send.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(send.label, "Steer")
        saveCapture("02-chat-composer-always-steer.png", app: app)
        send.press(forDuration: 1.0)
        XCTAssertFalse(app.buttons["queue-follow-up"].waitForExistence(timeout: 1.5))
        let transcript = app.scrollViews["chat-transcript"]
        let steeredMessage = transcript.staticTexts["Steer directly without queuing"]
        XCTAssertTrue(steeredMessage.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["queued-messages"].exists)
        XCTAssertFalse(app.buttons["floating-queued-badge"].exists)
        saveCapture("03-chat-steered-no-queue.png", app: app)

        // 4. Dictation send also steers directly and never offers Queue when Always steer is on.
        app.buttons["dictation-start"].tap()
        let dictationSend = app.buttons["dictation-send"]
        XCTAssertTrue(dictationSend.waitForExistence(timeout: 5), app.debugDescription)
        dictationSend.press(forDuration: 1.0)
        XCTAssertFalse(app.buttons["queue-follow-up"].waitForExistence(timeout: 1.5))
        let dictatedSteer = transcript.staticTexts["Add a quick summary of the open items."]
        XCTAssertTrue(dictatedSteer.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["queued-messages"].exists)
        XCTAssertFalse(app.buttons["floating-queued-badge"].exists)

        // 5. Turn Always steer back OFF and verify Queue option returns.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 8), app.debugDescription)
        settingsTab.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 8), app.debugDescription)
        let toggleOffControl = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        toggleOffControl.tap()
        let turnedOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [turnedOff], timeout: 5), .completed, app.debugDescription)
        if app.buttons["settings-done"].waitForExistence(timeout: 2) {
            app.buttons["settings-done"].tap()
        }

        openMainChat(in: app, agent: "hermes")
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        editor.tap()
        editor.typeText("Queued after turning off Always steer")
        send.press(forDuration: 1.0)
        let queueOption = app.buttons["queue-follow-up"]
        XCTAssertTrue(queueOption.waitForExistence(timeout: 5), app.debugDescription)
        queueOption.tap()
        let queuedBadge = app.buttons["Open queue, 1 message"]
        XCTAssertTrue(queuedBadge.waitForExistence(timeout: 5), app.debugDescription)
        deny.tap()
        XCTAssertTrue(transcript.staticTexts["Queued after turning off Always steer"].waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testSteerWithImageAttachmentWhileReplyIsRunning() throws {
        let captureDir = ProcessInfo.processInfo.environment["RIPTIDE_STEER_ATTACHMENT_CAPTURE_DIR"]
        if let captureDir {
            try FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)
        }
        func saveCapture(_ name: String, app: XCUIApplication) {
            capture(app, as: name)
            if let captureDir {
                let path = (captureDir as NSString).appendingPathComponent(name)
                try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: path))
            }
        }

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.terminate()
        app.launch()
        if !app.buttons["sidebar-settings"].waitForExistence(timeout: 4) {
            app.terminate()
            app.launch()
        }

        // 1. Enable "Always steer" so any remaining attachment-steering block would surface immediately.
        let settingsTab = app.buttons["sidebar-settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 8), app.debugDescription)
        settingsTab.tap()
        let toggle = app.switches["settings-always-steer"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 8), app.debugDescription)
        if toggle.value as? String == "0" {
            let switchControl = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
            switchControl.tap()
            let turnedOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
            XCTAssertEqual(XCTWaiter.wait(for: [turnedOn], timeout: 5), .completed, app.debugDescription)
        }
        if app.buttons["settings-done"].waitForExistence(timeout: 2) {
            app.buttons["settings-done"].tap()
        }

        // 2. Open Hermes main chat and trigger an active running reply.
        openMainChat(in: app, agent: "hermes")
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        editor.tap()
        editor.typeText("Show an approval")
        let send = app.buttons["send-message"]
        send.tap()
        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 8), app.debugDescription)

        // 3. Paste a photo while the reply is running (image-only follow-up, no caption text).
        pastePhotos([.systemTeal], into: editor, in: app)
        XCTAssertTrue(send.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(send.label, "Steer")
        XCTAssertFalse(app.staticTexts["chat-steering-status"].exists)
        saveCapture("01-composer-ready-to-steer-photo.png", app: app)

        // 4. Tap Steer: photo is sent immediately into the active reply and appears in the transcript.
        send.tap()
        let sentPhoto = app.buttons["sent-photo-0"]
        XCTAssertTrue(sentPhoto.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["remove-attachment"].firstMatch.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.staticTexts["chat-steering-status"].exists)
        XCTAssertFalse(app.buttons["queued-messages"].exists)
        saveCapture("02-steered-photo-in-transcript.png", app: app)

        // 5. Clean up: resolve the approval and turn Always steer back off.
        deny.tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 8), app.debugDescription)
        settingsTab.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 8), app.debugDescription)
        if toggle.value as? String == "1" {
            let switchControl = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
            switchControl.tap()
        }
        if app.buttons["settings-done"].waitForExistence(timeout: 2) {
            app.buttons["settings-done"].tap()
        }
    }

    @MainActor
    func testHermesReplaysLegacyCompactionAndShowsLiveStatus() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_CONTEXT_COMPACTION"] = "1"
        app.launch()
        openMainChat(in: app, agent: "hermes")
        let completed = app.staticTexts.matching(identifier: "context-compaction-completed")
        XCTAssertTrue(completed.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(completed.firstMatch.label, "Context compacted")
        let nextMessage = app.staticTexts["I finished reviewing the draft."]
        XCTAssertTrue(nextMessage.exists)
        XCTAssertLessThan(completed.firstMatch.frame.midY, nextMessage.frame.midY)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "[codex contextCompaction]")).firstMatch.exists)
        capture(app, as: "Hermes history with legacy context compaction")

        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        editor.tap()
        editor.typeText("Review the new draft")
        app.buttons["Send"].tap()
        let running = app.staticTexts["context-compaction-running"]
        XCTAssertTrue(running.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(running.label.hasPrefix("Compacting context · "))
        XCTAssertTrue(running.waitForNonExistence(timeout: 12))
        XCTAssertEqual(completed.element(boundBy: 1).label, "Context compacted · 7s")
    }

    @MainActor
    private func isVisible(_ item: XCUIElement, in transcript: XCUIElement) -> Bool {
        guard item.exists else { return false }
        let visible = transcript.frame
        return visible.minY <= item.frame.midY && item.frame.midY <= visible.maxY
    }

    @MainActor
    func testSwitchingAgentsFromTheGridKeepsTheDraft() {
        let app = freshApp()
        openMainChat(in: app)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("Keep this draft")

        XCTAssertFalse(app.scrollViews["agent-grid"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", "Inbox")).firstMatch.exists)
        XCTAssertFalse(app.scrollViews["main-chat-agents"].exists)
        app.navigationBars.buttons["BackButton"].tap()
        openMainChat(in: app, agent: "hermes")
        XCTAssertEqual(app.chatHeading.value as? String, "Hermes")
        XCTAssertNotEqual(composer.value as? String, "Keep this draft")

        XCTAssertEqual(app.chatHeading.label, "Main Chat")
        app.navigationBars.buttons["BackButton"].tap()
        openMainChat(in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        capture(app, as: "Chat without connector tabs, with retained draft")
    }

    @MainActor
    func testInboxResolvesLiveApprovalAcrossWorkspacesAndRemembersFollowUp() {
        let app = freshApp()
        openMainChat(in: app)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        app.buttons["chat-actions"].tap()
        app.buttons["follow-up-chat"].tap()
        composer.tap()
        composer.typeText("Show an approval")
        app.buttons["send-message"].tap()
        XCTAssertTrue(app.buttons["approval-reject_once"].waitForExistence(timeout: 8))

        app.navigationBars.buttons["BackButton"].tap()
        app.buttons["sidebar-inbox"].tap()
        let approval = app.buttons["inbox-approval-openclaw"]
        XCTAssertTrue(approval.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["inbox-followUp-openclaw"].exists)
        capture(app, as: "Cross-workspace approval Inbox")
        approval.tap()
        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 8))
        deny.tap()
        XCTAssertTrue(app.staticTexts["I skipped the sample action. Nothing was run."].waitForExistence(timeout: 8))
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(app.buttons["inbox-followUp-openclaw"].waitForExistence(timeout: 8))
        XCTAssertFalse(approval.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["inbox-followUp-openclaw"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testAwayModeIsDiscoverableFromInbox() {
        let app = freshApp()
        let settings = app.buttons["inbox-notifications"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.tap()
        XCTAssertTrue(app.staticTexts["Desktop presence"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Deliver alerts"].exists)
        capture(app, as: "Desktop-aware notification settings")
    }

    @MainActor
    private func freshApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        XCTAssertTrue(app.buttons["sidebar-agents"].waitForExistence(timeout: 8))
        return app
    }

    @MainActor
    private func openMainChat(in app: XCUIApplication, agent: String = "openclaw") {
        app.openAgentMainChat(agent)
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))
    }

    @MainActor
    private func captureMenu(as name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
