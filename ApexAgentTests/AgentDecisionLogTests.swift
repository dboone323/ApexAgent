import Testing
import Foundation
@testable import ApexAgentCore

// MARK: - O6: Decision-log rows in AgentAuditLog

@Suite("AgentDecisionLogTests")
struct AgentDecisionLogTests {

    /// Redirect the audit log to an isolated temp file for this test.
    private func isolateLogPath() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-decisions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("audit.jsonl").path
        setenv("APEX_AUDIT_LOG_PATH", path, 1)
        return path
    }

    /// Wait briefly for the audit file to appear (the actor write is async
    /// relative to this test's task).
    private func waitForLog(_ path: String, timeout: TimeInterval = 5) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOfFile: path, encoding: .utf8), !text.isEmpty {
                return text
            }
            usleep(50_000)
        }
        struct MissingLog: Error {}
        throw MissingLog()
    }

    @Test func decisionRowsCarryAttributionAndRedactSecrets() async throws {
        let path = try isolateLogPath()
        defer { unsetenv("APEX_AUDIT_LOG_PATH") }

        // 1. Auto-approved grant: rule attributed, secret redacted.
        await AgentAuditLog.shared.recordDecision(
            toolName: "run_shell_command",
            arguments: "export MY_API_KEY=supersecretvalue123",
            approved: true,
            source: .alwaysAllow,
            rule: "run_shell_command:git")

        // 2. Guarded denial: names the rule that blocked it.
        await AgentAuditLog.shared.recordDecision(
            toolName: "run_shell_command",
            arguments: "git push --force origin main",
            approved: false,
            source: .destructiveGuard,
            rule: ApprovalPolicy.destructiveGuardRuleName)

        let text = try waitForLog(path)

        #expect(text.contains("always-allow"))
        #expect(text.contains("run_shell_command:git"))
        #expect(text.contains("auto-approved"))
        #expect(text.contains("destructive-guard"))
        #expect(text.contains("denied"))
        // The secret must never reach the log, even though it was in arguments.
        #expect(!text.contains("supersecretvalue123"))
    }
    @Test func scopedToolAndDecisionRowsPersistSpaceAndRunAcrossChildTask() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("audit.jsonl")
        let log = AgentAuditLog(customFileURL: file)
        let space = UUID()
        let run = RunTraceRecorder.spaceUsage(spaceID: space)

        await RunTraceContext.$current.withValue(run) {
            await log.record(toolName: "read_file", arguments: "fixture-private-note", status: "success")
            await Task {
                await log.recordDecision(
                    toolName: "write_file", arguments: "fixture-private-decision-input", approved: false,
                    source: .destructiveGuard, rule: "fixture-private-approval-rule"
                )
            }.value
        }

        let text = try String(contentsOf: file, encoding: .utf8)
        let rows = try auditRows(in: text)
        #expect(rows.count == 2)
        for row in rows {
            #expect(row["spaceID"] as? String == space.uuidString)
            #expect(row["runID"] as? String == run.runId)
            #expect(row["arguments"] as? String == "")
        }
        #expect(rows.last?["decisionSource"] as? String == ApprovalVerdictSource.destructiveGuard.rawValue)
        #expect(rows.last?["status"] as? String == "denied")
        #expect(rows.last?["decisionRule"] == nil)
        #expect(!text.contains("fixture-private-"))
    }

    @Test func auditAppendAfterReopenKeepsVerifiedAttributionAndLeavesUnscopedRowsUnchanged() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("audit.jsonl")
        let first = AgentAuditLog(customFileURL: file)
        let firstSpace = UUID()
        let secondSpace = UUID()
        let runA = RunTraceRecorder.spaceUsage(spaceID: firstSpace)
        let runB = RunTraceRecorder.spaceUsage(spaceID: secondSpace)
        let sameSpaceNewRun = RunTraceRecorder.spaceUsage(spaceID: secondSpace)

        await first.record(toolName: "get_system_info", arguments: "legacy-fixture-summary")
        await RunTraceContext.$current.withValue(runA) {
            await first.record(toolName: "read_file", arguments: "scope-a")
        }
        let previousBytes = try Data(contentsOf: file)

        let reopened = AgentAuditLog(customFileURL: file)
        await RunTraceContext.$current.withValue(runB) {
            await reopened.record(toolName: "read_file", arguments: "scope-b")
        }
        await RunTraceContext.$current.withValue(sameSpaceNewRun) {
            await reopened.record(toolName: "read_file", arguments: "scope-b-other-run")
        }
        let appendedBytes = try Data(contentsOf: file)
        #expect(appendedBytes.starts(with: previousBytes))
        let rows = try auditRows(in: String(decoding: appendedBytes, as: UTF8.self))
        #expect(rows.count == 4)
        let unscoped = try #require(rows.first)
        #expect(unscoped["spaceID"] == nil)
        #expect(unscoped["runID"] == nil)
        #expect(unscoped["arguments"] as? String == "legacy-fixture-summary")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacyRow = try #require(previousBytes.split(separator: 0x0A).first)
        let legacy = try decoder.decode(AgentAuditLog.AuditEntry.self, from: Data(legacyRow))
        #expect(legacy.spaceID == nil)
        #expect(legacy.runID == nil)
        #expect(rows.dropFirst().compactMap { $0["spaceID"] as? String } ==
                [firstSpace.uuidString, secondSpace.uuidString, secondSpace.uuidString])
        #expect(rows.dropFirst().compactMap { $0["runID"] as? String } ==
                [runA.runId, runB.runId, sameSpaceNewRun.runId])
    }

    private func auditRows(in text: String) throws -> [[String: Any]] {
        try text.split(separator: "\n").map { line in
            let decoded = try JSONSerialization.jsonObject(with: Data(line.utf8))
            return try #require(decoded as? [String: Any])
        }
    }

}
