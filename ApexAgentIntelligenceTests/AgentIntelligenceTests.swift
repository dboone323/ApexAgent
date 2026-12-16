// AgentIntelligenceTests.swift — ApexAgentIntelligenceTests
//
// Tests for FoundationModels-based agent capabilities: multi-agent meeting
// orchestration and dynamic tool call routing / classification.
//
// These tests were previously skipped in ApexAgentTests with a processName
// guard because LanguageModelExecutorGenerationChannel initialisation triggers
// the CoreDevice/UniversalHID duplicate-class crash in that target.

import Foundation
//
// This target has no Containerization dependency, so CoreDevice is never
// loaded. No guards needed.

import Testing
import FoundationModels
@testable import ApexAgentCore

// MARK: - Multi-agent / Meeting Tool

/// Requests cancellation at the deadline. If the native operation ignores
/// cancellation, Swift Testing's outer time limit still records a real failure.
func withBound<T: Sendable>(
    seconds: Int,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw CancellationError()
        }
        guard let result = try await group.next() else { throw CancellationError() }
        group.cancelAll()
        while let _ = try? await group.next() {}
        return result
    }
}

@Suite("Agent Intelligence", .tags(.foundationModels), .serialized)
struct AgentIntelligenceTests {

    /// Verifies ConveneMeetingTool either produces a valid debate transcript
    /// or fails with a model-level error (e.g., entitlement absent). Both
    /// outcomes confirm the tool's invocation path is exercised correctly.
    @Test("ConveneMeetingTool produces transcript or degrades on missing model")
    @MainActor
    func conveneMeeting() async throws {
        let orchestrator = AgentOrchestrator()

        let tool = ConveneMeetingTool(orchestrator: orchestrator)
        let arguments = ConveneMeetingTool.Arguments(
            topic: "Test debating coding standards",
            participants: ["linter", "uiDesigner", "planner"]
        )

        let result = try await withBound(seconds: 40) {
            try await tool.call(arguments: arguments)
        }
        #expect(result.contains("Debate Transcript"), "The real meeting tool must produce a transcript.")
        #expect(result.contains("- Planner:"), "The report must account for the requested planner.")
    }

    /// Verifies DelegateTaskTool reaches a real sub-agent session or reports a
    /// structured model/provider error.
    @Test("DelegateTaskTool coordinates sub-agents correctly")
    @MainActor
    func testDelegateTaskTool() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = DelegateTaskTool(orchestrator: orchestrator)
        
        let arguments = DelegateTaskTool.Arguments(
            agentType: "developer",
            taskDescription: "Explain strict concurrency in Swift 6"
        )
        
        let result = try await withBound(seconds: 40) {
            try await tool.call(arguments: arguments)
        }
        let hasTerminalTrace = orchestrator.coordinationTraces.contains {
            $0.action == "delegate_task" && $0.details.contains(arguments.taskDescription)
        }
        #expect(!result.isEmpty)
        #expect(hasTerminalTrace || result.hasPrefix("Refused:"),
                "A real delegation must produce a terminal trace or a governance refusal.")
    }
}

// MARK: - Dynamic Tool Routing

@Suite("Dynamic Tool Routing", .tags(.toolRouting))
struct DynamicToolRoutingTests {

    /// Verifies that a tool registered in DynamicToolbox is classified as a
    /// dynamic call (not a static built-in) by the routing protocol.
    @Test("Custom dynamic tool is classified as a dynamic call")
    @MainActor
    func classifyAndRouteDynamicTool() async {
        guard isLanguageModelExecutorSupported() else {
            return
        }
        let router = TestToolRouter()
        let toolbox = DynamicToolbox.shared

        let entry = DynamicToolbox.DynamicToolEntry(
            name: "live_custom_tool",
            description: "Custom validation script",
            scriptPath: "/bin/sh",
            schema: [:],
            mcpServerId: nil
        )
        toolbox.registerToolForTesting(name: "live_custom_tool", entry: entry)
        defer { toolbox.removeToolForTesting(name: "live_custom_tool") }

        let calls = [
            ParsedToolCall(id: "call1", name: "live_custom_tool", arguments: [:], argumentsString: "{}")
        ]

        let channel = LanguageModelExecutorGenerationChannel()
        let result = await router.classifyAndRouteToolCalls(
            calls,
            enabledToolNames: [],
            channel: channel,
            entryID: UUID().uuidString
        )

        #expect(result.staticCalls.count == 0, "Expected 0 static calls")
        #expect(result.dynamicCalls.count == 1, "Expected 1 dynamic call")
        #expect(result.dynamicCalls.first?.name == "live_custom_tool")
    }

    @Test("ConveneMeetingTool decodes both raw arrays and serialized JSON array strings")
    func testConveneMeetingArgumentsDecoding() throws {
        let jsonStringified = """
        {
            "topic": "Sprint planning",
            "participants": "[\\"Codex\\", \\"Nexus\\", \\"Pilot\\", \\"Oracle\\", \\"Auditor\\", \\"Aura\\", \\"Chronos\\"]"
        }
        """
        let dataStringified = try #require(jsonStringified.data(using: .utf8))
        let decodedStringified = try JSONDecoder().decode(ConveneMeetingTool.Arguments.self, from: dataStringified)
        #expect(decodedStringified.topic == "Sprint planning")
        #expect(decodedStringified.participants.count == 7)
        #expect(decodedStringified.participants.contains("Codex"))
        #expect(decodedStringified.participants.contains("Chronos"))

        let jsonStandard = """
        {
            "topic": "Architecture review",
            "participants": ["developer", "planner"]
        }
        """
        let dataStandard = try #require(jsonStandard.data(using: .utf8))
        let decodedStandard = try JSONDecoder().decode(ConveneMeetingTool.Arguments.self, from: dataStandard)
        #expect(decodedStandard.topic == "Architecture review")
        #expect(decodedStandard.participants == ["developer", "planner"])

        let jsonComma = """
        {
            "topic": "Security audit",
            "participants": "auditor, researcher, developer"
        }
        """
        let dataComma = try #require(jsonComma.data(using: .utf8))
        let decodedComma = try JSONDecoder().decode(ConveneMeetingTool.Arguments.self, from: dataComma)
        #expect(decodedComma.topic == "Security audit")
        #expect(decodedComma.participants == ["auditor", "researcher", "developer"])
    }
}

// MARK: - Private test helpers

private final class TestToolRouter: DynamicToolRouting {}

// MARK: - Tag declarations
extension Tag {
    @Tag static var foundationModels: Self
    @Tag static var toolRouting: Self
}
