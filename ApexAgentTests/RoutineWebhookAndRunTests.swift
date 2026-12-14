import Testing
import Foundation
@testable import ApexAgentCore

// MARK: - O5: Routine webhook trigger + run receipts

@Suite("RoutineWebhookAndRunTests")
struct RoutineWebhookAndRunTests {

    @Test func routineTriggerGainsWebhook() {
        #expect(RoutineTrigger.webhook.rawValue == "Webhook")
        #expect(RoutineTrigger.allCases.contains(.webhook))
    }

    @Test func routineRunStatusLifecycle() {
        var run = RoutineRun(routineId: UUID(), routineName: "nightly", prompt: "p")
        #expect(run.status.isActive)
        run.status = .running
        #expect(run.status.isActive)
        run.status = .completed
        #expect(!run.status.isActive)
        #expect(run.status == .completed)
        run.finishedAt = Date()
        #expect(run.finishedAt != nil)
        #expect(run.finishedAt! >= run.startedAt)
    }

    @Test func routineRunCodableRoundTrip() throws {
        let run = RoutineRun(
            routineId: UUID(), routineName: "webhook-job", prompt: "p",
            trigger: .webhook, status: .queued
        )
        let data = try JSONEncoder().encode(run)
        let back = try JSONDecoder().decode(RoutineRun.self, from: data)
        #expect(back.routineName == "webhook-job")
        #expect(back.trigger == .webhook)
        #expect(back.status == .queued)
    }

    @Test @MainActor func realManualAndCronEntrypointsPersistDistinctOrigins() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runs.json")
        let manager = RoutineManager(runsFileURL: file)
        let routine = Routine(name: "Nightly", descriptionText: "Review status", trigger: .cron)
        manager.routines = [routine]
        // No bot runner is configured: both real entry points write failed receipts
        // without starting a model or background task.
        await manager.runNow(routine)
        await manager.executeCronRoutine(named: routine.name)
        let receipts = RoutineManager(runsFileURL: file).runReceipts(for: routine.stableUUID)
        #expect(receipts.count == 2)
        #expect(Set(receipts.compactMap(\.origin)) == Set([.manual, .cron]))
        #expect(receipts.allSatisfy { $0.status == .failed && $0.trigger == .cron })
        #expect(receipts.allSatisfy { $0.formatAsMarkdown().contains("Started by") })
    }

    @Test @MainActor func routerRejectionAndBusySessionPersistDifferentFailures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runs.json")
        let manager = RoutineManager(runsFileURL: file)
        let orchestrator = AgentOrchestrator()
        defer { withExtendedLifetime(orchestrator) {} }
        let bots = BotManager(orchestrator: orchestrator)
        manager.botManager = bots
        let bot = bots.createBot(name: "Routine Reviewer", title: "Reviewer", descriptionText: "Review status")
        let session = bots.session(for: bot)
        let routine = Routine(name: "Review", descriptionText: "Review status", trigger: .manual)
        // A nonexistent owning Space rejects the request before provider planning.
        let scope = RunTraceRecorder.spaceUsage(spaceID: UUID(), store: SpaceDailyCostAlertStore(root: directory))
        await RunTraceContext.$current.withValue(scope) {
            await manager.runNow(routine)
        }
        session.isGenerating = true
        defer { session.isGenerating = false }
        await manager.runNow(routine)

        let receipts = RoutineManager(runsFileURL: file).runReceipts(for: routine.stableUUID)
        try #require(receipts.count == 2)
        #expect(receipts.allSatisfy { $0.status == .failed && $0.output == nil && $0.finishedAt != nil })
        #expect(receipts[0].error == "Bot is busy")
        #expect(receipts[1].error == "Failed: The owning Space is not available.")
    }

    @Test @MainActor func typedOutcomesSurviveReceiptReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runs.json")
        let manager = RoutineManager(runsFileURL: file)
        let warning = "⚠️ Provider fallback exhausted: review this report"
        let cases: [(RuntimeTerminalState, RoutineRunStatus, String?, String?)] = [
            (.completed(output: warning), .completed, warning, nil),
            (.completed(output: "  "), .failed, nil, "Empty response from provider"),
            (.emptyOutput, .failed, nil, "Empty response from provider"),
            (.cancelled(reason: "Stopped"), .cancelled, nil, "Cancelled: Stopped"),
            (.timedOut(duration: 12.5), .failed, nil, "Timed out after 12.5s"),
            (.failed(error: "Offline", isRetryable: true), .failed, nil, "Failed: Offline"),
            (.fallbackExhausted(errors: ["A", "B"]), .failed, nil, "Fallback exhausted: A; B")
        ]
        for (state, status, output, error) in cases {
            let run = RoutineRun(routineId: UUID(), routineName: "Report", prompt: "Review", status: .running)
            manager.recordRun(run)
            let reply = manager.finishRun(run, outcome: .routed(state))
            let receipts = RoutineManager(runsFileURL: file).runReceipts(for: run.routineId)
            try #require(receipts.count == 1)
            let saved = receipts[0]
            #expect(saved.id == run.id)
            #expect(saved.finishedAt != nil)
            #expect(saved.status == status)
            #expect(saved.output == output)
            #expect(saved.error == error)
            #expect(reply == output)
        }
    }

    @Test func oldReceiptDoesNotInferOriginFromConfiguredSchedule() throws {
        let old = RoutineRun(routineId: UUID(), routineName: "nightly", prompt: "p", trigger: .cron)
        let serialized = try JSONEncoder().encode(old)
        let raw = try #require(JSONSerialization.jsonObject(with: serialized) as? [String: Any])
        #expect(raw["origin"] == nil)
        let decoded = try JSONDecoder().decode(RoutineRun.self, from: serialized)
        #expect(decoded.trigger == .cron)
        #expect(decoded.origin == nil)
        #expect(decoded.originLabel == "Not recorded")
    }

    @Test func routineRunSnapshotsPrompt() {
        let run = RoutineRun(routineId: UUID(), routineName: "r", prompt: "original")
        #expect(run.prompt == "original")
        #expect(run.routineId != run.id)
    }
}
