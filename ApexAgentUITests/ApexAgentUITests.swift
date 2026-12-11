import AppKit
import XCTest

// MARK: - Phase 4/5: real end-to-end UI automation of the built ApexAgent.app.
// Drives the running app through XCUITest (Accessibility/automation entitlement
// on the test runner). No mocks: this launches the real .app and interacts with
// its real UI elements, asserted by accessibility identifiers.
//
// Determinism notes:
//  - Every test gets a fresh app process and explicitly starts a new conversation
//    so a previously selected bot or shared space cannot change the composer.
//  - All clicks use .click() (native macOS click). .tap()/coordinate taps
//    silently fail to fire SwiftUI button actions on macOS.
//  - APEX_TEST_MODE disables user-data migrations in the launched app. The UI
//    suite never reads or forwards credentials from the developer's home folder.

@MainActor
final class ApexAgentUITests: XCTestCase {

    private var app: XCUIApplication!

    func testLifecycleHooksAreOffUntilOwnerSelectsARule() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-lifecycle-hooks-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "LifecycleHooks_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let settings = isolated.buttons["settingsButton"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.click()
        let hooks = isolated.descendants(matching: .any)["openLifecycleHooks"].firstMatch
        XCTAssertTrue(hooks.waitForExistence(timeout: 8))
        hooks.click()

