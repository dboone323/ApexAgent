import Testing
import Foundation
import EventKit
@testable import ApexAgentCore

@Suite("NativeToolsP1Tests")
struct NativeToolsP1Tests {
    @Test
    @MainActor
    func testSpaceMailToolRefusesNativeOwnerAccount() async throws {
        let tool = MailAutomationTool(orchestrator: AgentOrchestrator())
        // Invalid action keeps both baseline and fixed runs out of Mail.app.
        let arguments = MailAutomationTool.Arguments(action: "unsupported_fixture_action")
        let ordinary = try await tool.call(arguments: arguments)
        #expect(ordinary.contains("Unsupported action"))
        let scoped = try await SpaceAccountToolBoundary.$spaceOwned.withValue(true) {
            try await tool.call(arguments: arguments)
        }
        #expect(scoped == SpaceAccountToolBoundary.unavailable)
    }

    @Test
    @MainActor
    func testSpaceCalendarAndRemindersRefuseBeforeHostPermission() async throws {
        let contacts = ContactsOptInManager.shared
        // Fail before calling the original tools if the test's TCC-free lane
        // isn't active. Never obtain or change the owner's permission in a test.
        try #require(contacts.isTestMode)
        try #require(!contacts.isOptedIn)
        let orchestrator = AgentOrchestrator()
        let results = try await SpaceAccountToolBoundary.$spaceOwned.withValue(true) {
            let calendar = try await CalendarTool(orchestrator: orchestrator).call(arguments: .init(action: "invalid_fixture_action"))
            let reminders = try await ReminderTool(orchestrator: orchestrator).call(arguments: .init(action: "invalid_fixture_action"))
            return (calendar, reminders)
        }
        #expect(results.0 == SpaceAccountToolBoundary.unavailable)
        #expect(results.1 == SpaceAccountToolBoundary.unavailable)
    }

    @Test
    @MainActor
    func testInheritedSpaceScopeProtectsNamedMailDispatch() async throws {
        let orchestrator = AgentOrchestrator()
        let scope = RunTraceRecorder.spaceUsage(spaceID: UUID())
        let scoped = try await RunTraceContext.$current.withValue(scope) {
            try await Task { @MainActor in
                try await orchestrator.executeToolByName(
                    name: "mail_automation", jsonArguments: #"{"action":"unsupported_fixture_action"}"#
                )
            }.value
        }
        #expect(scoped == SpaceAccountToolBoundary.unavailable)
    }

    @Test
    func testSpaceAccountSchemaFilteringNeverRestoresOwnerTools() {
        let ownerTools = ["calendar", "mail_automation", "reminders"]
        let allowed = ["read_file", "list_tasks"]
        let mixed = SpaceAccountToolBoundary.toolPlan(
            from: ownerTools + allowed, mode: .required, requiresScopedAccount: true
        )
        #expect(mixed.tools == allowed)
        #expect(mixed.mode == .required)
        let restricted = SpaceAccountToolBoundary.toolPlan(
            from: ownerTools, mode: .required, requiresScopedAccount: true
        )
        #expect(restricted.tools == [])
        #expect(restricted.mode == .disabled)
        let missing = SpaceAccountToolBoundary.toolPlan(from: nil, mode: .auto, requiresScopedAccount: true)
        #expect(missing.tools == [])
        #expect(missing.mode == .disabled)
        let ordinary = SpaceAccountToolBoundary.toolPlan(
            from: ownerTools, mode: .required, requiresScopedAccount: false
        )
        #expect(ordinary.tools == ownerTools)
        #expect(ordinary.mode == .required)
    }

    @Test("CalendarTool metadata and listing events")
    @MainActor
    func testCalendarToolList() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = CalendarTool(orchestrator: orchestrator)
        #expect(tool.name == "calendar")

        let args = CalendarTool.Arguments(action: "list", daysAhead: 7)
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
        #expect(result.contains("Calendar") || result.contains("events") || result.contains("access") || result.contains("No calendar events"))
    }

    @Test("CalendarTool search action execution")
    @MainActor
    func testCalendarToolSearch() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = CalendarTool(orchestrator: orchestrator)
        let args = CalendarTool.Arguments(action: "search", title: "Meeting", daysAhead: 14)
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
    }

    @Test("ReminderTool metadata and listing reminders")
    @MainActor
    func testReminderToolList() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = ReminderTool(orchestrator: orchestrator)
        #expect(tool.name == "reminders")

        let args = ReminderTool.Arguments(action: "list")
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
        #expect(result.contains("Reminders") || result.contains("reminders") || result.contains("access") || result.contains("No active reminders"))
    }

    @Test("ReminderTool create and handle invalid action gracefully")
    @MainActor
    func testReminderToolUnknownAction() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = ReminderTool(orchestrator: orchestrator)
        let args = ReminderTool.Arguments(action: "invalid_action_xyz")
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
    }
}
