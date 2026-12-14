import XCTest

final class ConnectionPersistenceUITests: XCTestCase {
    @MainActor
    func testRecoverSavedKeysFlowPersistsInRealKeychainAcrossReinstallAndForgetsCleanly() throws {
        continueAfterFailure = false
        let keychainPrefix = "app.riptide.client.uitest.\(UUID().uuidString)"

        // 1. Fresh install with surviving orphaned device keys in real iOS Keychain.
        let firstLaunch = XCUIApplication()
        firstLaunch.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        firstLaunch.launchEnvironment["RIPTIDE_DEMO"] = "0"
        firstLaunch.launchEnvironment["RIPTIDE_FIXTURE_KEYCHAIN_PREFIX"] = keychainPrefix
        firstLaunch.launchEnvironment["RIPTIDE_FIXTURE_RECOVERY_KEYS"] = "1"
        firstLaunch.launch()

        let title = firstLaunch.staticTexts["Connect your first agent"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))

        let recoverCard = firstLaunch.buttons["onboarding-recover-connections"]
        XCTAssertTrue(recoverCard.waitForExistence(timeout: 5))
        saveScreenshot(firstLaunch, name: "01-onboarding-recover-card")

        recoverCard.tap()
        let navBar = firstLaunch.navigationBars["Recover"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 5))

        let endpointField = firstLaunch.textFields["recover-endpoint"]
        XCTAssertTrue(endpointField.waitForExistence(timeout: 5))
        endpointField.tap()
        endpointField.typeText("riptide.example.com")

        firstLaunch.buttons["recover-find"].tap()

        XCTAssertTrue(firstLaunch.buttons["recover-row-Main Hermes"].waitForExistence(timeout: 8))
        XCTAssertTrue(firstLaunch.buttons["recover-row-Studio Ops"].exists)
        XCTAssertTrue(firstLaunch.buttons["recover-row-Accounts Desk"].exists)
        saveScreenshot(firstLaunch, name: "02-recover-connections-results")

        let restoreButton = firstLaunch.buttons["recover-restore"]
        XCTAssertTrue(restoreButton.exists)
        XCTAssertTrue(restoreButton.isEnabled)
        restoreButton.tap()

        XCTAssertTrue(navBar.waitForNonExistence(timeout: 8))
        firstLaunch.terminate()

        // 2. Simulate full app delete + reinstall: brand-new empty UserDefaults namespace,
        //    no recovery fixture flag, same real iOS Keychain service prefix.
        let reinstalled = XCUIApplication()
        reinstalled.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        reinstalled.launchEnvironment["RIPTIDE_DEMO"] = "0"
        reinstalled.launchEnvironment["RIPTIDE_FIXTURE_KEYCHAIN_PREFIX"] = keychainPrefix
        reinstalled.launch()

        // Must skip "Connect your first agent" and restore all 3 connections automatically from Keychain!
        openEnvironments(in: reinstalled)
        XCTAssertTrue(reinstalled.staticTexts["Main Hermes"].waitForExistence(timeout: 5))
        XCTAssertTrue(reinstalled.staticTexts["Studio Ops"].exists)
        XCTAssertTrue(reinstalled.staticTexts["Accounts Desk"].exists)
        XCTAssertTrue(reinstalled.staticTexts["Saved in Keychain"].exists)
        saveScreenshot(reinstalled, name: "03-environments-restored-and-keychain-backup")

        // 3. Forget all 3 connections so Keychain items are removed cleanly and stay forgotten across reinstall.
        for agentName in ["Main Hermes", "Studio Ops", "Accounts Desk"] {
            let menu = reinstalled.buttons["Actions for \(agentName)"]
            XCTAssertTrue(menu.waitForExistence(timeout: 5))
            menu.tap()
            let forgetMenu = reinstalled.buttons["Forget remote"]
            XCTAssertTrue(forgetMenu.waitForExistence(timeout: 5))
            forgetMenu.tap()
            let confirmForget = reinstalled.buttons["Forget"]
            XCTAssertTrue(confirmForget.waitForExistence(timeout: 5))
            confirmForget.tap()
        }
        reinstalled.terminate()

        // 4. Reinstall again after forgetting: forgotten agents must NOT reappear.
        let afterForget = XCUIApplication()
        afterForget.launchEnvironment["RIPTIDE_FIXTURE_NAMESPACE"] = UUID().uuidString
        afterForget.launchEnvironment["RIPTIDE_DEMO"] = "0"
        afterForget.launchEnvironment["RIPTIDE_FIXTURE_KEYCHAIN_PREFIX"] = keychainPrefix
        afterForget.launch()

        XCTAssertTrue(afterForget.staticTexts["Connect your first agent"].waitForExistence(timeout: 8))
        XCTAssertFalse(afterForget.buttons["onboarding-recover-connections"].exists)
    }

    @MainActor
    private func openEnvironments(in app: XCUIApplication) {
        let settingsTab = app.buttons["sidebar-settings"]
        if settingsTab.waitForExistence(timeout: 8) {
            settingsTab.tap()
        } else {
            let tabBarSettings = app.tabBars.buttons["Settings"]
            XCTAssertTrue(tabBarSettings.waitForExistence(timeout: 8))
            tabBarSettings.tap()
        }
        let envButton = app.buttons["settings-environments"]
        XCTAssertTrue(envButton.waitForExistence(timeout: 8))
        envButton.tap()
        XCTAssertTrue(app.navigationBars["Environments"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func saveScreenshot(_ app: XCUIApplication, name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["RIPTIDE_SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }
}
