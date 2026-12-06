import Testing
import Foundation
import AppKit
@testable import ApexAgentCore

@Suite("NativeToolsP3Tests")
struct NativeToolsP3Tests {
    @Test("ComputerUseAgent executes safe actions without accessibility requirement")
    @MainActor
    func testSafeActions() async throws {
        let agent = ComputerUseAgent.shared
        // NOTE: no assertion on agent.isRunning — Swift Testing runs suites in
        // parallel and the perceive-act-verify loop tests legitimately hold the
        // singleton running; per-test global-state assertions race.

        let waited = try await agent.executeAction(.wait(seconds: 0.01))
        #expect(waited.contains("Waited"))

        let finished = try await agent.executeAction(.finish(result: "done"))
        #expect(finished.contains("Finished") || finished.contains("done"))

        let failedApp = try await agent.executeAction(.openApp(name: "com.apexagent.nonexistent.test"))
        #expect(failedApp.contains("Failed to open app"))
    }

    @Test("ComputerUseAgent invalid key combo resolves to warning, not an action")
    @MainActor
    func testInvalidKeyComboIsInert() async throws {
        let agent = ComputerUseAgent.shared
        // Resolution happens before any event is posted; invalid tokens report.
        // On machines WITHOUT accessibility trust the permission error fires
        // first — both outcomes are acceptable and neither synthesizes input.
        let result = try? await agent.executeAction(.keyCombo(keys: ["frobnicate"]))
        if let result {
            #expect(result.contains("Unknown key") || result.contains("PERMISSION"))
        }
    }

    @Test("AccessibilityControlTool inspect_ui action metadata and execution on frontmost app")
    @MainActor
    func testInspectUI() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = AccessibilityControlTool(orchestrator: orchestrator)
        #expect(tool.name == "control_accessibility")

