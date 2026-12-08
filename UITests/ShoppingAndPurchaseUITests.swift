import XCTest

final class ShoppingAndPurchaseUITests: XCTestCase {
    @MainActor
    func testShoppingCarouselSafariSheetAndPurchaseApprovalCard() throws {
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

        // Allow remote product thumbnails a moment to finish loading before capturing.
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, as: "01-shopping-cards-carousel")

        // Tap a product card to verify the in-app SFSafariViewController sheet.
        aeroCard.tap()
        let doneButton = app.buttons["Done"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 8), app.debugDescription)
        _ = app.staticTexts["Example Domain"].waitForExistence(timeout: 5)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "02-shopping-safari-sheet")
        doneButton.tap()
        XCTAssertTrue(buyButton.waitForExistence(timeout: 8), app.debugDescription)

        // Tap Buy to submit checkout prompt and trigger the out-of-band PurchaseApprovalCard.
        buyButton.tap()
        let approvalCard = app.otherElements["purchase-approval-card"]
        let total = app.staticTexts["purchase-approval-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(total.label, "£34.99")
        XCTAssertTrue(approvalCard.exists || app.buttons["purchase-approval-approve"].exists)
        XCTAssertTrue(app.staticTexts["purchase-approval-code"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["purchase-approval-approve"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["purchase-approval-decline"].waitForExistence(timeout: 5))

        let inspectButton = app.buttons["purchase-approval-inspect-checkout"]
        XCTAssertTrue(inspectButton.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "03-purchase-approval-card")

        // Inspect checkout screenshot sheet.
        inspectButton.tap()
        let previewDone = app.navigationBars["Amazon UK"].buttons["Done"]
        XCTAssertTrue(previewDone.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.4)
        capture(app, as: "04-purchase-checkout-preview")
        previewDone.tap()
        XCTAssertTrue(app.buttons["purchase-approval-decline"].waitForExistence(timeout: 6))

        // Decline purchase and verify clean dismissal.
        app.buttons["purchase-approval-decline"].tap()
        XCTAssertTrue(app.buttons["purchase-approval-decline"].waitForNonExistence(timeout: 8))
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
