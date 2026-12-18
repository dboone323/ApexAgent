import SwiftData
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
        let busy = try #require(receipts.first { $0.error == "Bot is busy" })
        let rejected = try #require(receipts.first { $0.error == "Failed: The owning Space is not available." })
        #expect(busy.status == .paused)
        #expect(busy.output == nil)
        #expect(busy.finishedAt == nil)
        #expect(rejected.status == .failed)
        #expect(rejected.output == nil)
        #expect(rejected.finishedAt != nil)
        #expect(receipts.allSatisfy { $0.output == nil })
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

extension RoutineWebhookAndRunTests {
    @Test @MainActor func oneOccurrenceAcrossWakeAndRestart() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("runs.json")
        let config = ModelConfiguration(url: home.appendingPathComponent("routine.store"))
        let store = try ModelContainer(for: Routine.self, configurations: config)
        let context = ModelContext(store)
        let routine = Routine(name: "annual", descriptionText: "first", trigger: .cron, cronExpression: "0 0 1 1 *")
        context.insert(routine)
        try context.save()
        let id = try #require(routine.scheduleID)
        let scheduler = ExactCronScheduler()
        let ticker = TickerScheduler()
        defer { ticker.stop() }
        let manager = RoutineManager(runsFileURL: file, scheduler: scheduler, ticker: ticker)
        manager.modelContext = context
        manager.loadRoutines()
        manager.startScheduledRoutines()
        await manager.registrationTask?.value
        let due = try #require(await scheduler.nextScheduledDate())
        await manager.evaluateHeartbeat(at: due)
        #expect(await scheduler.evaluateDueJobs(at: due.addingTimeInterval(120)) == 1)
        await manager.evaluateHeartbeat(at: due.addingTimeInterval(15))
        #expect(manager.runReceipts(for: id).count == 1)
        manager.stopScheduledRoutines()
        await manager.registrationTask?.value
        #expect(await scheduler.allJobs().isEmpty)
        await scheduler.stop()

        let second = ExactCronScheduler()
        let restarted = RoutineManager(runsFileURL: file, scheduler: second, ticker: ticker)
        restarted.modelContext = ModelContext(store)
        restarted.loadRoutines()
        #expect(restarted.routines.first?.scheduleID == id)
        restarted.startScheduledRoutines()
        await restarted.registrationTask?.value
        #expect(await second.evaluateDueJobs(at: due) == 1)
        #expect(restarted.runReceipts(for: id).count == 1)
        let next = try #require(await second.nextScheduledDate())
        #expect(next > due)
        #expect(await second.evaluateDueJobs(at: next) == 1)
        #expect(restarted.runReceipts(for: id).count == 2)
        #expect(restarted.recentRuns.allSatisfy { $0.origin == .cron && $0.error == "BotManager unavailable" })
        restarted.stopScheduledRoutines()
        await restarted.registrationTask?.value
        await second.stop()
    }

    @Test @MainActor func distinctNamesakesAndFailedOccurrencePersistence() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("runs.json")
        let scheduler = ExactCronScheduler()
        let ticker = TickerScheduler()
        defer { ticker.stop() }
        let manager = RoutineManager(runsFileURL: file, scheduler: scheduler, ticker: ticker)
        // Persisted names upsert. Distinct in-memory definitions must still route by identity.
        let pair = ["one", "two"].map {
            Routine(name: "same", descriptionText: $0, trigger: .cron, cronExpression: "0 0 1 1 *")
        }
        manager.routines = pair
        manager.startScheduledRoutines()
        await manager.registrationTask?.value
        let due = try #require(await scheduler.nextScheduledDate())
        try Data("occupied".utf8).write(to: file.appendingPathExtension("occurrences"))
        #expect(await scheduler.evaluateDueJobs(at: due) == 2)
        #expect(manager.recentRuns.isEmpty)
        try FileManager.default.removeItem(at: file.appendingPathExtension("occurrences"))
        let next = try #require(await scheduler.nextScheduledDate())
        #expect(await scheduler.evaluateDueJobs(at: next) == 2)
        await manager.evaluateHeartbeat(at: next)
        for routine in pair {
            let receipts = manager.runReceipts(for: routine.scheduleID)
            #expect(receipts.count == 1)
            #expect(receipts.first?.prompt == routine.descriptionText)
        }
        manager.stopScheduledRoutines()
        await manager.registrationTask?.value
        await scheduler.stop()
    }

    @Test @MainActor func persistedEditsReconcileAfterEmptyStart() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try ModelContainer(for: Routine.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(store)
        let scheduler = ExactCronScheduler()
        let ticker = TickerScheduler()
        defer { ticker.stop() }
        let manager = RoutineManager(runsFileURL: home.appendingPathComponent("runs.json"), scheduler: scheduler, ticker: ticker)
        manager.modelContext = context
        manager.startScheduledRoutines()
        let routine = Routine(name: UUID().uuidString, descriptionText: "first", trigger: .cron, cronExpression: "0 0 1 1 *")
        context.insert(routine)
        try context.save()
        manager.loadRoutines()
        await manager.registrationTask?.value
        let id = try #require(routine.scheduleID)
        #expect(await scheduler.job(id: id)?.expression == "0 0 1 1 *")
        routine.name = UUID().uuidString
        routine.descriptionText = "edited"
        routine.cronExpression = "0 0 1 2 *"
        manager.save(routine)
        await manager.registrationTask?.value
        let updated = try #require(await scheduler.job(id: id))
        #expect(updated.name == routine.name)
        #expect(updated.expression == routine.cronExpression)
        manager.toggle(routine)
        await manager.registrationTask?.value
        #expect(await scheduler.job(id: id) == nil)
        manager.toggle(routine)
        await manager.registrationTask?.value
        #expect(await scheduler.job(id: id) != nil)
        manager.delete(routine)
        await manager.registrationTask?.value
        #expect(await scheduler.allJobs().isEmpty)
        manager.stopScheduledRoutines()
        await scheduler.stop()
    }
}