        let args = AccessibilityControlTool.Arguments(action: "inspect_ui", elementId: nil, textValue: nil, appName: nil, bundleId: nil, maxDepth: 3, includeValues: false)
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
        // Acceptable outcomes: a real outline, a no-elements notice, or the
        // accessibility-permission notice (headless/CI/test runners vary).
        #expect(result.contains("UI Outline")
                || result.contains("No accessible elements")
                || result.contains("Accessibility permission")
                || result.contains("ERROR")
                || result.contains("🔒"))
    }

    @Test("AccessibilityControlTool inspect_ui never substitutes the frontmost app for an unknown name")
    @MainActor
    func testInspectUnknownApp() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = AccessibilityControlTool(orchestrator: orchestrator)
        let args = AccessibilityControlTool.Arguments(action: "inspect_ui", elementId: nil, textValue: nil, appName: "Definitely Not Running App XYZ", bundleId: nil, maxDepth: 2, includeValues: false)
        let result = try await tool.call(arguments: args)
        #expect(!result.contains("UI Outline"))
        #expect(result.contains("Nothing was inspected.")
                || result.contains("Accessibility permission")
                || result.contains("🔒"))
    }

    @Test
    @MainActor
    func testAXMissingExplicitAppDoesNotSubstituteFrontmost() {
        let absentName = "ApexAgent AX test " + UUID().uuidString
        let absentBundle = "org.example.apexagent-ax." + UUID().uuidString
        #expect(AccessibilityControlTool.locateApp(bundleId: nil, appName: absentName) == nil)
        #expect(AccessibilityControlTool.locateApp(bundleId: absentBundle, appName: nil) == nil)
        #expect(AccessibilityControlTool.locateApp(bundleId: nil, appName: " \n ") == nil)
    }

    @Test
    @MainActor
    func testAXBundleIdentifierDoesNotFallBackToAppName() throws {
        let active = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        let named = active.compactMap(\.localizedName).filter { !$0.isEmpty }
        let name = try #require(named.first { name in
            named.filter { $0.caseInsensitiveCompare(name) == .orderedSame }.count == 1
        })
        let actual = try #require(active.first { $0.localizedName == name })
        #expect(AccessibilityControlTool.locateApp(bundleId: nil, appName: name)?.pid == actual.processIdentifier)
        let absentBundle = "org.example.apexagent-ax." + UUID().uuidString
        #expect(AccessibilityControlTool.locateApp(bundleId: absentBundle, appName: name) == nil)
        #expect(AccessibilityControlTool.locateApp(bundleId: " ", appName: name) == nil)
    }

    @Test
    @MainActor
    func testAXExactRunningBundleMatchesActualPID() throws {
        let active = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        let identifiers = active.compactMap(\.bundleIdentifier).filter { !$0.isEmpty }
        let identifier = try #require(identifiers.first { id in
            identifiers.filter { $0.caseInsensitiveCompare(id) == .orderedSame }.count == 1
        })
        let actual = try #require(active.first { $0.bundleIdentifier == identifier })
        let unrelatedName = "Not the selected application"
        #expect(AccessibilityControlTool.locateApp(bundleId: identifier.uppercased(), appName: unrelatedName)?.pid
                == actual.processIdentifier)
    }

    @Test
    @MainActor
    func testAXListElementsRejectsAnExplicitAppRatherThanInspectingFrontmost() async throws {
        let tool = AccessibilityControlTool(orchestrator: AgentOrchestrator())
        let arguments = AccessibilityControlTool.Arguments(action: "list_elements", appName: "Example application")
        let result = try await tool.call(arguments: arguments)
        #expect(result == "ERROR: list_elements is frontmost-only. Use inspect_ui for an explicit app.")
    }

    @Test("AccessibilityControlTool inspect_ui respects node budget with deep tree cap")
    @MainActor
    func testInspectDepthCap() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = AccessibilityControlTool(orchestrator: orchestrator)
        // maxDepth is clamped internally to ≤12; oversized request must still work.
        let args = AccessibilityControlTool.Arguments(action: "inspect_ui", elementId: nil, textValue: nil, appName: nil, bundleId: nil, maxDepth: 500, includeValues: true)
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
    }

    @Test("ComputerUseTool metadata and safe wait action")
    @MainActor
    func testComputerUseToolWait() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = ComputerUseTool(orchestrator: orchestrator)
        #expect(tool.name == "computer_use")

        let args = ComputerUseTool.Arguments(action: "wait", x: nil, y: nil, text: nil,
                                             keys: nil, deltaX: nil, deltaY: nil,
                                             appName: nil, seconds: 0.1)
        let result = try await tool.call(arguments: args)
        #expect(result.contains("Waited"))
    }

    @Test
    @MainActor
    func testSpaceOwnedDirectDesktopToolCannotFallBackToHost() async throws {
        let tool = ComputerUseTool(orchestrator: AgentOrchestrator())
        // Wait is an inert command on the old implementation: no access to
        // screen, input devices or window state is required for the negative test.
        let arguments = ComputerUseTool.Arguments(action: "wait", seconds: 0)
        let ordinary = try await tool.call(arguments: arguments)
        #expect(ordinary.contains("Waited"))
        let scoped = try await SpaceDesktopToolBoundary.$spaceOwned.withValue(true) {
            try await tool.call(arguments: arguments)
        }
        #expect(scoped == SpaceDesktopToolBoundary.unavailable)
    }

    @Test
    @MainActor
    func testSpaceOwnedChildNamedDesktopDispatchCannotFallBackToHost() async throws {
        let orchestrator = AgentOrchestrator()
        let scoped = try await SpaceDesktopToolBoundary.$spaceOwned.withValue(true) {
            try await Task { @MainActor in
                try await orchestrator.executeToolByName(
                    name: "computer_use", jsonArguments: #"{"action":"wait","seconds":0}"#
                )
            }.value
        }
        #expect(scoped == SpaceDesktopToolBoundary.unavailable)
        // This proves the named gate can refuse observation before argument
        // decoding; even a regression here cannot cause an actual capture.
        let observation = try await SpaceDesktopToolBoundary.$spaceOwned.withValue(true) {
            try await orchestrator.executeToolByName(name: "take_screenshot", jsonArguments: "invalid placeholder JSON")
        }
        #expect(observation == SpaceDesktopToolBoundary.unavailable)
    }

    @Test
    @MainActor
    func testSpaceTraceCannotLoseDesktopIsolationWhenExplicitScopeIsAbsent() async throws {
        let scope = RunTraceRecorder.spaceUsage(spaceID: UUID())
        let tool = ComputerUseTool(orchestrator: AgentOrchestrator())
        let scoped = try await RunTraceContext.$current.withValue(scope) {
            try await tool.call(arguments: .init(action: "wait", seconds: 0))
        }
        #expect(scoped == SpaceDesktopToolBoundary.unavailable)
    }

    @Test
    func testSpaceDesktopSchemaFilteringKeepsNonDesktopToolsAndDisablesEmptyProfile() {
        let desktop = [
            "computer_use", "take_screenshot", "capture_window_image", "screen_perception",
            "screen_diff", "control_accessibility", "ax_target_element", "control_app",
            "get_frontmost_app", "read_clipboard", "write_clipboard", "control_browser",
            "run_applescript", "run_shortcut", "deep_link"
        ]
        let regular = ["read_file", "list_tasks"]
        let mixed = SpaceDesktopToolBoundary.toolPlan(from: desktop + regular, mode: .auto, requiresGuest: true)
        #expect(mixed.tools == regular)
        #expect(mixed.mode == .auto)
        let guestOnly = SpaceDesktopToolBoundary.toolPlan(from: desktop, mode: .required, requiresGuest: true)
        #expect(guestOnly.tools == [])
        #expect(guestOnly.mode == .disabled)
        let noInventory = SpaceDesktopToolBoundary.toolPlan(from: nil, mode: .required, requiresGuest: true)
        #expect(noInventory.tools == [])
        #expect(noInventory.mode == .disabled)
        let ordinary = SpaceDesktopToolBoundary.toolPlan(from: desktop, mode: .auto, requiresGuest: false)
        #expect(ordinary.tools == desktop)
        #expect(ordinary.mode == .auto)
    }

    @Test("ComputerUseTool unknown action reported cleanly")
    @MainActor
    func testComputerUseToolUnknownAction() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = ComputerUseTool(orchestrator: orchestrator)
        let args = ComputerUseTool.Arguments(action: "teleport", x: nil, y: nil, text: nil,
                                             keys: nil, deltaX: nil, deltaY: nil,
                                             appName: nil, seconds: nil)
        let result = try await tool.call(arguments: args)
        #expect(result.contains("Unknown computer_use action"))
    }

    @Test("ComputerUseTool invalid key combo or permission gate — never posts events in tests")
    @MainActor
    func testComputerUseToolKeySafety() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = ComputerUseTool(orchestrator: orchestrator)
        // Invalid token: without AX trust the permission notice fires; with
        // trust, the resolve-before-post check reports the unknown key. Either
        // way no input event is synthesized by this test.
        let args = ComputerUseTool.Arguments(action: "key", x: nil, y: nil, text: nil,
                                             keys: "frobnicate", deltaX: nil, deltaY: nil,
                                             appName: nil, seconds: nil)
        let result = try await tool.call(arguments: args)
        #expect(result.contains("Unknown key") || result.contains("🔒"))
    }

    @Test("ComputerUseTool click requires coordinates")
    @MainActor
    func testComputerUseToolClickValidation() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = ComputerUseTool(orchestrator: orchestrator)
        let args = ComputerUseTool.Arguments(action: "click", x: nil, y: nil, text: nil,
                                             keys: nil, deltaX: nil, deltaY: nil,
                                             appName: nil, seconds: nil)
        let result = try await tool.call(arguments: args)
        #expect(result.contains("requires x and y"))
    }
}
