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
