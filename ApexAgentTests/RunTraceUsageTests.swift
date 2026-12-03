import Foundation
import Testing
@testable import ApexAgentCore

struct RunTraceUsageTests {
    @Test func projectsOnlyModelCallsWithoutCombiningTheirMetrics() {
        let first = RunTraceEvent.modelCall(
            sequence: 1, model: "Apple on-device", prompt: "First call",
            tokenCounts: TokenCountInfo(promptTokens: 6, completionTokens: 2), durationMs: 18.25
        )
        let tool = RunTraceEvent.toolCall(
            sequence: 2, toolName: "read_file", arguments: "{}", result: "Read a file", durationMs: 600
        )
        let second = RunTraceEvent.modelCall(
            sequence: 3, model: "Apple on-device", prompt: "Second call",
            tokenCounts: TokenCountInfo(promptTokens: 4, completionTokens: 1), durationMs: 30
        )

        let rows = RunTraceUsage(trace: RunTrace(events: [first, tool, second])).calls

        #expect(rows.map(\.id) == [first.id, second.id])
        #expect(rows.map(\.sequence) == [1, 3])
        #expect(rows.map(\.model) == ["Apple on-device", "Apple on-device"])
        #expect(rows.map(\.latencyMilliseconds) == [18.25, 30])
        #expect(rows.map { $0.reportedTokens?.totalTokens } == [8, 5])
        #expect(rows.map { $0.reportedTokens?.promptTokens } == [6, 4])
        #expect(rows.map { $0.reportedTokens?.completionTokens } == [2, 1])
    }

    @Test func persistedMissingValuesStayUnavailableAndDoNotRewriteTrace() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("trace.json")
        let trace = RunTrace(events: [
            RunTraceEvent(sequence: 1, kind: .modelCall, model: " \n "),
            .modelCall(sequence: 2, model: "Apple", prompt: "Timed but not metered", durationMs: 80),
            .modelCall(
                sequence: 3, model: "Reported without timer", prompt: "Metered but not timed",
                tokenCounts: TokenCountInfo(promptTokens: 3, completionTokens: 2)
            ),
            .modelCall(
                sequence: 4, model: "Explicit measurement", prompt: "Measured zeros",
                tokenCounts: TokenCountInfo(), durationMs: 0
            )
        ])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try encoder.encode(trace)
        try original.write(to: file)

        let usage = RunTraceUsage(trace: try RunTraceStorage.loadTrace(from: file))
        try #require(usage.calls.count == 4)

        #expect(usage.calls[0].model == nil)
        #expect(usage.calls[0].latencyMilliseconds == nil)
        #expect(usage.calls[0].reportedTokens == nil)
        #expect(usage.calls[1].latencyMilliseconds == 80)
        #expect(usage.calls[1].reportedTokens == nil)
        #expect(usage.calls[2].latencyMilliseconds == nil)
        #expect(usage.calls[2].reportedTokens?.totalTokens == 5)
        #expect(usage.calls[3].latencyMilliseconds == 0)
        #expect(usage.calls[3].reportedTokens?.totalTokens == 0)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func emptyTraceHasNoRowsAndInvalidLatencyIsNotAMeasurement() throws {
        #expect(RunTraceUsage(trace: RunTrace()).calls.isEmpty)
        let trace = RunTrace(events: [
            .modelCall(sequence: 1, model: "Local", prompt: "", durationMs: -1),
            .modelCall(sequence: 2, model: "Local", prompt: "", durationMs: .infinity)
        ])

        let rows = RunTraceUsage(trace: trace).calls
        try #require(rows.count == 2)
        #expect(rows.allSatisfy { $0.latencyMilliseconds == nil })
    }
}
