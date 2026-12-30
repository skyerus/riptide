import XCTest

final class AgentChatsUITests: XCTestCase {
    @MainActor
    func testHermesAssistantProgressDisappearsWhenTheReplyFinishes() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_ASSISTANT_PROGRESS"] = "1"
        app.launch()
        openMainChat(app, agent: "hermes")
        send("Check the workspace", in: app)

        let progress = app.staticTexts["Checking the saved settings."]
        XCTAssertTrue(progress.waitForExistence(timeout: 6))
        let timer = app.staticTexts["turn-working"]
        XCTAssertTrue(timer.exists)
        XCTAssertTrue(timer.label.hasPrefix("Working for "))
        XCTAssertLessThan(timer.frame.maxY, progress.frame.minY)
        capture(app, as: "Hermes working timer and commentary")
        let final = app.staticTexts["You can come back to this conversation whenever you need it."]
        XCTAssertTrue(final.waitForExistence(timeout: 15))
        XCTAssertTrue(progress.waitForNonExistence(timeout: 5))
        XCTAssertFalse(timer.exists)
        capture(app, as: "Hermes after progress disappears")
        app.navigationBars.buttons["BackButton"].tap()
        openMainChat(app, agent: "hermes")
        XCTAssertTrue(final.waitForExistence(timeout: 6))
        XCTAssertFalse(progress.exists)
    }

    @MainActor
    func testCreatesAndReopensSideChatFromHermesWorkspace() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()

        openMainChat(app, agent: "hermes")
        app.openSideChats()
        let newChat = app.buttons["new-chat"]
        newChat.tap()
        XCTAssertTrue(app.staticTexts["empty-chat"].waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Untitled chat")
        capture(app, as: "New Hermes side chat")

        send("Launch checklist", in: app)
        XCTAssertTrue(app.staticTexts["Saved separately"].waitForExistence(timeout: 8))
        app.returnToMainChat()
        XCTAssertTrue(title(app).waitForExistence(timeout: 8))
        XCTAssertFalse(app.scrollViews["main-chat-agents"].exists)
        let sideChats = app.buttons["open-side-chats"]
        XCTAssertFalse(sideChats.exists)
        capture(app, as: "riptide-main-chat")
        app.chatActions.tap()
        XCTAssertTrue(sideChats.waitForExistence(timeout: 8))
        capture(app, as: "riptide-chat-actions-menu")
        sideChats.tap()
        let sideChat = app.scrollViews["chat-picker-list"].buttons["Launch checklist"]
        XCTAssertTrue(sideChat.waitForExistence(timeout: 5))
        XCTAssertTrue(newChat.isHittable)
        capture(app, as: "riptide-side-chats-drawer")
        sideChat.tap()
        XCTAssertTrue(app.staticTexts["Saved separately"].waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Launch checklist")
        capture(app, as: "riptide-side-chat-return")
    }

    @MainActor
    func testColdMainChatShowsSkeletonUntilHistoryArrives() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()
        openMainChat(app)
        let history = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "This is your main chat.")).firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        app.terminate()

        app.launchEnvironment["RIPTIDE_DELAYED_CHAT_HISTORY"] = "1"
        app.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        app.launch()
        let chat = app.buttons["inbox-last-opened-chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        chat.tap()

        let skeleton = app.descendants(matching: .any).matching(identifier: "chat-history-skeleton").firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 5))
        XCTAssertFalse(history.exists)
        XCTAssertFalse(app.staticTexts["Opening chat…"].exists)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(composer.exists)
        composer.tap()
        XCTAssertFalse(keyboard.exists)
        capture(app, as: "Main Chat loading skeleton")

        XCTAssertTrue(history.waitForExistence(timeout: 18))
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 2))
        capture(app, as: "Main Chat history loaded")
        composer.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    }

    @MainActor
    func testOpeningASavedSideChatKeepsTheComposerInPlace() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app, agent: "hermes")
        app.openSideChats()
        app.buttons["new-chat"].tap()
        XCTAssertTrue(app.staticTexts["empty-chat"].waitForExistence(timeout: 5))
        send("Release timing", in: app)
        let reply = app.staticTexts["Saved separately"]
        XCTAssertTrue(reply.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        app.terminate()

        app.launchEnvironment["RIPTIDE_DELAYED_CHAT_CATALOG"] = "1"
        app.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        app.launch()
        let lastChat = app.buttons["inbox-last-opened-chat"]
        XCTAssertTrue(lastChat.waitForExistence(timeout: 5))
        lastChat.tap()

        let skeleton = app.descendants(matching: .any).matching(identifier: "chat-history-skeleton").firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 3))
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.exists, "The composer should be in place while the chat is being found.")
        XCTAssertEqual(title(app).label, "Release timing")
        let loadingFrame = composer.frame
        capture(app, as: "Saved side chat loading")

        XCTAssertTrue(reply.waitForExistence(timeout: 8))
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 2))
        XCTAssertEqual(title(app).label, "Release timing")
        XCTAssertEqual(composer.frame.minY, loadingFrame.minY, accuracy: 1)
        XCTAssertGreaterThan(app.scrollViews["chat-transcript"].frame.intersection(reply.frame).height, 0)
        XCTAssertFalse(app.buttons["jump-to-latest"].exists)
        capture(app, as: "Saved side chat opened at latest")
    }

    @MainActor
    func testPairingCardsShowProgressRetryAndKeepDecisionsInTheChat() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_PAIRING_FIXTURE"] = "1"
        continueAfterFailure = false
        app.launch()
        openMainChat(app, agent: "hermes")
        send("Connect both accountants.", in: app)

        let connect = app.buttons["connect-hermes-agent"]
        XCTAssertTrue(connect.waitForExistence(timeout: 8))
        XCTAssertTrue(connect.isHittable)
        XCTAssertEqual(connect.label, "Connect agent")
        let pairingTitle = app.descendants(matching: .any).matching(identifier: "agent-pairing-title").firstMatch
        XCTAssertTrue(pairingTitle.label.contains("Northstar Studio Accountant"))
        XCTAssertFalse(app.buttons["live-turn-activity"].exists)
        capture(app, as: "Agent pairing invitation")
        let actionWidth = connect.frame.width
        connect.tap()

        let connecting = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Connecting…"), object: connect)
        XCTAssertEqual(XCTWaiter.wait(for: [connecting], timeout: 2), .completed)
        XCTAssertFalse(connect.isEnabled)
        XCTAssertEqual(connect.frame.width, actionWidth, accuracy: 1)
        capture(app, as: "Agent pairing in progress")

        let error = app.descendants(matching: .any).matching(identifier: "agent-pairing-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 6))
        XCTAssertEqual(connect.label, "Try again")
        XCTAssertEqual(connect.frame.width, actionWidth, accuracy: 1)
        capture(app, as: "Agent pairing can retry")
        connect.tap()

        let connected = app.descendants(matching: .any).matching(identifier: "connected-agent-receipt").firstMatch
        XCTAssertTrue(connected.waitForExistence(timeout: 6))
        XCTAssertTrue(connected.label.contains("Northstar Studio Accountant"))
        let skip = app.buttons["skip-agent-pairing"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        XCTAssertTrue(pairingTitle.label.contains("Brackenfield Trading Accountant"))
        XCTAssertFalse(app.buttons["live-turn-activity"].exists)
        capture(app, as: "Next invitation and connected agent")
        skip.tap()

        let skipped = app.descendants(matching: .any).matching(identifier: "skipped-agent-receipt").firstMatch
        XCTAssertTrue(skipped.waitForExistence(timeout: 5))
        XCTAssertTrue(skipped.label.contains("Brackenfield Trading Accountant"))
        XCTAssertTrue(connected.exists)
        XCTAssertFalse(connect.exists)
        capture(app, as: "Pairing decisions in the transcript")
    }

    @MainActor
    func testChatTimestampSwipeReturnsMessagesToTheirOriginalPositions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app, agent: "hermes")
        send("What is on the agenda?", in: app)

        let prompt = app.staticTexts["What is on the agenda?"]
        let reply = app.staticTexts["You can come back to this conversation whenever you need it."]
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertTrue(prompt.isHittable)
        let originalPrompt = prompt.frame
        let originalReply = reply.frame
        capture(app, as: "Timestamps hidden")

        // Swipe left (with slight vertical drift) to reveal timestamps and hold so scroll-lock and spring-back are exercised.
        let start = prompt.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        let end = start.withOffset(CGVector(dx: -140, dy: -16))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 2)

        let restored = NSPredicate { _, _ in
            abs(prompt.frame.minX - originalPrompt.minX) <= 1 &&
                abs(prompt.frame.minY - originalPrompt.minY) <= 1 &&
                abs(prompt.frame.height - originalPrompt.height) <= 1 &&
                abs(reply.frame.minX - originalReply.minX) <= 1 &&
                abs(reply.frame.minY - originalReply.minY) <= 1 &&
                abs(reply.frame.height - originalReply.height) <= 1
        }
        wait(for: [XCTNSPredicateExpectation(predicate: restored, object: nil)], timeout: 3)
        XCTAssertFalse(app.buttons["jump-to-latest"].exists)
        capture(app, as: "Timestamps hidden after release")
    }

    @MainActor
    func testChatTablesWrapCellsAndScrollWhenColumnsDoNotFit() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()
        openMainChat(app, agent: "hermes")
        send("Tables demo", in: app)

        XCTAssertTrue(app.staticTexts["Table comparison complete."].waitForExistence(timeout: 10))
        let tables = app.scrollViews.matching(identifier: "markdown-table")
        XCTAssertEqual(tables.count, 2)
        let comparison = tables.element(boundBy: 0)
        let option = comparison.staticTexts["Local app"]
        let setup = comparison.staticTexts["Follow the setup guide to connect your workspace."]
        let access = comparison.staticTexts["Each teammate signs in and approves access."]
        capture(app, as: "Chat table fits the screen with wrapped text")
        XCTAssertTrue(option.isHittable)
        XCTAssertTrue(setup.isHittable)
        XCTAssertTrue(access.isHittable)
        XCTAssertLessThanOrEqual(access.frame.maxX, comparison.frame.maxX)
        XCTAssertGreaterThan(setup.frame.height, comparison.staticTexts["Setup"].frame.height + 10)
        let lastAccess = comparison.staticTexts["Teammates open the link in their browser."]
        XCTAssertLessThanOrEqual(lastAccess.frame.maxY, comparison.frame.maxY + 1)

        let details = tables.element(boundBy: 1)
        let owner = details.staticTexts["Workspace admin"]
        let followUp = details.staticTexts["Check access after setup."]
        XCTAssertTrue(owner.isHittable)
        XCTAssertGreaterThan(followUp.frame.minX, details.frame.maxX)
        details.swipeLeft(velocity: .slow)
        capture(app, as: "Wide chat table scrolled to the final column")
        XCTAssertTrue(followUp.isHittable)
        XCTAssertGreaterThanOrEqual(followUp.frame.minX, details.frame.minX)
        XCTAssertLessThanOrEqual(followUp.frame.maxX, details.frame.maxX + 1)
        XCTAssertLessThanOrEqual(followUp.frame.maxY, details.frame.maxY + 1)
    }

    @MainActor
    func testReplyGroupsInlineCitationsAndListsAllSources() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()
        openMainChat(app)
        send("Gmail OAuth sources demo", in: app)

        let sources = app.buttons["chat-sources"]
        XCTAssertTrue(sources.waitForExistence(timeout: 12))
        let citation = app.links["riptide-citation://sources/2,3"]
        XCTAssertTrue(citation.exists)
        let reply = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "One OAuth client")).firstMatch
        XCTAssertTrue(reply.exists)
        XCTAssertGreaterThan(citation.frame.minX, reply.frame.minX + 8, "The citation should stay with the claim.")
        capture(app, as: "Inline web citations and Sources")

        citation.tap()
        let consent = app.buttons.matching(identifier: "chat-source")
            .matching(NSPredicate(format: "label CONTAINS %@", "Consent screen setup")).firstMatch
        XCTAssertTrue(consent.waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons.matching(identifier: "chat-source").count, 2)
        app.buttons["Done"].tap()

        sources.tap()
        XCTAssertTrue(consent.waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons.matching(identifier: "chat-source").count, 3)
        let gmail = app.buttons.matching(identifier: "chat-source")
            .matching(NSPredicate(format: "label CONTAINS %@", "Gmail API overview")).firstMatch
        XCTAssertTrue(gmail.isHittable)
        capture(app, as: "Web sources sheet")
    }

    @MainActor
    func testRichReplyRendersDiagramCodeAndDiff() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app)
        send("formatting demo", in: app)
        let trailing = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Formatting demo complete.")).firstMatch
        XCTAssertTrue(trailing.waitForExistence(timeout: 12))
        XCTAssertTrue(trailing.label.contains("Read the example guide or visit https://example.org."))
        let diff = app.descendants(matching: .any).matching(identifier: "markdown-diff").firstMatch
        XCTAssertTrue(diff.exists)
        XCTAssertTrue(app.staticTexts["+ watch(turn)"].exists)
        XCTAssertTrue(app.staticTexts["swift"].exists)
        capture(app, as: "Inline code and diff")

        let diagram = app.buttons["diagram-source"]
        for _ in 0..<3 where !diagram.isHittable { app.swipeDown() }
        XCTAssertTrue(diagram.waitForExistence(timeout: 10))
        XCTAssertEqual(diagram.label, "Source")
        XCTAssertTrue(app.webViews.firstMatch.exists)
        capture(app, as: "Rendered Mermaid diagram")
        diagram.tap()
        XCTAssertEqual(diagram.label, "Preview")
        XCTAssertTrue(app.staticTexts["mermaid"].exists)
        let copy = app.buttons["copy-code"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        XCTAssertEqual(copy.label, "Copied")
    }

    @MainActor
    func testMultiParagraphBlockQuoteCanBeSelectedAsOneBlock() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()
        openMainChat(app)
        send("blockquote demo", in: app)

        let quote = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "I rent a spare room", "I am also listed as a director")
        ).firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(quote.label.contains("My latest monthly net pay"))
        capture(app, as: "Multi-paragraph blockquote")

        // Start native iOS text selection at the start of paragraph 1 and drag the trailing handle across all 3 paragraphs.
        let startWord = quote.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.04))
        startWord.press(forDuration: 0.8)

        let copyItem = app.menuItems["Copy"]
        XCTAssertTrue(copyItem.waitForExistence(timeout: 3), "Expected native text selection menu")

        if app.menuItems["Look Up"].exists {
            // iOS 27+ range selection: drag the trailing selection handle from paragraph 1 down to the end of paragraph 3.
            let trailingHandle = quote.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.095))
            let endOfQuote = quote.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 1.04))
            trailingHandle.press(forDuration: 0.15, thenDragTo: endOfQuote, withVelocity: .slow, thenHoldForDuration: 0.2)
            XCTAssertTrue(copyItem.waitForExistence(timeout: 3))
        }
        capture(app, as: "Full multi-paragraph blockquote selected")

        copyItem.tap()

        // Paste into the composer to verify all three paragraphs and paragraph breaks copied cleanly.
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).press(forDuration: 0.6)
        let pasteItem = app.menuItems["Paste"]
        let pasteButton = app.buttons["Paste"]
        if pasteItem.waitForExistence(timeout: 3) {
            pasteItem.tap()
        } else if pasteButton.waitForExistence(timeout: 3) {
            pasteButton.tap()
        }
        let copied = (composer.value as? String) ?? UIPasteboard.general.string ?? ""
        XCTAssertTrue(copied.contains("I rent a spare room"), "Copied text missing paragraph 1: \(copied)")
        XCTAssertTrue(copied.contains("My latest monthly net pay"), "Copied text missing paragraph 2: \(copied)")
        XCTAssertTrue(copied.contains("I am also listed as a director"), "Copied text missing paragraph 3: \(copied)")
        XCTAssertTrue(copied.contains("\n\n"), "Copied text should preserve paragraph breaks: \(copied)")
    }

    @MainActor
    func testAssistantCitationSelectionCommentSendAndJumpToSource() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()
        openMainChat(app)
        send("blockquote demo", in: app)

        let quote = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "I rent a spare room", "I am also listed as a director")
        ).firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))

        // Long-press on paragraph 1 to select a word, extend across the phrase, and tap native "Cite".
        let startWord = quote.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.06))
        startWord.press(forDuration: 0.8)

        let citeItem = app.menuItems["Cite"]
        XCTAssertTrue(citeItem.waitForExistence(timeout: 4), "Expected native Cite action in text selection edit menu")

        if app.menuItems["Look Up"].exists {
            let trailingHandle = quote.coordinate(withNormalizedOffset: CGVector(dx: 0.34, dy: 0.08))
            let endPhrase = quote.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.08))
            trailingHandle.press(forDuration: 0.15, thenDragTo: endPhrase, withVelocity: .slow, thenHoldForDuration: 0.2)
            XCTAssertTrue(citeItem.waitForExistence(timeout: 3))
        }
        capture(app, as: "cite-01-selection-menu")
        citeItem.tap()

        // Composer should receive the inline citation chip and become focused.
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        let sendButton = app.buttons["send-message"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5))
        XCTAssertTrue(sendButton.isEnabled, "Expected composer with citation chip to be submittable")
        capture(app, as: "cite-02-composer-chip")

        // Tap the inline citation chip inside the composer to open the Quote sheet.
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        let quoteText = app.staticTexts["citation-quote-text"]
        XCTAssertTrue(quoteText.waitForExistence(timeout: 5), "Expected Quote sheet after tapping composer citation chip")
        let commentInput = app.textFields["citation-comment-input"].exists
            ? app.textFields["citation-comment-input"]
            : app.textViews["citation-comment-input"]
        XCTAssertTrue(commentInput.waitForExistence(timeout: 4), "Expected comment input inside Quote sheet")
        commentInput.tap()
        commentInput.typeText("Clarify the tax threshold here")
        capture(app, as: "cite-03-quote-sheet-edit")

        app.buttons["citation-sheet-done"].tap()
        XCTAssertTrue(quoteText.waitForNonExistence(timeout: 4))

        // Tap trailing empty space after the citation chip to focus composer, add follow-up prose, and send.
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        composer.typeText("Can you check this?")
        capture(app, as: "cite-04-composer-with-comment")
        sendButton.tap()

        // Verify the sent user message renders an interactive citation chip.
        let sentChip = app.buttons["assistant-citation-chip"].firstMatch
        XCTAssertTrue(sentChip.waitForExistence(timeout: 8), "Expected citation chip in sent user message")
        XCTAssertTrue(sentChip.label.contains("Clarify the tax threshold here"), "Chip label should show comment: \(sentChip.label)")
        capture(app, as: "cite-05-sent-message-chip")

        // Open the sent citation chip in read-only mode and jump back to the source message.
        sentChip.tap()
        XCTAssertTrue(app.staticTexts["citation-comment-display"].waitForExistence(timeout: 5))
        let goToMessage = app.buttons["citation-go-to-message"]
        XCTAssertTrue(goToMessage.waitForExistence(timeout: 4))
        capture(app, as: "cite-06-sent-quote-sheet")
        goToMessage.tap()
        XCTAssertTrue(goToMessage.waitForNonExistence(timeout: 4))
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "cite-07-jumped-highlight")
    }

    @MainActor
    func testAgentOpensMainAndCanReopenSavedChatAfterRelaunch() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        capture(app, as: "Agent roster")

        openMainChat(app)
        XCTAssertEqual(title(app).label, "Main Chat")
        let history = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "This is your main chat.")).firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        let lastOpened = app.buttons["inbox-last-opened-chat"]
        XCTAssertTrue(lastOpened.waitForExistence(timeout: 5))
        XCTAssertTrue(lastOpened.staticTexts["Main Chat"].exists)
        lastOpened.tap()
        XCTAssertTrue(history.waitForExistence(timeout: 5))

        app.openSideChats()
        app.buttons["new-chat"].tap()
        XCTAssertTrue(app.staticTexts["empty-chat"].waitForExistence(timeout: 5))

        send("Project overview", in: app)
        XCTAssertTrue(app.staticTexts["Other chats"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Saved separately"].exists)
        app.terminate()
        app.launch()

        XCTAssertTrue(lastOpened.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)
        XCTAssertTrue(app.staticTexts["You’re caught up"].isHittable)
        XCTAssertTrue(lastOpened.staticTexts["Project overview"].exists)
        XCTAssertTrue(lastOpened.staticTexts["OpenClaw"].exists)
        capture(app, as: "Last opened side chat alongside the Inbox")
        lastOpened.tap()
        XCTAssertTrue(app.staticTexts["Saved separately"].waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Project overview")
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)

        openMainChat(app)
        XCTAssertEqual(title(app).label, "Main Chat")
        app.openSideChats()
        let saved = app.buttons["Project overview"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        saved.tap()
        XCTAssertTrue(app.staticTexts["Saved separately"].waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Project overview")
        capture(app, as: "Reopened chat")
        app.returnToMainChat()
        XCTAssertEqual(title(app).label, "Main Chat")
    }

    @MainActor
    func testSideChatsDrawerSearchesAndReturnsToTheMainChat() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        continueAfterFailure = false
        app.launch()
        openMainChat(app)

        let heading = title(app)
        let close = app.buttons["close-chats"]
        let newChat = app.buttons["new-chat"]
        app.openSideChats()
        XCTAssertTrue(app.staticTexts["No side chats yet."].waitForExistence(timeout: 5))
        newChat.tap()
        XCTAssertTrue(app.staticTexts["empty-chat"].waitForExistence(timeout: 5))
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))

        let chatTitle = "Release checklist"
        send(chatTitle, in: app)
        let sideHeading = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", chatTitle), object: heading)
        XCTAssertEqual(XCTWaiter.wait(for: [sideHeading], timeout: 8), .completed)
        app.chatActions.tap()
        XCTAssertTrue(app.buttons["follow-up-chat"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["open-side-chats"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        app.returnToMainChat()
        XCTAssertEqual(heading.label, "Main Chat")

        app.openSideChats()
        let side = app.scrollViews["chat-picker-list"].buttons[chatTitle]
        XCTAssertTrue(side.waitForExistence(timeout: 5))
        let search = app.textFields["chat-picker-search"]
        XCTAssertTrue(search.isHittable)
        XCTAssertTrue(newChat.isHittable)
        XCTAssertLessThan(newChat.frame.maxY, side.frame.minY)

        search.tap()
        search.typeText("release")
        XCTAssertTrue(side.isHittable)
        capture(app, as: "Chats search")
        search.typeText(" zz")
        let noMatches = app.descendants(matching: .any).matching(identifier: "chat-picker-no-results").firstMatch
        XCTAssertTrue(noMatches.waitForExistence(timeout: 5))
        XCTAssertFalse(side.exists)

        app.buttons["Clear chat search"].tap()
        XCTAssertTrue(side.waitForExistence(timeout: 5))
        side.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertEqual(heading.label, chatTitle)

        app.returnToMainChat()
        app.openSideChats()
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertEqual(heading.label, "Main Chat")
    }

    @MainActor
    func testDemoApprovalCanBeDenied() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app)
        send("Show an approval", in: app)
        let deny = app.buttons["approval-reject_once"]
        XCTAssertTrue(deny.waitForExistence(timeout: 5))
        let receipt = app.staticTexts["message-receipt"]
        let tool = app.descendants(matching: .any).matching(identifier: "chat-tool-call").firstMatch
        let activity = app.buttons["live-turn-activity"]
        let timer = app.staticTexts["turn-working"]
        XCTAssertEqual(receipt.label, "Seen")
        let firstReading = timer.label
        let elapsedFormat = "Working for [0-9]+s"
        XCTAssertTrue(NSPredicate(format: "SELF MATCHES %@", elapsedFormat).evaluate(with: firstReading))
        let tick = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label MATCHES %@ AND label != %@", elapsedFormat, firstReading),
            object: timer
        )
        XCTAssertEqual(XCTWaiter.wait(for: [tick], timeout: 4), .completed)
        XCTAssertEqual(activity.label, "Review context")
        XCTAssertTrue(app.buttons["stop-reply"].exists)
        XCTAssertFalse(tool.exists)
        activity.tap()
        XCTAssertTrue(tool.waitForExistence(timeout: 5))
        capture(app, as: "OpenClaw working timer")
        deny.tap()
        XCTAssertTrue(app.staticTexts["I skipped the sample action. Nothing was run."].waitForExistence(timeout: 5))
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
        XCTAssertFalse(timer.exists)
        XCTAssertTrue(tool.waitForNonExistence(timeout: 5))
        XCTAssertEqual(receipt.label, "Seen")
        app.buttons["chat-actions"].tap()
        app.buttons["Show Tool Calls"].tap()
        XCTAssertTrue(tool.waitForExistence(timeout: 5))
        app.buttons["chat-actions"].tap()
        app.buttons["Hide Tool Calls"].tap()
        XCTAssertTrue(tool.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testRosterAndComposerControls() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()

        let openClaw = app.buttons["sidebar-agent-openclaw"]
        let hermes = app.buttons["sidebar-agent-hermes"]
        XCTAssertEqual(app.buttons["sidebar-inbox"].value as? String, "All caught up")
        XCTAssertTrue(app.buttons["sidebar-inbox"].isSelected)
        XCTAssertFalse(app.buttons["inbox-last-opened-chat"].exists)
        XCTAssertFalse(app.buttons["workspace-switcher"].exists)
        app.showAgentGrid()
        XCTAssertTrue(openClaw.waitForExistence(timeout: 5))
        XCTAssertTrue(hermes.exists)
        XCTAssertEqual(openClaw.frame.minX, hermes.frame.minX, accuracy: 1)
        capture(app, as: "Workspaces without waiting items")

        app.buttons["edit-roster"].tap()
        app.buttons["pair-remote"].tap()
        XCTAssertTrue(app.navigationBars["Pair remote"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        let unpin = app.buttons["unpin-hermes"]
        XCTAssertTrue(unpin.waitForExistence(timeout: 5))
        unpin.tap()
        XCTAssertTrue(app.buttons["pin-hermes"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertLessThan(openClaw.frame.minY, hermes.frame.minY)
        app.terminate()
        app.launch()
        app.showAgentGrid()

        XCTAssertTrue(openClaw.waitForExistence(timeout: 5))
        XCTAssertLessThan(openClaw.frame.minY, hermes.frame.minY)
        openMainChat(app)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        composer.tap()
        composer.typeText("Keep this draft")
        let modelOptions = app.buttons["model-options"]
        XCTAssertTrue(modelOptions.waitForExistence(timeout: 5))
        modelOptions.tap()
        let quickPicker = app.buttons["advanced-model-controls"]
        XCTAssertTrue(quickPicker.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "The quick picker should stay above the keyboard.")
        let effort = app.descendants(matching: .any).matching(identifier: "intelligence-steps").firstMatch
        XCTAssertTrue(effort.exists)
        XCTAssertEqual(effort.value as? String, "Medium")
        effort.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.5)).tap()
        let activeEffort = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "High"), object: effort)
        XCTAssertEqual(XCTWaiter.wait(for: [activeEffort], timeout: 5), .completed)
        capture(app, as: "Quick intelligence selector")

        quickPicker.tap()
        let modelRow = app.buttons["config-picker-model"]
        XCTAssertTrue(modelRow.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["config-picker-effort"].exists)
        capture(app, as: "Advanced model settings")
        modelRow.tap()
        let mini = app.buttons["config-model-atlas-mini"]
        XCTAssertTrue(mini.waitForExistence(timeout: 5))
        mini.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(quickPicker.waitForNonExistence(timeout: 5))
        XCTAssertEqual(modelOptions.value as? String, "Atlas Mini, Medium")
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        capture(app, as: "Composer")

        app.buttons["context-usage"].tap()
        let values = app.staticTexts["context-values"]
        XCTAssertTrue(values.waitForExistence(timeout: 5))
        XCTAssertTrue(values.label.contains(64_000.formatted()))
    }

    @MainActor
    private func openMainChat(_ app: XCUIApplication, agent: String = "openclaw") {
        app.openAgentMainChat(agent)
        XCTAssertTrue(title(app).waitForExistence(timeout: 5))
        XCTAssertEqual(title(app).label, "Main Chat")
    }

    @MainActor
    func testHermesIntelligenceReachesBothEndsAndDismissesWithoutLosingTheDraft() {
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app, agent: "hermes")
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        let controls = app.buttons["model-options"]
        XCTAssertTrue(controls.waitForExistence(timeout: 5))
        XCTAssertEqual(controls.value as? String, "6.2 Sol, Extra High")
        composer.tap()
        composer.typeText("A draft for Hermes")
        controls.tap()
        let effort = app.descendants(matching: .any).matching(identifier: "intelligence-steps").firstMatch
        XCTAssertTrue(effort.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        capture(app, as: "Hermes Intelligence at Extra High")

        for (position, value) in [(0.99, "Ultra"), (0.01, "Low")] {
            effort.coordinate(withNormalizedOffset: CGVector(dx: position, dy: 0.5)).tap()
            let selection = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: effort)
            XCTAssertEqual(XCTWaiter.wait(for: [selection], timeout: 5), .completed)
            capture(app, as: "Hermes Intelligence at \(value)")
        }

        let outside = app.buttons["dismiss-model-picker"]
        XCTAssertTrue(outside.exists)
        outside.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(effort.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "A draft for Hermes")
        XCTAssertTrue(app.keyboards.firstMatch.exists)

        controls.tap()
        app.buttons["advanced-model-controls"].tap()
        XCTAssertTrue(app.buttons["config-picker-model"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["config-picker-effort"].exists)
    }

    @MainActor
    func testFloatingComposerGrowsAndKeepsTheLatestReplyReachable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app, agent: "hermes")
        send("streaming demo", in: app)

        let latest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch
        let sendButton = app.buttons["send-message"]
        let controls = app.buttons["model-options"]
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 12))
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        let restingGap = composer.frame.minY - latest.frame.maxY
        XCTAssertGreaterThan(restingGap, 0)

        let transcript = app.scrollViews["chat-transcript"]
        let jump = app.buttons["jump-to-latest"]
        transcript.swipeDown()
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        capture(app, as: "Floating composer")

        let advanced = app.buttons["advanced-model-controls"]
        controls.tap()
        XCTAssertTrue(advanced.waitForExistence(timeout: 5))
        XCTAssertFalse(jump.exists)
        capture(app, as: "Floating model picker")
        app.buttons["dismiss-model-picker"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(advanced.waitForNonExistence(timeout: 5))

        composer.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "Focusing the input should jump to the latest reply.")
        let focusedGap = composer.frame.minY - latest.frame.maxY
        XCTAssertGreaterThan(focusedGap, 0)
        XCTAssertLessThanOrEqual(focusedGap, restingGap + 6, "The keyboard left a gap below the latest reply.")
        capture(app, as: "Latest reply above the keyboard")

        let compactHeight = composer.frame.height
        let draft = "Review the workspace settings.\nKeep the draft while I scroll.\nThen list the next steps."
        composer.typeText(draft)
        XCTAssertGreaterThan(composer.frame.height, compactHeight + 20)
        XCTAssertEqual(composer.value as? String, draft)
        XCTAssertTrue(sendButton.isHittable)
        XCTAssertEqual(composer.frame.minY - latest.frame.maxY, focusedGap, accuracy: 6)
        capture(app, as: "Expanded floating composer")

        let start = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.2))
        let end = start.withOffset(CGVector(dx: 0, dy: 90))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "History should still be scrollable while composing.")
        jump.tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        XCTAssertLessThan(latest.frame.maxY, composer.frame.minY)
        XCTAssertEqual(composer.value as? String, draft)
    }

    @MainActor
    func testSendingFromAnExpandedComposerKeepsTheLatestMessageVisible() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app, agent: "hermes")
        send("streaming demo", in: app)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))

        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let transcript = app.scrollViews["chat-transcript"]
        let draft = "Check the release notes.\nConfirm the open items.\nKeep the next steps brief."
        editor.tap()
        editor.typeText(draft)
        app.buttons["send-message"].tap()

        let sent = transcript.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Check the release notes.")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        let visibleTranscript = transcript.frame.intersection(
            CGRect(x: 0, y: 0, width: app.frame.maxX, height: editor.frame.minY)
        )
        XCTAssertGreaterThan(visibleTranscript.intersection(sent.frame).height, 0,
                             "The newly sent message should be visible without scrolling.")
        XCTAssertFalse(app.buttons["jump-to-latest"].exists)
        capture(app, as: "Latest message visible after Send")
    }

    @MainActor
    func testFirstSendAfterRejoiningKeepsTheTranscriptVisible() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launch()
        openMainChat(app, agent: "hermes")
        send("streaming demo", in: app)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        let context = app.buttons["context-usage"]
        context.tap()
        let usage = app.staticTexts["context-values"]
        XCTAssertTrue(usage.waitForExistence(timeout: 5))
        let previousUsage = usage.label
        app.terminate()

        app.launchEnvironment["RIPTIDE_FIXTURE_OMIT_CONTEXT_ON_LOAD"] = "1"
        app.launch()
        let savedChat = app.buttons["inbox-last-opened-chat"]
        XCTAssertTrue(savedChat.waitForExistence(timeout: 8))
        savedChat.tap()
        let transcript = app.scrollViews["chat-transcript"]
        XCTAssertTrue(transcript.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Long stream complete.")).firstMatch.waitForExistence(timeout: 8))

        context.tap()
        XCTAssertTrue(usage.waitForExistence(timeout: 5))
        XCTAssertEqual(usage.label, previousUsage)
        let lastReported = app.staticTexts["context-last-reported"]
        XCTAssertTrue(lastReported.exists)
        capture(app, as: "Restored context usage")
        app.chatHeading.tap()
        XCTAssertTrue(usage.waitForNonExistence(timeout: 5))
        let prompt = "Check the saved release notes.\nConfirm the open items.\nKeep the next steps brief."
        send(prompt, in: app)
        let sent = transcript.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Check the saved release notes.")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        let editor = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let visibleTranscript = transcript.frame.intersection(
            CGRect(x: 0, y: 0, width: app.frame.maxX, height: editor.frame.minY)
        )
        XCTAssertGreaterThan(visibleTranscript.intersection(sent.frame).height, 0,
                             "The first sent message should be visible without scrolling.")
        XCTAssertFalse(app.buttons["jump-to-latest"].exists)
        capture(app, as: "Transcript after the first send on reconnect")

        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))
        context.tap()
        XCTAssertTrue(usage.waitForExistence(timeout: 5))
        XCTAssertFalse(lastReported.exists, "Fresh usage should replace the restored reading.")
        XCTAssertNotEqual(usage.label, previousUsage)
    }

    @MainActor
    func testAssistantResponsesShowOneTapCopyButton() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_MOONPOOL_MINUTE"] = "0"
        app.launch()
        openMainChat(app, agent: "hermes")

        let welcome = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "This is your main chat.")).firstMatch
        XCTAssertTrue(welcome.waitForExistence(timeout: 6))

        send("Give me a quick status update", in: app)
        let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "You can come back to this conversation")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["stop-reply"].waitForNonExistence(timeout: 5))

        let copyButtons = app.buttons.matching(identifier: "copy-assistant-message")
        XCTAssertGreaterThanOrEqual(copyButtons.count, 2, "Every completed assistant response should show a copy button.")

        let firstCopy = copyButtons.element(boundBy: 0)
        let secondCopy = copyButtons.element(boundBy: 1)
        XCTAssertTrue(firstCopy.waitForExistence(timeout: 3))
        XCTAssertTrue(secondCopy.waitForExistence(timeout: 3))
        capture(app, as: "assistant-response-copy-buttons-dark")
        XCTAssertGreaterThan(firstCopy.frame.minY, welcome.frame.minY, "First copy button should sit below the start of the first response.")
        XCTAssertLessThan(firstCopy.frame.maxY, secondCopy.frame.minY, "Second copy button should sit below the second response.")
        XCTAssertEqual(firstCopy.label, "Copy message")

        firstCopy.tap()
        let copiedState = NSPredicate(format: "label == %@", "Copied message")
        expectation(for: copiedState, evaluatedWith: firstCopy)
        waitForExpectations(timeout: 3)
        capture(app, as: "assistant-response-copy-confirmed-dark")

        // Paste into the composer inside the app process to verify exact clipboard contents.
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).press(forDuration: 0.6)
        let pasteItem = app.menuItems["Paste"]
        let pasteButton = app.buttons["Paste"]
        if pasteItem.waitForExistence(timeout: 3) {
            pasteItem.tap()
        } else if pasteButton.waitForExistence(timeout: 3) {
            pasteButton.tap()
        }
        let pasted = (composer.value as? String) ?? ""
        XCTAssertEqual(
            pasted,
            "**This is your main chat.** Come back here to pick up where you left off.\n\nAsk me for a quick project rundown, or start another chat to keep a topic separate."
        )
    }

    @MainActor
    func testLongChatOpensWithLatestMessageVisible() {
        continueAfterFailure = false

        // 1. Cold open of a long, top-heavy transcript with delayed history load.
        let coldApp = XCUIApplication()
        coldApp.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        coldApp.launchEnvironment["RIPTIDE_FIXTURE_LONG_HISTORY"] = "1"
        coldApp.launchEnvironment["RIPTIDE_FIXTURE_LONG_HISTORY_MODE"] = "tall-top-short-bottom"
        coldApp.launchEnvironment["RIPTIDE_FIXTURE_USE_CACHE"] = "1"
        coldApp.launchEnvironment["RIPTIDE_DELAYED_CHAT_HISTORY_MS"] = "500"
        coldApp.launch()

        openMainChat(coldApp, agent: "hermes")
        let coldTranscript = coldApp.scrollViews["chat-transcript"]
        let coldComposer = coldApp.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let coldFinal = coldTranscript.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Final checkpoint ready for launch.")
        ).firstMatch
        XCTAssertTrue(coldFinal.waitForExistence(timeout: 6),
                      "Latest message should materialize without scrolling on cold open.")
        let coldVisible = coldTranscript.frame.intersection(
            CGRect(x: 0, y: 0, width: coldApp.frame.maxX, height: coldComposer.frame.minY)
        )
        XCTAssertGreaterThan(coldVisible.intersection(coldFinal.frame).height, 0,
                             "Latest message should be visible above the composer without scrolling.")
        XCTAssertFalse(coldApp.buttons["jump-to-latest"].exists)
        capture(coldApp, as: "long-chat-cold-open-latest")

        coldTranscript.swipeDown()
        let coldJump = coldApp.buttons["jump-to-latest"]
        XCTAssertTrue(coldJump.waitForExistence(timeout: 5),
                      "Scrolling up into history should still show Jump to latest.")
        coldJump.tap()
        XCTAssertTrue(coldJump.waitForNonExistence(timeout: 5))
        XCTAssertGreaterThan(coldVisible.intersection(coldFinal.frame).height, 0)
        coldApp.terminate()

        // 2. Reopening a cached transcript whose live history shrinks after initial display.
        let cacheNamespace = UUID().uuidString
        let cachedApp = XCUIApplication()
        cachedApp.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = cacheNamespace
        cachedApp.launchEnvironment["RIPTIDE_FIXTURE_LONG_HISTORY"] = "1"
        cachedApp.launchEnvironment["RIPTIDE_FIXTURE_LONG_HISTORY_MODE"] = "shrink-after-open"
        cachedApp.launchEnvironment["RIPTIDE_FIXTURE_USE_CACHE"] = "1"
        cachedApp.launch()

        openMainChat(cachedApp, agent: "hermes")
        let cachedTranscript = cachedApp.scrollViews["chat-transcript"]
        XCTAssertTrue(cachedTranscript.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Working pass 14.")
        ).firstMatch.waitForExistence(timeout: 6))
        cachedApp.terminate()

        cachedApp.launchEnvironment["RIPTIDE_DELAYED_CHAT_HISTORY_MS"] = "6000"
        cachedApp.launchEnvironment["RIPTIDE_DEMO_FAST_DELAYS"] = "1"
        cachedApp.launchEnvironment["RIPTIDE_FIXTURE_SHRINK_PHASE"] = "2"
        cachedApp.launch()
        let threadRow = cachedApp.buttons["thread-row-hermes-demo-hermes-main"]
        if threadRow.waitForExistence(timeout: 5) {
            threadRow.tap()
        } else {
            openMainChat(cachedApp, agent: "hermes")
        }
        let workingPass14 = cachedTranscript.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Working pass 14.")
        ).firstMatch
        XCTAssertTrue(workingPass14.waitForExistence(timeout: 4),
                      "Cached transcript should display before live history arrives.")
        XCTAssertTrue(workingPass14.waitForNonExistence(timeout: 10),
                      "Live reload should replace the cached trailing passes.")
        let reloadedFinal = cachedTranscript.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Final checkpoint ready for launch.")
        ).firstMatch
        XCTAssertTrue(reloadedFinal.waitForExistence(timeout: 4),
                      "Latest message should remain visible after live history shrinks past the cached tail.")
        let reloadedComposer = cachedApp.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let reloadedVisible = cachedTranscript.frame.intersection(
            CGRect(x: 0, y: 0, width: cachedApp.frame.maxX, height: reloadedComposer.frame.minY)
        )
        XCTAssertGreaterThan(reloadedVisible.intersection(reloadedFinal.frame).height, 0,
                             "Latest message should sit above the composer after cached-history shrink.")
        XCTAssertFalse(cachedApp.buttons["jump-to-latest"].exists)
        capture(cachedApp, as: "long-chat-after-cached-shrink-latest")
        cachedApp.terminate()
    }

    @MainActor
    private func title(_ app: XCUIApplication) -> XCUIElement {
        app.chatHeading
    }

    @MainActor
    private func send(_ text: String, in app: XCUIApplication) {
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText(text)
        app.buttons["send-message"].tap()
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) {
        let screenshot = app.screenshot()
        if let dir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"], !dir.isEmpty {
            let folder = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: folder.appendingPathComponent("\(name).png"))
        }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
