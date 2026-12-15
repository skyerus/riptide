import XCTest

final class ShoppingAndPurchaseUITests: XCTestCase {
    @MainActor
    func testShoppingCarouselExpandedSheetPhotoLightboxAndPurchaseApproval() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_SHOPPING_DEMO"] = "1"
        app.launch()

        app.openAgentMainChat("hermes")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))

        let carousel = app.scrollViews["shopping-cards-carousel"]
        XCTAssertTrue(carousel.waitForExistence(timeout: 8), app.debugDescription)

        let aeroCard = app.buttons["shopping-card-aeropress"]
        XCTAssertTrue(aeroCard.waitForExistence(timeout: 8), app.debugDescription)
        let buyButton = app.buttons["shopping-card-buy-aeropress"]
        XCTAssertTrue(buyButton.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["shopping-shelf-expand"].waitForExistence(timeout: 5), app.debugDescription)

        // Allow remote product thumbnails a moment to finish loading before capturing.
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, as: "01-shopping-cards-inline")

        // 1. Tap an inline card to open the larger scrollable carousel sheet.
        aeroCard.tap()
        let expandedCarousel = app.scrollViews["shopping-expanded-carousel"]
        XCTAssertTrue(expandedCarousel.waitForExistence(timeout: 8), app.debugDescription)
        let expandedPhoto = app.buttons["shopping-expanded-photo-aeropress"]
        XCTAssertTrue(expandedPhoto.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "02-shopping-expanded-carousel")

        // 2. Tap the photo inside the larger carousel to expand full-screen with zoom.
        expandedPhoto.tap()
        let lightboxClose = app.buttons["shopping-photo-lightbox-close"]
        XCTAssertTrue(lightboxClose.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.5)
        capture(app, as: "03-shopping-photo-lightbox")
        lightboxClose.tap()
        XCTAssertTrue(expandedCarousel.waitForExistence(timeout: 6), app.debugDescription)

        // 3. Open the product store page in SFSafariViewController from the expanded carousel.
        let storeButton = app.buttons["shopping-expanded-safari-aeropress"]
        XCTAssertTrue(storeButton.waitForExistence(timeout: 6), app.debugDescription)
        storeButton.tap()
        let safariClose = app.buttons["Close"]
        XCTAssertTrue(safariClose.waitForExistence(timeout: 8), app.debugDescription)
        _ = app.staticTexts["Example Domain"].waitForExistence(timeout: 5)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "04-shopping-safari-sheet")
        safariClose.tap()
        XCTAssertTrue(expandedCarousel.waitForExistence(timeout: 6), app.debugDescription)

        // 4. Tap Buy inside the expanded carousel -> dismisses sheet and triggers PurchaseApprovalCard.
        let expandedBuy = app.buttons["shopping-expanded-buy-aeropress"]
        XCTAssertTrue(expandedBuy.waitForExistence(timeout: 6), app.debugDescription)
        expandedBuy.tap()

        let total = app.staticTexts["purchase-approval-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(total.label, "£34.99")
        XCTAssertTrue(app.buttons["purchase-approval-decline"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "05-purchase-approval-card")

        // Decline purchase and verify clean dismissal.
        app.buttons["purchase-approval-decline"].tap()
        XCTAssertTrue(app.buttons["purchase-approval-decline"].waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testInlinePurchaseApprovalCardRendersAndDeclinesCleanly() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_INLINE_PURCHASE_DEMO"] = "1"
        app.launch()

        app.openAgentMainChat("hermes")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))

        let total = app.staticTexts["purchase-approval-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(total.label, "£34.99")
        XCTAssertTrue(app.staticTexts["purchase-approval-code"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["purchase-approval-inspect-checkout"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["purchase-approval-approve"].waitForExistence(timeout: 5), app.debugDescription)
        let decline = app.buttons["purchase-approval-decline"]
        XCTAssertTrue(decline.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "06-inline-purchase-approval-card")

        decline.tap()
        let status = app.staticTexts["purchase-approval-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["purchase-approval-approve"].waitForNonExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "07-inline-purchase-approval-declined")
    }

    @MainActor
    func testInlinePurchaseApprovalShowsCleanReceiptAndWorkingStateThroughCompletion() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_FIXTURE_INLINE_PURCHASE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_AUTO_APPROVE_PURCHASE"] = "1"
        app.launchEnvironment["RIPTIDE_MOONPOOL_MINUTE"] = "1100"
        app.launch()

        app.openAgentMainChat("hermes")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8))

        let approve = app.buttons["purchase-approval-approve"]
        XCTAssertTrue(approve.waitForExistence(timeout: 10), app.debugDescription)
        approve.tap()

        // Phase 1: Clean user approval receipt (zero raw mandate IDs or tool calls) + live working card.
        let workingCard = app.descendants(matching: .any).matching(identifier: "purchase-approval-working").firstMatch
        XCTAssertTrue(workingCard.waitForExistence(timeout: 6), app.debugDescription)
        let approvalResponse = app.descendants(matching: .any).matching(identifier: "purchase-approval-user-response").firstMatch
        XCTAssertTrue(approvalResponse.exists, app.debugDescription)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "execute_approved_purchase")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "pm_fixture01aero")).firstMatch.exists)
        capture(app, as: "08-purchase-approval-working")

        // Phase 2: Humanized tool execution state while completing the approved purchase.
        let workLog = app.buttons["collapsible-work-log-group"]
        XCTAssertTrue(workLog.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(workLog.label, "Completing approved purchase")
        Thread.sleep(forTimeInterval: 0.3)
        capture(app, as: "09-purchase-approval-executing-tool")

        // Phase 3: Order placed, card status updates cleanly to "Order submitted", confirmation reply lands.
        let orderPlaced = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "Order placed at Amazon UK")).firstMatch
        XCTAssertTrue(orderPlaced.waitForExistence(timeout: 10), app.debugDescription)
        let cardStatus = app.staticTexts["purchase-approval-status"]
        XCTAssertTrue(cardStatus.waitForExistence(timeout: 6), app.debugDescription)
        let submittedPredicate = NSPredicate(format: "label == %@", "Order submitted")
        let submittedExpectation = expectation(for: submittedPredicate, evaluatedWith: cardStatus)
        wait(for: [submittedExpectation], timeout: 6)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "10-purchase-approval-completed")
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
