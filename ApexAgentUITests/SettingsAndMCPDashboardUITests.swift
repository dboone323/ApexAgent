import XCTest

@MainActor
final class SettingsAndMCPDashboardUITests: XCTestCase {

    private var app: XCUIApplication!

    private func launchFreshApp(isolatedHome: String? = nil, startDynamicTools: Bool = true) {
        continueAfterFailure = false
        if let app {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 5)
        }
        let fresh = XCUIApplication()
        fresh.launchEnvironment["APEX_TEST_MODE"] = "1"
        if let isolatedHome {
            fresh.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
            fresh.launchEnvironment["HOME"] = isolatedHome
            fresh.launchEnvironment["CFFIXED_USER_HOME"] = isolatedHome
            fresh.launchEnvironment["APEX_WORKSPACE"] = isolatedHome + "/workspace"
            fresh.launchEnvironment["GH_CONFIG_DIR"] = isolatedHome + "/gh"
            fresh.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        }
        if !startDynamicTools {
            fresh.launchEnvironment["APEX_DISABLE_DYNAMIC_TOOLS"] = "1"
            fresh.launchEnvironment["npm_config_offline"] = "true"
        }
        app = fresh
        fresh.launch()
        fresh.activate()
        _ = fresh.wait(for: .runningForeground, timeout: 10)
    }

    override func tearDown() async throws {
        if let app {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 5)
        }
    }

    func testSettingsPluginsHubExposesExistingMCPConnectionAndSetup() throws {
        let home = ProcessInfo.processInfo.environment["APEX_75_UI_HOME"]
        let scratch = home.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-plugins-ui-\(UUID().uuidString)", isDirectory: true)
        for directory in ["Library/Preferences", "workspace", "gh"] {
            try FileManager.default.createDirectory(at: scratch.appendingPathComponent(directory),
                                                    withIntermediateDirectories: true)
        }
        defer {
            if let app, app.state != .notRunning { app.terminate() }
            if home == nil { try? FileManager.default.removeItem(at: scratch) }
        }
        launchFreshApp(isolatedHome: scratch.path, startDynamicTools: false)

        let settings = app.buttons["settingsButton"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.click()

        let entry = app.descendants(matching: .any)["openPluginsHub"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8), "Settings should offer the Plugins hub")
        entry.click()

        let hub = app.descendants(matching: .any)["pluginsHub"].firstMatch
        XCTAssertTrue(hub.waitForExistence(timeout: 8), "Plugins should open from Settings")
        XCTAssertTrue(
            hub.staticTexts["Filesystem MCP"].firstMatch.waitForExistence(timeout: 5),
            "The existing default MCP connection should be visible without re-adding it"
        )
        XCTAssertTrue(hub.buttons["pluginConnectionHealth"].firstMatch.exists)
        XCTAssertTrue(hub.textFields["pluginConnectionName"].firstMatch.exists)

        let check = hub.buttons.matching(NSPredicate(format: "label == %@", "Check Health for Filesystem MCP")).firstMatch
        XCTAssertTrue(check.waitForExistence(timeout: 5), "A configured connection should offer its own check")
        let checkPrefix = "pluginHealthCheck-"
        XCTAssertTrue(check.identifier.hasPrefix(checkPrefix), "Expected a connection-specific check")
        let connectionID = check.identifier.dropFirst(checkPrefix.count)
        let resultID = "pluginHealthResult-\(connectionID)"
        check.click()
        let expectedStatus = NSPredicate(format: "identifier == %@ AND value == %@", resultID, "Last check: Not running")
        XCTAssertTrue(
            hub.staticTexts.matching(expectedStatus).firstMatch.waitForExistence(timeout: 5),
            "Checking this stopped connection must report that it is not running"
        )
    }

    func testDiagnosticsSheetSelfCheckLifecycle() throws {
        launchFreshApp()

        UITestActivity.step("1. Open Diagnostics Sheet") { _ in
            let diagBtn = app.buttons["diagnosticsButton"].firstMatch
            XCTAssertTrue(diagBtn.waitForExistence(timeout: 5), "Diagnostics button should exist in toolbar")
            diagBtn.click()

            let diagSheet = app.sheets.firstMatch
            XCTAssertTrue(diagSheet.waitForExistence(timeout: 8), "Diagnostics sheet should open")
        }

        UITestActivity.step("2. Dismiss Diagnostics Sheet") { _ in
            let doneBtn = app.buttons["diagnosticsDoneButton"].firstMatch
            XCTAssertTrue(doneBtn.waitForExistence(timeout: 5), "diagnosticsDoneButton must exist on Diagnostics sheet")
            doneBtn.click()
            let diagSheet = app.sheets.firstMatch
            XCTAssertTrue(diagSheet.waitForNonExistence(timeout: 5), "Diagnostics sheet should dismiss")
        }
    }

    func testToolCallingModePickerTraversal() throws {
        launchFreshApp()

        UITestActivity.step("1. Inspect and cycle Tool Calling Mode Picker options") { _ in
            let picker = app.descendants(matching: .any)["toolCallingModePicker"].firstMatch
            XCTAssertTrue(picker.waitForExistence(timeout: 5), "Tool calling mode picker must exist in toolbar")

            // Switch to Chat Only
            picker.click()
            let chatOnlyItem = app.menuItems["Chat Only"].firstMatch
            XCTAssertTrue(chatOnlyItem.waitForExistence(timeout: 3), "Chat Only menu item must exist")
            chatOnlyItem.click()

            // Switch back to Auto
            picker.click()
            let autoItem = app.menuItems["Auto"].firstMatch
            XCTAssertTrue(autoItem.waitForExistence(timeout: 3), "Auto menu item must exist")
            autoItem.click()
        }
    }

    func testSidebarToggleToolbarButton() throws {
        launchFreshApp()

        UITestActivity.step("1. Toggle sidebar visibility via toolbar button") { _ in
            let sidebarBtn = app.buttons["toggleSidebarButton"].firstMatch
            XCTAssertTrue(sidebarBtn.waitForExistence(timeout: 5), "toggleSidebarButton must exist in toolbar")
            sidebarBtn.click()

            // Toggle back
            sidebarBtn.click()
            let apexBot = app.buttons["botSidebarItem_Apex"].firstMatch
            XCTAssertTrue(apexBot.waitForExistence(timeout: 5), "Apex bot item must be visible in sidebar")
        }
    }
}