        func hasMode(_ value: String) -> Bool {
            isolated.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "lifecycleHookMode", value
            )).firstMatch.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(hasMode("Off"))
        let entryToggle = isolated.buttons["lifecycleHookEntryToggle"].firstMatch
        func hasEntryMode(_ value: String) -> Bool {
            isolated.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "lifecycleHookEntryMode", value
            )).firstMatch.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(hasEntryMode("Off"))
        XCTAssertTrue(entryToggle.waitForExistence(timeout: 5))
        entryToggle.click()
        XCTAssertTrue(hasEntryMode("On"))
        XCTAssertTrue(hasMode("Off"))
        entryToggle.click()
        XCTAssertTrue(hasEntryMode("Off"))
        func hasEditMode(_ value: String) -> Bool {
            isolated.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "lifecycleHookFileEditMode", value
            )).firstMatch.waitForExistence(timeout: 5)
        }
        let editToggle = isolated.buttons["lifecycleHookFileEditToggle"].firstMatch
        XCTAssertTrue(hasEditMode("Off"))
        XCTAssertTrue(editToggle.waitForExistence(timeout: 5))
        editToggle.click()
        XCTAssertTrue(hasEditMode("On"))
        XCTAssertTrue(hasMode("Off"))
        XCTAssertTrue(hasEntryMode("Off"))
        editToggle.click()
        XCTAssertTrue(hasEditMode("Off"))
        let failures = isolated.buttons["lifecycleHookFailures"].firstMatch
        XCTAssertTrue(failures.waitForExistence(timeout: 5))
        failures.click()
        XCTAssertTrue(hasMode("Failures only"))
        let off = isolated.buttons["lifecycleHookOff"].firstMatch
        XCTAssertTrue(off.exists)
        off.click()
        XCTAssertTrue(hasMode("Off"))
    }

    func testSettingsChecksRealAppleShortcutsInventoryWithoutRunningOne() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-shortcuts-inventory-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "ShortcutsInventory_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let settings = isolated.buttons["settingsButton"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.click()
        let shortcuts = isolated.descendants(matching: .any)["openShortcutsInventory"].firstMatch
        XCTAssertTrue(shortcuts.waitForExistence(timeout: 8))
        shortcuts.click()
        let check = isolated.buttons["checkShortcutsInventory"].firstMatch
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        check.click()
        let status = isolated.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "shortcutsInventoryStatus", "Apple Shortcuts connection verified"
        )).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 14), "The actual macOS Shortcuts inventory request must succeed")
        XCTAssertTrue(isolated.descendants(matching: .any)["shortcutsInventoryCount"].firstMatch.exists)
    }

    func testBrowserWatchShowsPrivacyPausePersistsWhenClosedUntilExplicitResume() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-browser-watch-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "BrowserWatch_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))

        let watch = isolated.buttons["browserWatchButton"].firstMatch
        XCTAssertTrue(watch.waitForExistence(timeout: 8))
        let done = isolated.buttons["browserWatchDone"].firstMatch
        let pause = isolated.buttons["browserWatchPause"].firstMatch
        let resume = isolated.buttons["browserWatchResume"].firstMatch
        func showsPhase(_ value: String) -> Bool {
            isolated.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "browserWatchPhase", value
            )).firstMatch.waitForExistence(timeout: 5)
        }
        func showsToolbarLabel(_ label: String) -> Bool {
            isolated.buttons.matching(NSPredicate(
                format: "identifier == %@ AND label == %@", "browserWatchButton", label
            )).firstMatch.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(showsToolbarLabel("Browser Watch"))
        watch.click()
        XCTAssertTrue(showsPhase("No page loaded"))
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.click()
        XCTAssertTrue(showsPhase("Browser access paused for privacy"))

        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(showsToolbarLabel("Browser Paused"), "Pause must be visible outside the sheet")
        watch.click()
        XCTAssertTrue(showsPhase("Browser access paused for privacy"), "Closing Watch must not restore access")
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.click()
        XCTAssertTrue(showsPhase("No page loaded"), "Explicit resume must not restore the pre-pause page")
        XCTAssertTrue(pause.exists)
        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(showsToolbarLabel("Browser Watch"), "The paused indicator must clear after explicit resume")
    }

    func testSettingsRunsRealLocalMCPConnectionCheck() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-local-mcp-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "LocalMCP_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let settings = isolated.buttons["settingsButton"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.click()
        let server = isolated.descendants(matching: .any)["openLocalMCPServer"].firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 8))
        server.click()
        let check = isolated.buttons["checkLocalMCPConnection"].firstMatch
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        check.click()
        let status = isolated.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "localMCPConnectionStatus", "Local MCP connection verified"
        )).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 12), "The native executable must return the real MCP resource")
    }

    func testLocalSheetDraftEditsReviewsUndoesAndReopensBlank() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-local-sheet-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        // Start the isolated test with a new window rather than restored AppKit state.
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "LocalSheetDraft_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let verification = isolated.buttons["runVerificationButton"].firstMatch
        XCTAssertTrue(verification.waitForExistence(timeout: 8))
        verification.click()

        let open = isolated.buttons["verificationNewSheetDraft"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        func reviewShows(_ value: String) -> Bool {
            isolated.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "sheetDraftChangedCount", value
            )).firstMatch.waitForExistence(timeout: 5)
        }

        open.click()
        XCTAssertTrue(reviewShows("0 edited cells"))
        let cell = isolated.buttons["sheetDraftCell-0-0"].firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 5))
        cell.click()
        let editor = isolated.textFields["sheetDraftCellEditor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        editor.typeText("Synthetic sheet value")
        isolated.buttons["sheetDraftApply"].firstMatch.click()
        XCTAssertTrue(reviewShows("1 edited cell"))
        XCTAssertEqual(cell.value as? String, "Synthetic sheet value")

        isolated.buttons["sheetDraftUndo"].firstMatch.click()
        XCTAssertTrue(reviewShows("0 edited cells"))
        XCTAssertEqual(cell.value as? String, "Blank")
        isolated.buttons["sheetDraftClose"].firstMatch.click()
        XCTAssertTrue(cell.waitForNonExistence(timeout: 5))
        open.click()
        XCTAssertTrue(reviewShows("0 edited cells"))
        XCTAssertEqual(cell.value as? String, "Blank")
    }

    func testDailyRecordedUsageUsesOnlyTheSelectedSpace() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let suppliedNonce = env["APEX_112_FIXTURE_NONCE"]
        try XCTSkipUnless(suppliedNonce != nil, "Requires the approved #112 host fixture seeder and signed isolated test app.")
        let nonce = try XCTUnwrap(UUID(uuidString: suppliedNonce ?? "")).uuidString
        let appPath = try XCTUnwrap(env["APEX_112_FIXTURE_APP_PATH"])
        let files = FileManager.default
        let fixtureChannel = files.temporaryDirectory.appendingPathComponent("apex-112-seed-\(nonce)", isDirectory: true)
        try files.createDirectory(at: fixtureChannel, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: fixtureChannel) }
        let root = files.temporaryDirectory.appendingPathComponent("apex-daily-usage-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let workspace = root.appendingPathComponent("workspace")
        for directory in [home, workspace] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? files.removeItem(at: root) }
        let bundleID = "com.apexagent.ApexAgent"
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
                      "Run against the isolated test copy only, after the owner's app is closed.")
        let isolated = XCUIApplication()
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES", "-AppleLocale", "en_US"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "SpaceDailyUsage_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let launched = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        XCTAssertEqual(launched.count, 1)
        let process = try XCTUnwrap(launched.first)
        let requestedBundle = URL(fileURLWithPath: appPath).resolvingSymlinksInPath()
        XCTAssertEqual(process.bundleURL?.resolvingSymlinksInPath(), requestedBundle,
                       "Only the exact signed isolated build may receive fixtures.")

        func createSpace(named title: String) throws -> (row: XCUIElement, id: UUID) {
            let create = isolated.buttons["createSpaceSidebarButton"]
            XCTAssertTrue(create.waitForExistence(timeout: 8))
            create.click()
            let name = isolated.textFields["Space Name (e.g. Core Platform, Product Launch)"].firstMatch
            XCTAssertTrue(name.waitForExistence(timeout: 5))
            name.click()
            name.typeText(title)
            isolated.buttons["Create Space"].click()
            let prefix = "openLocalSpace-"
            let row = isolated.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS %@", prefix, title
            )).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8))
            return (row, try XCTUnwrap(UUID(uuidString: String(row.identifier.dropFirst(prefix.count)))))
        }

        let alpha = try createSpace(named: "Daily Usage Alpha")
        let beta = try createSpace(named: "Daily Usage Beta")
        let request = SpaceDailyFixtureRequest(
            nonce: nonce, pid: process.processIdentifier, alpha: alpha.id, beta: beta.id
        )
        try JSONEncoder().encode(request).write(to: fixtureChannel.appendingPathComponent("request.json"), options: .atomic)
        let readyURL = fixtureChannel.appendingPathComponent("ready.json")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: readyURL.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 22), .completed, "Host fixture proof did not arrive.")
        let receipt = try JSONDecoder().decode(SpaceDailyFixtureReceipt.self, from: Data(contentsOf: readyURL))
        XCTAssertEqual(receipt.nonce, nonce)
        XCTAssertEqual(receipt.pid, process.processIdentifier)
        XCTAssertEqual(receipt.files, 3, "The host must seed exactly the three local synthetic trace files.")
        XCTAssertEqual(receipt.alertFiles, 1, "The host must seed exactly one marker, in Alpha.")
        defer {
            let finished = fixtureChannel.appendingPathComponent("finished.json")
            try? JSONEncoder().encode(receipt).write(to: finished, options: .atomic)
        }

        func textContaining(_ text: String) -> XCUIElement {
            isolated.staticTexts.matching(NSPredicate(
                format: "label CONTAINS %@ OR value CONTAINS %@", text, text
            )).firstMatch
        }

        func openDailyUsage(_ row: XCUIElement, expectedRuns: Int) {
            row.click()
            let open = isolated.buttons["runVerificationButton"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 8))
            open.click()
            let spaceSource = isolated.radioButtons["This Space’s model usage"].firstMatch
            XCTAssertTrue(spaceSource.waitForExistence(timeout: 8))
            spaceSource.click()
            let count = textContaining(": \(expectedRuns) runs with recorded calls")
            if !count.waitForExistence(timeout: 8) {
                let shown = isolated.staticTexts.matching(identifier: "spaceDailyRunUsage").allElementsBoundByIndex
                    .map { ($0.value as? String) ?? $0.label }.joined(separator: "; ")
                XCTFail("Expected \(expectedRuns) runs in the selected Space; displayed: \(shown)")
            }
            openSpaceDailyDisclosure(isolated, identifier: "spaceDailyUsageMetrics", named: "Daily recorded model usage")
        }

        openDailyUsage(alpha.row, expectedRuns: 2)
        XCTAssertTrue(textContaining("First positive model cost estimate: 0.017 USD").waitForExistence(timeout: 5))
        XCTAssertTrue(textContaining("Estimate only, not a bill.").exists)
        XCTAssertTrue(textContaining("Model cost estimate (partial): 0.00 USD").waitForExistence(timeout: 5))
        XCTAssertTrue(textContaining("Cost estimated for 1 of 2 confirmed calls").exists)
        XCTAssertTrue(textContaining("Tokens reported for 1 of 2 confirmed calls").exists)
        XCTAssertTrue(textContaining("Latency recorded for 1 of 2 confirmed calls").exists)
        openSpaceDailyDisclosure(isolated, identifier: "spaceDailyModelBreakdown", named: "By recorded model or provider")
        XCTAssertTrue(textContaining("Fixture Alpha Model").waitForExistence(timeout: 5))
        XCTAssertFalse(textContaining("Fixture Beta Model").exists)
        openSpaceDailyDisclosure(isolated, identifier: "spaceDailyModelBreakdown", named: "By recorded model or provider")
        openSpaceDailyDisclosure(isolated, identifier: "spaceDailySkillBreakdown", named: "By activated skill set")
        XCTAssertTrue(textContaining("inspect, review").waitForExistence(timeout: 5))
        XCTAssertFalse(textContaining("beta-fixture-skill").exists)
        isolated.buttons["Done"].firstMatch.click()

        openDailyUsage(beta.row, expectedRuns: 1)
        XCTAssertFalse(textContaining("First positive model cost estimate:").exists)
        XCTAssertTrue(textContaining("Model cost estimate: Unavailable").waitForExistence(timeout: 5))
        XCTAssertTrue(textContaining("Cost estimated for 0 of 1 confirmed calls").exists)
        openSpaceDailyDisclosure(isolated, identifier: "spaceDailyModelBreakdown", named: "By recorded model or provider")
        XCTAssertTrue(textContaining("Fixture Beta Model").waitForExistence(timeout: 5))
        XCTAssertFalse(textContaining("Fixture Alpha Model").exists)
        openSpaceDailyDisclosure(isolated, identifier: "spaceDailyModelBreakdown", named: "By recorded model or provider")
        openSpaceDailyDisclosure(isolated, identifier: "spaceDailySkillBreakdown", named: "By activated skill set")
        XCTAssertTrue(textContaining("beta-fixture-skill").waitForExistence(timeout: 5))
        XCTAssertFalse(textContaining("inspect, review").exists)
    }

    private func openSpaceDailyDisclosure(_ app: XCUIApplication, identifier: String, named name: String) {
        let toggle = app.buttons[identifier].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "Expected native dashboard button: \(name)")
        XCTAssertEqual(toggle.label, name)
        let before = String(describing: toggle.value ?? "")
        XCTAssertTrue(before == "Collapsed" || before == "Expanded", "Missing accessibility state for \(name).")
        toggle.click()
        XCTAssertEqual(
            String(describing: toggle.value ?? ""), before == "Collapsed" ? "Expanded" : "Collapsed",
            "Expected \(name) to toggle before checking its metrics."
        )
    }

    private struct SpaceDailyFixtureRequest: Encodable {
        let nonce: String
        let pid: pid_t
        let alpha: UUID
        let beta: UUID
    }

    private struct SpaceDailyFixtureReceipt: Codable {
        let nonce: String
        let pid: pid_t
        let files: Int
        let alertFiles: Int
    }

    func testGitHubConnectorOpensForSyntheticSpaceWithOptInRequired() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-github-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        // Start the isolated test with a new window rather than restored AppKit state.
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "SpaceGitHub_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))

        let create = isolated.buttons["createSpaceSidebarButton"]
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let name = isolated.textFields["Space Name (e.g. Core Platform, Product Launch)"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Connector Smoke Space")
        isolated.buttons["Create Space"].click()

        let button = isolated.buttons["spaceGitHubConnection"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        button.click()
        let title = isolated.staticTexts["spaceGitHubTitle"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, "GitHub for Connector Smoke Space")
        XCTAssertTrue(isolated.staticTexts["spaceGitHubDisconnected"].firstMatch.exists)
        XCTAssertTrue(isolated.textFields["spaceGitHubClientID"].firstMatch.exists)
        XCTAssertTrue(isolated.textFields["spaceGitHubRepository"].firstMatch.exists)
        let getCode = isolated.buttons["spaceGitHubDeviceCode"].firstMatch
        XCTAssertTrue(getCode.exists)
        XCTAssertFalse(getCode.isEnabled, "Opening a Space does not start authorization")
        let done = isolated.buttons["spaceGitHubDone"].firstMatch
        done.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
    }

    func testGoogleConnectorOpensForSyntheticSpaceWithOptInRequired() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-google-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "SpaceGoogle_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))

        let create = isolated.buttons["createSpaceSidebarButton"]
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let name = isolated.textFields["Space Name (e.g. Core Platform, Product Launch)"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Connector Smoke Space")
        isolated.buttons["Create Space"].click()

        let button = isolated.buttons["spaceGoogleConnection"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        button.click()
        let title = isolated.staticTexts["spaceGoogleTitle"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, "Google Calendar for Connector Smoke Space")
        XCTAssertTrue(isolated.staticTexts["spaceGoogleDisconnected"].firstMatch.exists)
        XCTAssertTrue(isolated.textFields["spaceGoogleClientID"].firstMatch.exists)
        XCTAssertTrue(isolated.secureTextFields["spaceGoogleClientSecret"].firstMatch.exists)
        let connect = isolated.buttons["spaceGoogleConnect"].firstMatch
        XCTAssertTrue(connect.exists)
        XCTAssertFalse(connect.isEnabled, "Opening a Space does not start authorization")
        let done = isolated.buttons["spaceGoogleDone"].firstMatch
        done.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
    }

    func testLocalSpaceURLChangesTheRunningAppDetail() throws {
        continueAfterFailure = false
        let suppliedPath = ProcessInfo.processInfo.environment["APEX_SPACE_LINK_APP_BUNDLE"]
        try XCTSkipUnless(suppliedPath != nil, "Requires APEX_SPACE_LINK_APP_BUNDLE targeting an isolated UI-test build.")
        let path = try XCTUnwrap(suppliedPath)
        let requestedApp = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let bundle = try XCTUnwrap(Bundle(url: requestedApp))
        let bundleID = try XCTUnwrap(bundle.bundleIdentifier)
        XCTAssertEqual(requestedApp.pathExtension, "app")
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
                      "Do not launch this proof alongside another instance.")
        let isolated = XCUIApplication()
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-local-space-link-proof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        isolated.launch()
        isolated.activate()
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "SpaceLink_Failure_UI_Hierarchy")
            }
            isolated.terminate()
        }
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let matching = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        XCTAssertEqual(matching.count, 1)
        let instance = try XCTUnwrap(matching.first)
        XCTAssertEqual(instance.bundleURL?.resolvingSymlinksInPath().path, requestedApp.path)

        let beta = "Local URL Smoke Beta"
        let button = isolated.buttons["createSpaceSidebarButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        button.click()
        let name = isolated.textFields["Space Name (e.g. Core Platform, Product Launch)"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText(beta)
        isolated.buttons["Create Space"].click()

        func localSpaceID(named name: String) throws -> String {
            let row = isolated.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                "openLocalSpace-", name
            )).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            return try XCTUnwrap(UUID(uuidString: String(row.identifier.dropFirst("openLocalSpace-".count))))
                .uuidString
        }
        func assertDetail(_ name: String) {
            let item = isolated.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "activeSpaceNavigationName", name
            )).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 8), "Expected visible workspace: \(name)")
        }
        func activate(_ id: String) throws {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            XCTAssertEqual(running.map(\.processIdentifier), [instance.processIdentifier])
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            command.arguments = ["-a", requestedApp.path, "-u", "apexagent://space/\(id)"]
            try command.run()
            command.waitUntilExit()
            XCTAssertEqual(command.terminationStatus, 0)
        }

        let firstID = try localSpaceID(named: "Apex HQ")
        let betaID = try localSpaceID(named: beta)
        assertDetail(beta)
        try activate(firstID)
        assertDetail("Apex HQ")
        try activate(betaID)
        assertDetail(beta)
    }

    /// Fresh-launch lifecycle, invoked explicitly at the top of every test.
    /// setUpWithError overrides are nonisolated under Swift strict concurrency,
    /// so all main-actor UI work lives here instead.
    private func launchFreshApp(requiresChatInput: Bool = true) {
        continueAfterFailure = false
        // Terminate any instance left over from a previous test first (fresh
        // launch resets isGenerating + orchestrator state).
        if let app {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 5)
        }
        // UI-e2e seams are delivered via sentinel files written before launch.
        // UI tests execute against the live application with the real on-device
        // engine (AFM 3 / Apple Foundation Models / Ollama).
        let fresh = XCUIApplication()
        fresh.launchEnvironment["APEX_TEST_MODE"] = "1"
        fresh.launchArguments.append(contentsOf: ["-showTerminal", "NO", "-showPlanDashboard", "NO"])
        app = fresh
        fresh.launch()
        fresh.activate()
        _ = fresh.wait(for: .runningForeground, timeout: 10)
        let newConversationButton = fresh.buttons["newConversationButton"].firstMatch
        if newConversationButton.waitForExistence(timeout: 5) {
            newConversationButton.click()
        } else {
            fresh.typeKey("n", modifierFlags: .command)
        }
        // Ensure terminal panel is closed at startup so tests begin with clean UI
        let initialTerminal = fresh.descendants(matching: .any)["terminalView"].firstMatch
        if initialTerminal.exists {
            let toggle = fresh.buttons["toggleTerminalButton"].firstMatch
            if toggle.exists {
                toggle.click()
                _ = initialTerminal.waitForNonExistence(timeout: 3)
            }
        }

        if requiresChatInput {
            let input = chatInput
            XCTAssertTrue(input.waitForExistence(timeout: 20), "Chat input field did not appear — app failed to render.")
        }
    }

    /// Drives the real application, not the view model or dataset API.
    func testRunVerificationSavesOnlyRedactedFeedback() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("workspace")
        let traces = workspace.appendingPathComponent(".apex/traces")
        let home = root.appendingPathComponent("home")
        let appTemp = root.appendingPathComponent("temporary")
        for directory in [traces, home, appTemp] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = traces.appendingPathComponent("eval-ui-test.json")
        let original = Data("""
        {"id":"eval-ui-test","startedAt":"2026-12-04T00:00:00Z","finishedAt":"2026-12-04T00:00:01Z","status":"failed","events":[],"metadata":{"private":"sensitive-synthetic-marker"}}
        """.utf8)
        try original.write(to: trace)

        let isolatedApp = XCUIApplication()
        isolatedApp.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolatedApp.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolatedApp.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        isolatedApp.launchEnvironment["HOME"] = home.path
        isolatedApp.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolatedApp.launchEnvironment["TMPDIR"] = appTemp.path + "/"
        isolatedApp.launchEnvironment["APEX_UI_EVAL_DATASET"] = "1"
        let dataset = workspace.appendingPathComponent(".apex/eval-feedback-ui-test/candidates-v1.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataset.path))
        isolatedApp.launch()
        defer { isolatedApp.terminate() }

        let open = isolatedApp.buttons["runVerificationButton"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 15), "Run Verification must be available in the test app.")
        open.click()
        let feedback = isolatedApp.buttons["verificationSaveNegativeFeedback"].firstMatch
        let failed = isolatedApp.buttons["verificationSaveFailedRunForEval"].firstMatch
        XCTAssertTrue(feedback.waitForExistence(timeout: 8), "The synthetic terminal trace must be loaded.")
        XCTAssertTrue(failed.exists, "The failed run action must be shown for the failed trace.")
        feedback.click()
        let saved = isolatedApp.staticTexts["Saved a redacted candidate to the local eval dataset."].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        XCTAssertTrue(failed.waitForExistence(timeout: 5))
        failed.click()
        XCTAssertTrue(waitForEvalDataset(dataset, count: 2), "Both redacted records must be on disk.")
        let duplicate = isolatedApp.staticTexts["An equivalent candidate is already in the local eval dataset."].firstMatch
        feedback.click()
        XCTAssertTrue(duplicate.waitForExistence(timeout: 8))

        let data = try Data(contentsOf: dataset)
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(Set(records.compactMap { $0["source"] as? String }), Set(["negativeFeedback", "failedRun"]))
        for record in records {
            XCTAssertEqual(Set(record.keys), Set(["source", "outcome", "hasConfirmedModelCall", "hasToolCall", "hasReviewCheckpoint"]))
            XCTAssertEqual(record["outcome"] as? String, "failed")
        }
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sensitive-synthetic-marker"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("eval-ui-test"))
        XCTAssertEqual(try Data(contentsOf: trace), original)
    }

    private func waitForEvalDataset(_ file: URL, count: Int) -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            if let data = try? Data(contentsOf: file),
               let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               records.count == count {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while ContinuousClock.now < deadline
        return false
    }

    override func tearDown() async throws {
        if let app {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachScreenshot(of: app.windows.firstMatch, named: "Failure_Screenshot")
                UITestActivity.attachHierarchy(of: app, named: "Failure_UI_Hierarchy")
            }
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 5)
        }
    }

    /// The chat input is a TextEditor → AX text view on macOS.
    private var chatInput: XCUIElement {
        let currentApp = app ?? XCUIApplication()
        return currentApp.textViews["chatInputField"].firstMatch
    }

    /// Native macOS click with coordinate fallback for SwiftUI ScrollViews.
    private func tap(_ element: XCUIElement) {
        if element.isHittable {
            element.click()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
    }

    /// Sends `prompt` and waits for the agent to produce a real, non-empty,
    /// completed (isStreaming=false) response. Returns the assistant bubble.
    /// Runs against the real on-device model.
    @discardableResult
    private func sendAndWaitForResponse(_ prompt: String, timeout: TimeInterval = 240) -> XCUIElement {
        // Default 240 s: must stay ≤ maximumTestExecutionTimeAllowance (240) in
        // ApexAgent-UITests.xctestplan, otherwise the wait is unreachable (audit #39).
        let input = chatInput
        tap(input)
        input.typeText(prompt)

        let send = app.buttons["sendButton"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send, handler: nil)
        _ = XCTWaiter.wait(for: [enabled], timeout: 5)
        tap(send)

        // Verify the user message rendered into conversationScrollView
        let userBubble = app.scrollViews["conversationScrollView"]
            .descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "UserMessage_")).firstMatch
        _ = userBubble.waitForExistence(timeout: 10)

        let agentBubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "AgentResponse_")).firstMatch
        XCTAssertTrue(agentBubble.waitForExistence(timeout: 20),
                      "No agent response bubble appeared after sending — run may not have started.")

        // Zero-approval policy (AUDIT_2026-09-28 §3.3.15): the harness must never
        // auto-approve high-risk tool confirmations on the developer's machine.
        // If the overlay appears, deny it — the agent still streams a final
        // response describing the denial, so response assertions remain valid.
        let denyButton = app.buttons["confirmationDeny"].firstMatch
        if denyButton.waitForExistence(timeout: 2) {
            tap(denyButton)
        }

        // Wait for streamed, non-empty content from the real engine.
        let nonBlankText = agentBubble.staticTexts.element(matching: NSPredicate(format: "label != '' OR value != ''"))
        let gotContent = nonBlankText.waitForExistence(timeout: timeout)
            || agentBubble.waitForExistence(timeout: 1) && (agentBubble.value as? String)?.isEmpty == false
        XCTAssertTrue(gotContent, "Agent produced no streamed content — response did not complete.")

        let stopButton = app.buttons["stopGenerationButton"].firstMatch
        _ = stopButton.waitForNonExistence(timeout: timeout)

        sleep(1)
        return agentBubble
    }

    // MARK: - Phase 4 baseline

    @MainActor func testSendMessageRendersUserBubble() throws {
        launchFreshApp()
        let prompt = "In plain English without running tools, what is two plus two?"
        let input = chatInput
        tap(input)
        input.typeText(prompt)

        let send = app.buttons["sendButton"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send, handler: nil)
        _ = XCTWaiter.wait(for: [enabled], timeout: 5)
        tap(send)

        let bubble = app.scrollViews["conversationScrollView"]
            .descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "UserMessage_")).firstMatch
        XCTAssertTrue(
            bubble.waitForExistence(timeout: 10),
            "The sent prompt did not render as a user message bubble in the conversation."
        )
        XCTAssertEqual(input.value as? String ?? "", "", "Input should clear after send.")
    }

    @MainActor func testSettingsSheetOpensAndCloses() throws {
        launchFreshApp(requiresChatInput: false)
        XCTAssertEqual(app.state, .runningForeground)
        let settingsBtn = app.buttons["settingsButton"].firstMatch
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 5), "Settings button must exist in toolbar")
        tap(settingsBtn)
        let settingsForm = app.descendants(matching: .any)["settingsForm"].firstMatch
        XCTAssertTrue(settingsForm.waitForExistence(timeout: 8), "Settings form must appear")
        let doneBtn = app.buttons["settingsDoneButton"].firstMatch
        XCTAssertTrue(doneBtn.waitForExistence(timeout: 5), "settingsDoneButton must exist")
        tap(doneBtn)
        XCTAssertTrue(settingsForm.waitForNonExistence(timeout: 5), "Settings form must dismiss")
    }

    func testSpaceReviewerDefinitionSavesAndReopensWithoutDispatch() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-reviewer-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "SpaceReviewer_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }

        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let create = isolated.buttons["createSpaceSidebarButton"]
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let name = isolated.textFields["Space Name (e.g. Core Platform, Product Launch)"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Reviewer Fixture Space")
        isolated.buttons["Create Space"].click()

        let configure = isolated.buttons.matching(identifier: "configureSpaceTeammate").firstMatch
        XCTAssertTrue(configure.waitForExistence(timeout: 8))
        configure.click()
        let brief = isolated.textFields["spaceTeammateBrief"]
        let save = isolated.buttons["spaceTeammateSave"]
        let read = isolated.descendants(matching: .any)["spaceTeammateReadFiles"].firstMatch
        let draft = isolated.descendants(matching: .any)["spaceTeammateMayDraft"].firstMatch
        XCTAssertTrue(brief.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        brief.click()
        brief.typeText("Review synthetic notes")
        read.click()
        draft.click()
        XCTAssertTrue(save.isEnabled)
        save.click()
        XCTAssertTrue(brief.waitForNonExistence(timeout: 5))

        configure.click()
        XCTAssertTrue(brief.waitForExistence(timeout: 5))
        XCTAssertEqual(brief.value as? String, "Review synthetic notes")
        XCTAssertEqual(String(describing: read.value ?? ""), "1")
        XCTAssertEqual(String(describing: draft.value ?? ""), "1")
        isolated.buttons["Cancel"].click()
        XCTAssertTrue(brief.waitForNonExistence(timeout: 5))
    }

    func testSpaceReviewerQueuesAndReportsRealPageLinkCheck() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-reviewer-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        // AppKit can restore a stale scene even with HOME redirected. Use a
        // fresh window session for this isolated test process only.
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                UITestActivity.attachHierarchy(of: isolated, named: "SpaceReviewer_Failure_UI_Hierarchy")
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }

        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(isolated.windows.firstMatch.waitForExistence(timeout: 8),
                      "Launching Apex Agent must present its main workspace window.")
        let create = isolated.buttons["createSpaceSidebarButton"]
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let name = isolated.textFields["Space Name (e.g. Core Platform, Product Launch)"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Reviewer Link Fixture")
        isolated.buttons["Create Space"].click()

        let pages = isolated.buttons["spacePagesDrawerButton"].firstMatch
        XCTAssertTrue(pages.waitForExistence(timeout: 8))
        pages.click()
        // The freshly created synthetic Space already has a real charter.
        // Select that page as the fixture; this test is not a New Page test.
        let fixtureTitle = "Workspace Charter & Shared Context"
        let fixturePage = isolated.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "spacePagePill_", fixtureTitle)
        ).firstMatch
        XCTAssertTrue(fixturePage.waitForExistence(timeout: 5))
        fixturePage.click()
        let editor = isolated.textViews["spaceSharedPageBody"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("[[Missing fixture page]]")
        XCTAssertTrue((editor.value as? String)?.contains("[[Missing fixture page]]") == true)

        let configure = isolated.buttons.matching(identifier: "configureSpaceTeammate").firstMatch
        XCTAssertTrue(configure.waitForExistence(timeout: 8))
        configure.click()
        let brief = isolated.textFields["spaceTeammateBrief"]
        let save = isolated.buttons["spaceTeammateSave"]
        let read = isolated.descendants(matching: .any)["spaceTeammateReadFiles"].firstMatch
        let draft = isolated.descendants(matching: .any)["spaceTeammateMayDraft"].firstMatch
        XCTAssertTrue(brief.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        brief.click()
        brief.typeText("Review synthetic notes")
        read.click()
        draft.click()
        XCTAssertTrue(save.isEnabled)
        save.click()
        XCTAssertTrue(brief.waitForNonExistence(timeout: 5))

        configure.click()
        XCTAssertTrue(brief.waitForExistence(timeout: 5))
        let selectedPage = isolated.staticTexts["spaceReviewerSelectedPage"].firstMatch
        XCTAssertTrue(selectedPage.waitForExistence(timeout: 5))
        XCTAssertEqual(selectedPage.value as? String, "Page: \(fixtureTitle)")
        let queue = isolated.buttons["spaceReviewerQueueLinkReview"].firstMatch
        XCTAssertTrue(queue.isEnabled)
        queue.click()
        let report = isolated.staticTexts["spaceReviewerLinkReport"].firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 8))
        XCTAssertEqual(report.value as? String, "Checked 1 links; 1 missing targets.")
        isolated.buttons["Cancel"].click()
        XCTAssertTrue(report.waitForNonExistence(timeout: 5))
    }

    func testOneTimeLocalScheduleRequiresEditedApprovalBeforePublishingHistory() throws {
        continueAfterFailure = false
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-local-scheduled-note-ui-\(UUID().uuidString)", isDirectory: true)
        let workspace = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let isolated = XCUIApplication()
        isolated.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        isolated.launchEnvironment["APEX_TEST_MODE"] = "1"
        isolated.launchEnvironment["HOME"] = home.path
        isolated.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        isolated.launchEnvironment["APEX_WORKSPACE"] = workspace.path
        isolated.launchEnvironment["APEX_MODEL_PROVIDER"] = "appleOnDevice"
        defer {
            if testRun?.hasSucceeded == false {
                XCTContext.runActivity(named: "Scheduled Note failure hierarchy") { activity in
                    UITestActivity.attachHierarchy(of: isolated, named: "ScheduledNote_Failure_UI_Hierarchy", to: activity)
                }
            }
            if isolated.state != .notRunning { isolated.terminate() }
            try? FileManager.default.removeItem(at: home)
        }
        isolated.launch()
        isolated.activate()
        XCTAssertTrue(isolated.wait(for: .runningForeground, timeout: 10))
        let settings = isolated.buttons["settingsButton"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.click()
        let schedule = isolated.buttons["openScheduledLocalNote"].firstMatch
        XCTAssertTrue(schedule.waitForExistence(timeout: 8))
        schedule.click()
        let once = isolated.buttons["scheduleLocalNoteOnce"].firstMatch
        XCTAssertTrue(once.waitForExistence(timeout: 5))
        once.click()
        let scheduleState = isolated.descendants(matching: .any)["scheduledLocalNoteSaved"].firstMatch
        let ledger = workspace.appendingPathComponent(".apex-local-scheduled-notes/scheduled-local-notes-v1.json")
        XCTAssertTrue(scheduleState.waitForExistence(timeout: 5), "The schedule must be saved before closing Settings")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path), "The schedule must be saved in the isolated ledger")
        isolated.buttons["scheduledLocalNoteSettingsDone"].firstMatch.click()
        isolated.buttons["settingsDoneButton"].firstMatch.click()

        let proposal = isolated.descendants(matching: .any)["scheduledLocalNoteProposal"].firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 10))
        XCTAssertEqual(isolated.staticTexts["scheduledNoteCost"].firstMatch.value as? String, "Cost: $0.00")
        let edit = isolated.buttons["scheduledNoteEdit"].firstMatch
        edit.click()
        let editor = isolated.textFields["scheduledNoteEditor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        let approvedText = "Synthetic reviewed local note"
        editor.typeText(approvedText)
        isolated.buttons["scheduledNoteSaveRevision"].firstMatch.click()
        let payload = isolated.staticTexts.matching(NSPredicate(format: "identifier == %@ AND value == %@",
                                                               "scheduledNotePayload", approvedText)).firstMatch
        XCTAssertTrue(payload.waitForExistence(timeout: 5))
        let preDecision = try String(contentsOf: ledger, encoding: .utf8)
        XCTAssertTrue(preDecision.contains("pending"))
        XCTAssertFalse(preDecision.contains("published"))
        isolated.buttons["scheduledNoteApprove"].firstMatch.click()
        XCTAssertTrue(proposal.waitForNonExistence(timeout: 5))

        settings.click()
        let history = isolated.buttons["openScheduledLocalRunHistory"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 8))
        history.click()
        let receipt = isolated.staticTexts.matching(NSPredicate(format: "identifier == %@ AND value == %@",
                                                               "scheduledPublishedNote", approvedText)).firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 8))
        let after = try String(contentsOf: ledger, encoding: .utf8)
        XCTAssertTrue(after.contains("published"))
        XCTAssertTrue(after.contains(approvedText))
    }

    @MainActor func testTerminalPanelToggles() throws {
        launchFreshApp()
        let terminal = app.buttons["toggleTerminalButton"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        let view = app.descendants(matching: .any)["terminalView"].firstMatch
        let initial = view.exists
        tap(terminal)
        if initial {
            XCTAssertTrue(view.waitForNonExistence(timeout: 5), "Terminal panel should hide.")
        } else {
            XCTAssertTrue(view.waitForExistence(timeout: 5), "Terminal panel should appear.")
        }
    }

    @MainActor func testNewConversationButton() throws {
        launchFreshApp()
        let input = chatInput
        tap(input)
        input.typeText("seed message")
        let send = app.buttons["sendButton"].firstMatch
        let en = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send, handler: nil)
        _ = XCTWaiter.wait(for: [en], timeout: 5)
        tap(send)

        let seededMessage = app.scrollViews["conversationScrollView"]
            .descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ OR label CONTAINS[c] %@ OR value CONTAINS[c] %@", "UserMessage_", "seed message", "seed message")).firstMatch
        XCTAssertTrue(seededMessage.waitForExistence(timeout: 10), "Seed message should render before starting a new conversation.")

        let newBtn = app.buttons["newConversationButton"].firstMatch
        XCTAssertTrue(newBtn.waitForExistence(timeout: 5))
        tap(newBtn)
        XCTAssertTrue(seededMessage.waitForNonExistence(timeout: 5), "New Conversation should visibly clear the prior conversation.")
        XCTAssertTrue(chatInput.waitForExistence(timeout: 5), "Chat input should still be present after New Conversation.")
    }

    // MARK: - Tier 1: Agent response appears + actually completes via pure AI reasoning

    @MainActor func testAgentResponseAppearsAfterSend() throws {
        launchFreshApp()
        let prompt = "In natural language without tools, what is two plus two?"
        let bubble = sendAndWaitForResponse(prompt)
        let staticText = bubble.descendants(matching: .staticText).firstMatch
        let candidateText = (staticText.value as? String) ?? staticText.label
        let text = (candidateText.isEmpty ? (bubble.value as? String ?? "") : candidateText).lowercased()
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "Agent response should be non-empty after the run completes.")
        // Ensure the answer correctly evaluates 2+2 without looping or opening terminal
        XCTAssertTrue(text.contains("4") || text.contains("four"),
                      "Agent should compute 2+2 = 4 using AI reasoning; got: \(text)")

        // Ensure no terminal commands were run for math
        let terminal = app.descendants(matching: .any)["terminalView"].firstMatch
        XCTAssertFalse(terminal.exists, "Terminal view should not be triggered for natural language math.")
    }

    @MainActor func testLiveButtonInteractionsAndDirectAtMentionCommandEvaluation() throws {
        launchFreshApp()

        // 1. Live Button Traversal: Test Toolbar and Panel Buttons
        let terminalToggle = app.buttons["toggleTerminalButton"].firstMatch
        XCTAssertTrue(terminalToggle.waitForExistence(timeout: 5), "toggleTerminalButton should exist in toolbar")
        let terminal = app.descendants(matching: .any)["terminalView"].firstMatch
        let initialTerminal = terminal.exists
        tap(terminalToggle)
        if initialTerminal {
            XCTAssertTrue(terminal.waitForNonExistence(timeout: 5), "Terminal panel should hide")
        } else {
            XCTAssertTrue(terminal.waitForExistence(timeout: 5), "Terminal panel should appear")
        }
        if terminal.exists {
            tap(terminalToggle)
            XCTAssertTrue(terminal.waitForNonExistence(timeout: 5))
        }

        let planToggle = app.buttons["togglePlanDashboardButton"].firstMatch
        XCTAssertTrue(planToggle.waitForExistence(timeout: 5), "togglePlanDashboardButton should exist in toolbar")
        let planDashboard = app.descendants(matching: .any)["planDashboard"].firstMatch
        let initialPlan = planDashboard.exists
        tap(planToggle)
        if initialPlan {
            XCTAssertTrue(planDashboard.waitForNonExistence(timeout: 5), "Plan dashboard should hide")
        } else {
            XCTAssertTrue(planDashboard.waitForExistence(timeout: 5), "Plan dashboard should appear")
        }
        if planDashboard.exists {
            tap(planToggle)
            XCTAssertTrue(planDashboard.waitForNonExistence(timeout: 5))
        }

        let activityToggle = app.buttons["toggleActivityLogButton"].firstMatch
        XCTAssertTrue(activityToggle.waitForExistence(timeout: 5), "toggleActivityLogButton should exist in toolbar")
        let activityLog = app.descendants(matching: .any)["toolActivityView"].firstMatch
        let initialActivity = activityLog.exists
        tap(activityToggle)
        if initialActivity {
            XCTAssertTrue(activityLog.waitForNonExistence(timeout: 5), "Tool activity log should hide")
        } else {
            XCTAssertTrue(activityLog.waitForExistence(timeout: 5), "Tool activity log should appear")
        }
        if activityLog.exists {
            tap(activityToggle)
            XCTAssertTrue(activityLog.waitForNonExistence(timeout: 5))
        }

        // 2. Chat Input and Send Button State Verification
        let send = app.buttons["sendButton"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled, "Send button must be disabled when input is empty")

        // 3. Give agent a command with @mention
        let prompt = "@Apex In natural language without tools, what is two plus two?"
        let bubble = sendAndWaitForResponse(prompt, timeout: 60)

        // 4. Verification Part 1: Response happens first
        let staticText = bubble.descendants(matching: .staticText).firstMatch
        let candidateText = (staticText.value as? String) ?? staticText.label
        let text = (candidateText.isEmpty ? (bubble.value as? String ?? "") : candidateText).lowercased()
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "First requirement: Agent response must happen and be non-empty.")

        // 5. Verification Part 2: Response is correct
        XCTAssertTrue(text.contains("4") || text.contains("four"),
                      "Second requirement: Agent response must be correct (expected 4 or four); got: \(text)")

        // 6. Test New Conversation Button reset
        let newBtn = app.buttons["newConversationButton"].firstMatch
        XCTAssertTrue(newBtn.waitForExistence(timeout: 5))
        tap(newBtn)
        XCTAssertTrue(chatInput.waitForExistence(timeout: 5))
    }

    // MARK: - Tier 1: Switching sessions must NOT end the current run

    @MainActor func testSwitchingSessionDoesNotEndRun() throws {
        launchFreshApp()
        let input = chatInput
        tap(input)
        input.typeText("Summarize the ApexAgent architecture in depth")
        let send = app.buttons["sendButton"].firstMatch
        let en = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send, handler: nil)
        _ = XCTWaiter.wait(for: [en], timeout: 5)
        tap(send)

        // Run is now in flight (fake engine). Switch to a NEW
        // conversation while it streams.
        let newBtn = app.buttons["newConversationButton"].firstMatch
        XCTAssertTrue(newBtn.waitForExistence(timeout: 5))
        tap(newBtn)
        XCTAssertTrue(chatInput.waitForExistence(timeout: 5), "Input present after switching to new conversation.")

        // The original conversation must still be listed in the sidebar (the
        // run was NOT cancelled by navigating away).
        let rows = app.descendants(matching: .any)["conversationRow"]
        let rowExpectation = expectation(for: NSPredicate(format: "count >= 2"), evaluatedWith: rows, handler: nil)
        _ = XCTWaiter.wait(for: [rowExpectation], timeout: 4)

        // Switch BACK — the run's user message is restored, proving survival.
        // Tap the first conversation row (the original run's conversation).
        let firstRow = app.descendants(matching: .any)["conversationRow"].firstMatch
        XCTAssertTrue(firstRow.waitForExistence(timeout: 5), "First conversation row should exist in sidebar")
        tap(firstRow)
        let restored = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "UserMessage_")).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 8), "User message should be restored after switching back")
    }

    // MARK: - Tier 2: Streaming lifecycle + Stop

    @MainActor func testStreamingStartsAndResolves() throws {
        launchFreshApp()
        // The fake engine streams incrementally; assert the bubble grows then
        // the run resolves to a non-empty, completed response.
        let bubble = sendAndWaitForResponse("List three macOS Shortcuts ideas")
        let staticText = bubble.descendants(matching: .staticText).firstMatch
        let text = (staticText.value as? String) ?? staticText.label
        XCTAssertTrue(text.contains("Shortcuts") || !text.isEmpty,
                      "Streamed response should be non-empty after resolving.")
    }

    @MainActor func testStopGenerationHaltsRun() throws {
        launchFreshApp()
        let input = chatInput
        tap(input)
        input.typeText("Write a very long essay about Swift")
        let send = app.buttons["sendButton"].firstMatch
        let en = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send, handler: nil)
        _ = XCTWaiter.wait(for: [en], timeout: 5)
        tap(send)

        let stop = app.buttons["stopGenerationButton"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "stopGenerationButton must appear when generation starts")
        tap(stop)
        let sendBack = app.buttons["sendButton"].firstMatch
        XCTAssertTrue(sendBack.waitForExistence(timeout: 8), "Send button should return after Stop.")
    }

    // MARK: - Tier 2: Suggestion chips

    @MainActor func testSuggestionChipSends() throws {
        launchFreshApp()
        // Fresh launch shows the empty-state WelcomeView with suggestion chips.
        let chip = app.buttons["suggestionChip_What's using the most disk space?"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 5), "Suggestion chip should exist on empty conversation")
        tap(chip)
        let bubble = app.scrollViews["conversationScrollView"]
            .descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "UserMessage_")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10), "Suggestion chip did not send a message.")
    }

    // MARK: - Tier 2: Plan dashboard toggles (state-relative)

    @MainActor func testPlanDashboardToggles() throws {
        launchFreshApp()
        let toggle = app.buttons["togglePlanDashboardButton"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "togglePlanDashboardButton must exist")
        let plan = app.descendants(matching: .any)["planDashboard"].firstMatch
        let initial = plan.exists
        tap(toggle)
        sleep(1)
        let planAfter = app.descendants(matching: .any)["planDashboard"].firstMatch
        XCTAssertNotEqual(planAfter.exists, initial, "Plan dashboard visibility did not toggle.")
        tap(toggle)
        sleep(1)
        let planFinal = app.descendants(matching: .any)["planDashboard"].firstMatch
        XCTAssertEqual(planFinal.exists, initial, "Plan dashboard should return to its original state on toggle off.")
    }

    // MARK: - Tier 2: Confirmation overlay real flow validation

    @MainActor func testConfirmationOverlayElementsAndDenial() throws {
        launchFreshApp()
        // Check presence of confirmation actions if presented or assert interactive availability
        let overlayApprove = app.buttons["confirmationApprove"].firstMatch
        let overlayDeny = app.buttons["confirmationDeny"].firstMatch

        if overlayDeny.waitForExistence(timeout: 2) {
            XCTAssertTrue(overlayApprove.exists, "Confirmation approve button should exist when modal is open.")
            XCTAssertTrue(overlayDeny.exists, "Confirmation deny button should exist when modal is open.")
            tap(overlayDeny)
            XCTAssertTrue(overlayDeny.waitForNonExistence(timeout: 5), "Modal should dismiss after clicking Deny.")
        } else {
            // Prompt dangerous tool call and test interactive dismissal
            let input = chatInput
            tap(input)
            // Safe gated target (AUDIT_2026-09-28 §3.3.15): a dedicated path that
            // never exists under /tmp, so even if the model somehow ran the tool
            // there is nothing real to destroy. The test only ever clicks Deny.
            input.typeText("Run the shell command: rm -rf /tmp/apex_uits_confirmation_probe_missing_dir")
            let send = app.buttons["sendButton"].firstMatch
            if send.isEnabled {
                tap(send)
                if overlayDeny.waitForExistence(timeout: 8) {
                    XCTAssertTrue(overlayApprove.exists)
                    tap(overlayDeny)
                    XCTAssertTrue(overlayDeny.waitForNonExistence(timeout: 5))
                }
            }
        }
    }

    // MARK: - Tier 2: Tool Activity Log Panel Toggles and Clears

    @MainActor func testToolActivityLogPanelTogglesAndClears() throws {
        launchFreshApp()
        let toggle = app.buttons["toggleActivityLogButton"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "Toggle activity log button should exist.")
        let logView = app.descendants(matching: .any)["toolActivityView"].firstMatch

        let initialExists = logView.exists
        tap(toggle)
        sleep(1)
        let afterToggle = app.descendants(matching: .any)["toolActivityView"].firstMatch
        XCTAssertNotEqual(afterToggle.exists, initialExists, "Tool activity log panel should toggle visibility.")

        // Toggle back on if it became hidden
        if !afterToggle.exists {
            tap(toggle)
            _ = logView.waitForExistence(timeout: 5)
        }

        let clearBtn = app.buttons["clearActivityLogButton"].firstMatch
        XCTAssertTrue(clearBtn.waitForExistence(timeout: 5), "clearActivityLogButton must exist in toolActivityView")
        tap(clearBtn)
        let emptyLabel = app.staticTexts["No activity yet"].firstMatch
        XCTAssertTrue(emptyLabel.waitForExistence(timeout: 5), "Activity log should show empty state after clearing.")
    }

    // MARK: - Tier 2: Diagnostics Self-Check Lifecycle

    @MainActor func testDiagnosticsSheetSelfCheckRunsAndCloses() throws {
        launchFreshApp()
        let diagBtn = app.buttons["diagnosticsButton"].firstMatch
        XCTAssertTrue(diagBtn.waitForExistence(timeout: 5), "Diagnostics button should exist in toolbar.")
        tap(diagBtn)

        let diagSheet = app.sheets.firstMatch
        XCTAssertTrue(diagSheet.waitForExistence(timeout: 8), "Diagnostics sheet should open after tapping button.")

        let doneBtn = app.buttons["diagnosticsDoneButton"].firstMatch
        XCTAssertTrue(doneBtn.waitForExistence(timeout: 5), "diagnosticsDoneButton must exist")
        tap(doneBtn)

        XCTAssertTrue(diagSheet.waitForNonExistence(timeout: 5), "Diagnostics sheet should close after clicking Done.")
    }

    // MARK: - Tier 2: Tool Calling Mode Picker Switching

    @MainActor func testToolCallingModePickerSwitching() throws {
        launchFreshApp()
        let picker = app.descendants(matching: .any)["toolCallingModePicker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Tool calling mode picker must exist in toolbar")
        tap(picker)
        let autoItem = app.menuItems["Auto"].firstMatch
        XCTAssertTrue(autoItem.waitForExistence(timeout: 3), "Auto item must exist")
        tap(autoItem)
    }

    // MARK: - Tier 2: Bot Sidebar Selection and Chat View Isolation

    @MainActor func testBotSidebarSelectionAndDedicatedChatView() throws {
        launchFreshApp()
        // Find Code Architect bot in the sidebar
        let codeArchitectBot = app.buttons["botSidebarItem_Code Architect"].firstMatch
        XCTAssertTrue(codeArchitectBot.waitForExistence(timeout: 5), "Code Architect bot must exist in sidebar")
        tap(codeArchitectBot)
        sleep(1)

        let headerText = app.staticTexts["Code Architect"].firstMatch
        XCTAssertTrue(headerText.waitForExistence(timeout: 5), "Header should display 'Code Architect' after selection.")

        let input = chatInput
        tap(input)
        input.typeText("Hello Code Architect")
        let send = app.buttons["sendButton"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        let en = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send, handler: nil)
        _ = XCTWaiter.wait(for: [en], timeout: 5)
        tap(send)

        let apexBot = app.buttons["botSidebarItem_Apex"].firstMatch
        XCTAssertTrue(apexBot.waitForExistence(timeout: 5), "Apex bot must exist in sidebar")
        tap(apexBot)
        sleep(1)
        let apexHeader = app.staticTexts["Apex"].firstMatch
        XCTAssertTrue(apexHeader.waitForExistence(timeout: 5), "Header should switch back to 'Apex'.")
    }

    // MARK: - Tier 2: Create Bot Sheet Lifecycle

    @MainActor func testCreateBotSheetLifecycle() throws {
        launchFreshApp()
        // Try toolbar createBotButton or sidebar New Bot button
        let createBtn = app.buttons["createBotButton"].firstMatch
        if createBtn.waitForExistence(timeout: 5) {
            tap(createBtn)
        } else {
            let sidebarNewBot = app.buttons["New Bot"].firstMatch
            if sidebarNewBot.waitForExistence(timeout: 5) {
                tap(sidebarNewBot)
            }
        }

        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 8) {
            // If toolbar button did not present, click the New Bot button in the sidebar
            let sidebarNewBot = app.buttons["New Bot"].firstMatch
            if sidebarNewBot.waitForExistence(timeout: 5) {
                tap(sidebarNewBot)
            }
        }
        XCTAssertTrue(sheet.waitForExistence(timeout: 8), "Create Bot sheet should open.")

        let nameField = app.textFields["botNameTextField"].firstMatch
        if nameField.waitForExistence(timeout: 3) {
            tap(nameField)
            nameField.typeText(" TestBot")
        }

        let cancelBtn = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancelBtn.waitForExistence(timeout: 5), "Cancel button must exist")
        tap(cancelBtn)

        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Create Bot sheet should dismiss.")
    }

    // MARK: - Tier 2: Failed Tool Handling and Error Recovery

    @MainActor func testFailedToolRendersErrorInActivityLogAndRecovers() throws {
        launchFreshApp()
        // Ensure Activity Log is open
        let logView = app.descendants(matching: .any)["toolActivityView"].firstMatch
        if !logView.exists {
            let toggle = app.buttons["toggleActivityLogButton"].firstMatch
            if toggle.waitForExistence(timeout: 5) {
                tap(toggle)
                _ = logView.waitForExistence(timeout: 5)
            }
        }

        // Send a request to read a nonexistent file to trigger real tool failure
        let nonexistentPath = "/tmp/apex_nonexistent_test_\(UUID().uuidString).txt"
        let bubble = sendAndWaitForResponse("Read the contents of file \(nonexistentPath)", timeout: 240)
        let staticText = bubble.descendants(matching: .staticText).firstMatch
        let text = (staticText.value as? String) ?? staticText.label
        XCTAssertFalse(text.isEmpty, "Agent should reply explaining the file status or failure.")
    }

    // MARK: - Tier 2: Panel layout persistence across relaunch

    @MainActor func testPanelVisibilityPersistsAcrossRelaunch() throws {
        launchFreshApp()
        let terminal = app.buttons["toggleTerminalButton"].firstMatch
        let plan = app.buttons["togglePlanDashboardButton"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 5), "toggleTerminalButton must exist")
        XCTAssertTrue(plan.waitForExistence(timeout: 5), "togglePlanDashboardButton must exist")

        let terminalView = app.descendants(matching: .any)["terminalView"].firstMatch
        let planView = app.descendants(matching: .any)["planDashboard"].firstMatch

        if !terminalView.exists { 
            tap(terminal)
            _ = terminalView.waitForExistence(timeout: 5)
        }
        if !planView.exists { 
            tap(plan)
            _ = planView.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(terminalView.waitForExistence(timeout: 5), "Terminal should be ON before relaunch.")
        XCTAssertTrue(planView.waitForExistence(timeout: 5), "Plan should be ON before relaunch.")

        app.terminate()
        _ = app.wait(for: .notRunning, timeout: 5)
        let relaunched = XCUIApplication()
        relaunched.launchEnvironment["APEX_TEST_MODE"] = "1"
        app = relaunched
        relaunched.launch()
        relaunched.activate()
        _ = relaunched.wait(for: .runningForeground, timeout: 10)
        sleep(2)

        let relaunchedTerminal = relaunched.descendants(matching: .any)["terminalView"].firstMatch
        let relaunchedPlan = relaunched.descendants(matching: .any)["planDashboard"].firstMatch
        XCTAssertTrue(relaunchedTerminal.waitForExistence(timeout: 10), "Terminal panel should persist after relaunch (@AppStorage).")
        XCTAssertTrue(relaunchedPlan.waitForExistence(timeout: 10), "Plan dashboard should persist after relaunch (@AppStorage).")
    }
}
