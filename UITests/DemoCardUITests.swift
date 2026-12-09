import XCTest

final class DemoCardUITests: XCTestCase {
    @MainActor
    func testInlineInteractiveCanvasVideoSVGAndFullscreenShowcase() throws {
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["RIPTIDE_DEMO"] = "1"
        app.launchEnvironment["RIPTIDE_FIXTURE_NATIVE_DEMO"] = "1"
        app.launch()

        app.openAgentMainChat("hermes")
        XCTAssertTrue(app.chatHeading.waitForExistence(timeout: 8), app.debugDescription)

        // 1. Verify native demo card and interactive HTML5 Canvas stage render inline in chat.
        let demoCard = app.descendants(matching: .any)["demo-card-demo_wave_emblem"].firstMatch
        XCTAssertTrue(demoCard.waitForExistence(timeout: 8), app.debugDescription)

        let htmlStage = app.descendants(matching: .any)["demo-stage-html-interactive"].firstMatch
        XCTAssertTrue(htmlStage.waitForExistence(timeout: 8), app.debugDescription)

        // Allow WebKit canvas a moment to paint frames before capturing screenshot.
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, as: "01-demo-inline-interactive")

        // 2. Switch to Video via the native segmented picker and verify AVPlayer stage mounts.
        let picker = app.segmentedControls["demo-card-demo_wave_emblem-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 4), app.debugDescription)
        picker.buttons["Video"].tap()

        let videoStage = app.descendants(matching: .any)["demo-stage-video-video"].firstMatch
        XCTAssertTrue(videoStage.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.9)
        capture(app, as: "02-demo-inline-video")

        // 3. Switch to SVG and verify vector stage renders crisply.
        picker.buttons["SVG"].tap()
        let svgStage = app.descendants(matching: .any)["demo-stage-svg-svg"].firstMatch
        XCTAssertTrue(svgStage.waitForExistence(timeout: 8), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, as: "03-demo-inline-svg")

        // 4. Switch back to Interactive and expand fullscreen showcase.
        picker.buttons["Interactive"].tap()
        XCTAssertTrue(htmlStage.waitForExistence(timeout: 6), app.debugDescription)

        let expandButton = app.buttons["demo-card-demo_wave_emblem-expand"]
        XCTAssertTrue(expandButton.waitForExistence(timeout: 4), app.debugDescription)
        expandButton.tap()

        let doneButton = app.buttons["demo-fullscreen-done"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 6), app.debugDescription)
        Thread.sleep(forTimeInterval: 0.9)
        capture(app, as: "04-demo-fullscreen-interactive")

        // 5. Dismiss fullscreen cleanly back to chat.
        doneButton.tap()
        XCTAssertTrue(doneButton.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(demoCard.exists, app.debugDescription)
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