extension RoutineWebhookAndRunTests {
    @Test @MainActor func upsertAfterContextReplacementPreservesIdentity() throws {
        let store = try ModelContainer(for: Routine.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = RoutineManager(scheduler: ExactCronScheduler(), ticker: TickerScheduler())
        manager.modelContext = ModelContext(store)
        let name = UUID().uuidString
        manager.save(Routine(name: name, descriptionText: "before", trigger: .manual))
        let id = try #require(manager.routines.first?.scheduleID)
        manager.modelContext = ModelContext(store)
        manager.save(Routine(name: name, descriptionText: "after", trigger: .manual))
        #expect(manager.routines.count == 1)
        #expect(manager.routines.first?.scheduleID == id)
        #expect(manager.routines.first?.descriptionText == "after")
    }

    @Test @MainActor func competingSchedulersAndIntervalReplay() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("runs.json")
        let first = ExactCronScheduler()
        let second = ExactCronScheduler()
        let ticker = TickerScheduler()
        defer { ticker.stop() }
        let owner = RoutineManager(runsFileURL: file, scheduler: first, ticker: ticker)
        let contender = RoutineManager(runsFileURL: file, scheduler: second, ticker: ticker)
        let cron = Routine(name: "yearly", descriptionText: "cron", trigger: .cron, cronExpression: "0 0 1 1 *")
        let interval = Routine(name: "periodic", descriptionText: "interval", trigger: .timeInterval, scheduledMinutes: 10)
        for manager in [owner, contender] {
            manager.routines = [cron, interval]
            manager.startScheduledRoutines()
            await manager.registrationTask?.value
        }
        let due = try #require(await first.nextScheduledDate())
        async let a = first.evaluateDueJobs(at: due)
        async let b = second.evaluateDueJobs(at: due.addingTimeInterval(30))
        let evaluated = await (a, b)
        #expect(evaluated.0 == 1 && evaluated.1 == 1)
        #expect(owner.recentRuns.count + contender.recentRuns.count == 1)
        owner.loadRuns()
        await owner.evaluateHeartbeat(at: interval.updatedAt.addingTimeInterval(600))
        await contender.evaluateHeartbeat(at: interval.updatedAt.addingTimeInterval(630))
        await owner.evaluateHeartbeat(at: interval.updatedAt.addingTimeInterval(1200))
        let saved = RoutineManager(runsFileURL: file)
        #expect(saved.runReceipts(for: cron.scheduleID).map(\.origin) == [.cron])
        #expect(saved.runReceipts(for: interval.scheduleID).map(\.origin) == [.interval, .interval])
        for manager in [owner, contender] {
            manager.stopScheduledRoutines()
            await manager.registrationTask?.value
        }
        await first.stop()
        await second.stop()
    }
}
