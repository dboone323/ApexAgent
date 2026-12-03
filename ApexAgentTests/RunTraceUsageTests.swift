import Foundation
import Testing
@testable import ApexAgentCore

struct RunTraceUsageTests {
    private func confirmedCall(
        sequence: Int,
        model: String,
        prompt: String,
        tokenCounts: TokenCountInfo? = nil,
        durationMs: Double? = nil
    ) -> RunTraceEvent {
        .modelCall(sequence: sequence, model: model, prompt: prompt, tokenCounts: tokenCounts,
                   durationMs: durationMs, origin: .confirmedExecution)
    }

    @Test func projectsOnlyModelCallsWithoutCombiningTheirMetrics() {
        let first = confirmedCall(
            sequence: 1, model: "Apple on-device", prompt: "First call",
            tokenCounts: TokenCountInfo(promptTokens: 6, completionTokens: 2), durationMs: 18.25
        )
        let tool = RunTraceEvent.toolCall(
            sequence: 2, toolName: "read_file", arguments: "{}", result: "Read a file", durationMs: 600
        )
        let second = confirmedCall(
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
            confirmedCall(sequence: 1, model: " \n ", prompt: ""),
            confirmedCall(sequence: 2, model: "Apple", prompt: "Timed but not metered", durationMs: 80),
            confirmedCall(
                sequence: 3, model: "Reported without timer", prompt: "Metered but not timed",
                tokenCounts: TokenCountInfo(promptTokens: 3, completionTokens: 2)
            ),
            confirmedCall(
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

    @Test func summaryTotalsCompleteCallsAndAveragesLatencyWithoutUsingRunDuration() {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 9), durationMs: 100),
            .toolCall(sequence: 2, toolName: "read_file", arguments: "{}", result: "ok", durationMs: 1_000),
            confirmedCall(sequence: 3, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 3), durationMs: 200)
        ])

        let summary = RunTraceUsage(trace: trace).summary
        #expect(summary.callCount == 2)
        #expect(summary.totalReportedTokens == 12)
        #expect(summary.averageCallLatencyMilliseconds == 150)
        #expect(summary.tokenCallCount == 2)
        #expect(summary.latencyCallCount == 2)
        #expect(!summary.hasPartialTokenTotal)
    }

    @Test func summaryReportsPartialTotalsWithIndependentCoverageAndPreservesZeros() {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", tokenCounts: TokenCountInfo(), durationMs: 0),
            confirmedCall(sequence: 2, model: "Local", prompt: "", durationMs: 60),
            confirmedCall(sequence: 3, model: "Local", prompt: "", durationMs: 90)
        ])

        let summary = RunTraceUsage(trace: trace).summary
        #expect(summary.totalReportedTokens == 0)
        #expect(summary.averageCallLatencyMilliseconds == 50)
        #expect(summary.tokenCallCount == 1)
        #expect(summary.latencyCallCount == 3)
        #expect(summary.callCount == 3)
        #expect(summary.hasPartialTokenTotal)
    }

    @Test func summaryUsesOnlyMeasuredLatenciesAndPreservesAZeroAverage() {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", durationMs: 0),
            confirmedCall(sequence: 2, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 13)),
            confirmedCall(sequence: 3, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 7), durationMs: -.infinity)
        ])

        let summary = RunTraceUsage(trace: trace).summary
        #expect(summary.totalReportedTokens == 20)
        #expect(summary.averageCallLatencyMilliseconds == 0)
        #expect(summary.tokenCallCount == 2)
        #expect(summary.latencyCallCount == 1)
        #expect(summary.hasPartialTokenTotal)
    }

    @Test func summaryLeavesUnreportedMetricsUnavailableForMissingOrEmptyRuns() {
        let missing = RunTrace(events: [confirmedCall(sequence: 1, model: "Local", prompt: "")])
        for (trace, callCount) in [(missing, 1), (RunTrace(), 0)] {
            let summary = RunTraceUsage(trace: trace).summary
            #expect(summary.callCount == callCount)
            #expect(summary.totalReportedTokens == nil)
            #expect(summary.averageCallLatencyMilliseconds == nil)
            #expect(summary.tokenCallCount == 0)
            #expect(summary.latencyCallCount == 0)
            #expect(!summary.hasPartialTokenTotal)
        }
    }

    @Test func emptyTraceHasNoRowsAndInvalidLatencyIsNotAMeasurement() throws {
        #expect(RunTraceUsage(trace: RunTrace()).calls.isEmpty)
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", durationMs: -1),
            confirmedCall(sequence: 2, model: "Local", prompt: "", durationMs: .infinity)
        ])

        let rows = RunTraceUsage(trace: trace).calls
        try #require(rows.count == 2)
        #expect(rows.allSatisfy { $0.latencyMilliseconds == nil })
    }

    @Test func modelBreakdownUsesOnlyConfirmedCallsAndKeepsMissingLabelsSeparate() throws {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Provider B", prompt: "", durationMs: 40),
            confirmedCall(sequence: 2, model: "Model A", prompt: "",
                          tokenCounts: TokenCountInfo(totalTokens: 8), durationMs: 10),
            .modelCall(sequence: 3, model: "Model A", prompt: "", durationMs: 900, origin: .routingDecision),
            confirmedCall(sequence: 4, model: "Model A", prompt: "", durationMs: 20),
            .modelCall(sequence: 5, model: "Legacy", prompt: "", durationMs: 700),
            confirmedCall(sequence: 6, model: "   ", prompt: "", tokenCounts: TokenCountInfo(), durationMs: 0)
        ])
        let groups = RunTraceUsage(trace: trace).modelBreakdown
        #expect(groups.map(\.recordedLabel) == ["Model A", "Provider B", nil])
        try #require(groups.count == 3)
        #expect(groups[0].summary.averageCallLatencyMilliseconds == 15)
        #expect(groups[0].summary.totalReportedTokens == 8)
        #expect(groups[0].summary.callCount == 2)
        #expect(groups[0].summary.hasPartialTokenTotal)
        #expect(groups[1].summary.averageCallLatencyMilliseconds == 40)
        #expect(groups[1].summary.totalReportedTokens == nil)
        #expect(groups[2].summary.totalReportedTokens == 0)
        #expect(groups[2].summary.averageCallLatencyMilliseconds == 0)
        #expect(RunTraceUsage(trace: RunTrace()).modelBreakdown.isEmpty)
    }

    @Test @MainActor func savedMixedTraceSeparatesExecutionAndHostsRunVerification() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let trace = RunTrace(id: "usage-origin-smoke", status: "completed", events: [
            .modelCall(sequence: 1, model: "Route A", prompt: "Selection", durationMs: 2, origin: .routingDecision),
            confirmedCall(sequence: 2, model: "Local", prompt: "Provider execution",
                          tokenCounts: TokenCountInfo(totalTokens: 19), durationMs: 100),
            .modelCall(sequence: 3, model: "Legacy", prompt: "Unclassified",
                       tokenCounts: TokenCountInfo(totalTokens: 90), durationMs: 700),
            confirmedCall(sequence: 4, model: "Local", prompt: "Provider execution", durationMs: 200)
        ])
        // Write only inside the temporary workspace; saveTrace would also mirror globally.
        let file = RunTraceStorage.traceFileURL(for: trace.id, workspacePath: directory.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let saved = try encoder.encode(trace)
        try saved.write(to: file)
        let raw = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let events = try #require(raw["events"] as? [[String: Any]])
        #expect(events[2]["modelCallOrigin"] == nil)

        let viewModel = RunVerificationViewModel(workspacePath: directory.path, initialRunId: trace.id)
        let loaded = try #require(viewModel.currentTrace)
        #expect(loaded.events.map(\.modelCallOrigin) == [.routingDecision, .confirmedExecution, nil, .confirmedExecution])
        let usage = RunTraceUsage(trace: loaded)
        #expect(usage.calls.map(\.sequence) == [2, 4])
        #expect(usage.unclassifiedModelEventCount == 1)
        #expect(usage.summary.callCount == 2)
        #expect(usage.summary.averageCallLatencyMilliseconds == 150)
        #expect(usage.summary.totalReportedTokens == 19)
        #expect(usage.summary.tokenCallCount == 1)
        #expect(usage.summary.latencyCallCount == 2)
        #expect(usage.summary.hasPartialTokenTotal)

        let hosted = ViewHost.hostWithHandle(RunVerificationView(workspacePath: directory.path, runId: trace.id))
        defer { hosted.window.close() }
        #expect(hosted.hosting.window === hosted.window)
        #expect(hosted.hosting.fittingSize.width >= 640)
        #expect(try Data(contentsOf: file) == saved)
        let historical = RunTraceUsage(trace: RunTrace(events: [loaded.events[2]]))
        #expect(historical.summary.averageCallLatencyMilliseconds == nil)
        #expect(historical.summary.callCount == 0)
        #expect(historical.unclassifiedModelEventCount == 1)
    }
}
