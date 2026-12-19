import Testing
import Foundation
@testable import ApexAgentCore

// MARK: - Routine lifecycle & config validation diagnostics

@Suite("RoutineTests")
struct RoutineTests {
    @Test func runStatusBadges() {
        #expect(RoutineRunStatus.queued.badge.contains("Queued"))
        #expect(RoutineRunStatus.completed.badge.contains("Completed"))
        #expect(RoutineRunStatus.completed.isTerminal)
        #expect(!RoutineRunStatus.running.isTerminal)
        #expect(RoutineRunStatus.cancelled.isTerminal)
    }

    @Test func routineRunMarkdown() {
        let run = RoutineRun(routineId: UUID(), routineName: "nightly", prompt: "p", status: .completed)
        let md = run.formatAsMarkdown()
        #expect(md.contains("nightly"))
        #expect(md.contains("Completed"))
        var running = RoutineRun(routineId: UUID(), routineName: "r", prompt: "p", status: .running)
        #expect(running.isConsistent)
        running.finishedAt = Date()
        #expect(!running.isConsistent)
    }

    @Test func triggerBadges() {
        #expect(RoutineTrigger.cron.badge.contains("Cron"))
        #expect(RoutineTrigger.cron.requiresSchedule)
        #expect(!RoutineTrigger.manual.requiresSchedule)
        #expect(RoutineTrigger.timeInterval.requiresSchedule)
    }

    @Test func routineConfigValidation() {
        let ok = Routine(name: "n", descriptionText: "d", trigger: .manual)
        #expect(ok.configurationError() == nil)
        #expect(ok.isRunnable)
        #expect(ok.formatAsMarkdown().contains("Runnable"))

        let badInterval = Routine(name: "n", descriptionText: "d", trigger: .timeInterval, scheduledMinutes: 0)
        #expect(badInterval.configurationError() != nil)

        let badCron = Routine(name: "n", descriptionText: "d", trigger: .cron, cronExpression: "junk")
        #expect(badCron.configurationError() != nil)
        let goodCron = Routine(name: "n", descriptionText: "d", trigger: .cron, cronExpression: "0 9 * * 1-5")
        #expect(goodCron.configurationError() == nil)

        let empty = Routine(name: "  ", descriptionText: "d")
        #expect(empty.configurationError() != nil)
    }

    @Test func routineRunStepReceiptsPersistAndLegacyReceiptsDecode() throws {
        let run = RoutineRun(
            routineId: UUID(),
            routineName: "multi",
            prompt: "one",
            trigger: .manual,
            status: .paused,
            steps: [
                RoutineRunStep(index: 0, prompt: "one", botName: "Reviewer", botID: UUID(), status: .completed, output: "one"),
                RoutineRunStep(index: 1, prompt: "two", status: .paused, error: "model limit"),
                RoutineRunStep(index: 2, prompt: "three", status: .pending)
            ],
            doneCriterion: "all steps complete",
            pausedAtStep: 1
        )

        let data = try JSONEncoder().encode(run)
        let encoded = try JSONDecoder().decode(RoutineRun.self, from: data)
        #expect(encoded.steps?.count == 3)
        #expect(encoded.pausedAtStep == 1)
        #expect(encoded.doneCriterion == "all steps complete")
        #expect(encoded.steps?[0].botName == "Reviewer")
        #expect(encoded.steps?[0].botID != nil)
        #expect(encoded.steps?[0].output == "one")
        #expect(encoded.steps?[1].error == "model limit")
        #expect(encoded.steps?[2].status == .pending)

        // Receipts written before step-level history must still decode.
        var object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        object?.removeValue(forKey: "steps")
        object?.removeValue(forKey: "doneCriterion")
        object?.removeValue(forKey: "pausedAtStep")
        let legacyData = try JSONSerialization.data(withJSONObject: object ?? [:])
        let legacy = try JSONDecoder().decode(RoutineRun.self, from: legacyData)
        #expect(legacy.steps == nil)
        #expect(legacy.doneCriterion == nil)
        #expect(legacy.pausedAtStep == nil)
        #expect(legacy.status == .paused)
    }

    @Test func routineRunStatusPausedIsNotTerminal() {
        #expect(!RoutineRunStatus.paused.isTerminal)
        #expect(RoutineRunStatus.paused.isActive)
    }

    @MainActor
    @Test func routineStepRunnerRetriesPausedStepOnResume() async {
        let steps = [
            RoutineRunStep(index: 0, prompt: "one"),
            RoutineRunStep(index: 1, prompt: "two"),
            RoutineRunStep(index: 2, prompt: "three")
        ]
        let run = RoutineRun(
            routineId: UUID(),
            routineName: "multi",
            prompt: "one",
            trigger: .manual,
            status: .running,
            steps: steps
        )

        var seen: [String] = []
        var attempts = 0
        let runner = RoutineStepRunner { step in
            seen.append(step.prompt)
            switch step.prompt {
            case "one":
                return .routed(.completed(output: "one"))
            case "two":
                attempts += 1
                return attempts == 1
                    ? .routed(.fallbackExhausted(errors: ["model limit"]))
                    : .routed(.completed(output: "two"))
            default:
                return .routed(.completed(output: "three"))
            }
        }

        let paused = await runner.run(run, startIndex: 0)
        #expect(paused.status == .paused)
        #expect(paused.pausedAtStep == 1)
        #expect(paused.steps?[0].status == .completed)
        #expect(paused.steps?[1].status == .paused)
        #expect(paused.steps?[2].status == .pending)
        #expect(seen == ["one", "two"])

        let resumed = await runner.run(paused, startIndex: 1)
        #expect(resumed.status == .completed)
        #expect(resumed.pausedAtStep == nil)
        #expect(resumed.output == "three")
        #expect(resumed.steps?[1].status == .completed)
        #expect(resumed.steps?[2].status == .completed)
        #expect(seen == ["one", "two", "two", "three"])
    }

    @Test @MainActor
    func routineStepRunnerPersistsAfterEachStep() async {
        let steps = [
            RoutineRunStep(index: 0, prompt: "one"),
            RoutineRunStep(index: 1, prompt: "two"),
            RoutineRunStep(index: 2, prompt: "three")
        ]
        let run = RoutineRun(
            routineId: UUID(),
            routineName: "persist-each-step",
            prompt: "one",
            trigger: .manual,
            status: .running,
            steps: steps
        )
        let runner = RoutineStepRunner { step in
            .routed(.completed(output: step.prompt))
        }
        var snapshots: [RoutineRun] = []
        let finished = await runner.run(run, startIndex: 0) { run in
            snapshots.append(run)
        }

        #expect(finished.status == .completed)
        #expect(snapshots.count == 4)
        #expect(snapshots[0].steps?[0].status == .completed)
        #expect(snapshots[1].steps?[1].status == .completed)
        #expect(snapshots[2].steps?[2].status == .completed)
        #expect(snapshots[3].status == .completed)
    }

    @Test @MainActor
    func routineRecoveryUsesDiskReceiptAndRequiresReviewOfUnknownOutcome() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("runs.json")
        let routine = Routine(name: "Recover safely", descriptionText: "test", trigger: .manual)
        let beforeRestart = RoutineManager(runsFileURL: url)
        let bot = UUID()
        var run = RoutineRun(
            routineId: routine.stableUUID, routineName: routine.name, prompt: "first", status: .running,
            steps: [
                RoutineRunStep(index: 0, prompt: "first", status: .completed, output: "saved"),
                RoutineRunStep(index: 1, prompt: "retry", botName: "Apex", botID: bot,
                               usesSyntheticBot: true, status: .running)
            ]
        )
        run.tracksInFlightSteps = true
        #expect(beforeRestart.recordRun(run))

        let reopened = RoutineManager(runsFileURL: url)
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        reopened.botManager = botManager
        var delivered: [String] = []
        reopened.stepExecutor = { step in
            delivered.append(step.prompt)
            return .routed(.completed(output: "retried"))
        }
        let paused = try #require(reopened.recentRuns.first)
        #expect(paused.interruptedStepNeedsReview == true)
        #expect(paused.steps?.first?.output == "saved")
        await reopened.runNow(routine)
        #expect(delivered.isEmpty)
        let output = await reopened.resumeRun(paused, confirmInterruptedStep: true)
        #expect(output == "retried")
        let stale = await reopened.resumeRun(paused, confirmInterruptedStep: true)
        #expect(stale == nil)
        #expect(delivered == ["retry"])
        #expect(reopened.recentRuns.first?.id == run.id)
        #expect(reopened.recentRuns.first?.status == .completed)
    }

    @Test @MainActor
    func routineCheckpointFailurePreventsLaterStepsAndPreservesUncertainReceipt() async {
        let run = RoutineRun(
            routineId: UUID(), routineName: "Preserve checkpoint", prompt: "first", status: .running,
            steps: [RoutineRunStep(index: 0, prompt: "first"), RoutineRunStep(index: 1, prompt: "second")]
        )
        var observed: [String] = []
        let runner = RoutineStepRunner { step in
            observed.append(step.prompt)
            return .routed(.completed(output: "finished"))
        }
        let result = await runner.runWithCheckpoints(run, startIndex: 0, checkpoint: { snapshot in
            snapshot.steps?.first?.status != .completed
        })
        #expect(observed == ["first"])
        #expect(result.status == .paused)
        #expect(result.interruptedStepNeedsReview == true)
    }

    @Test @MainActor
    func routineDiskFailureRefusesToStartAnyStep() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = RoutineManager(runsFileURL: file.appendingPathComponent("runs.json"))
        let bots = BotManager(orchestrator: AgentOrchestrator())
        manager.botManager = bots
        var calls = 0
        manager.stepExecutor = { _ in
            calls += 1
            return .routed(.completed(output: "unexpected"))
        }
        let output = await manager.execute(Routine(name: "Test", descriptionText: "Fixture"))
        #expect(output == nil)
        #expect(calls == 0)
        #expect(manager.recentRuns.isEmpty)
    }

    @Test @MainActor
    func routineHistoryRetainsPausedReceiptAtCapacity() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let paused = RoutineRun(routineId: UUID(), routineName: "Paused", prompt: "keep", status: .paused)
        let completed = (0..<200).map { index in
            RoutineRun(routineId: UUID(), routineName: "Finished \(index)", prompt: "done", status: .completed)
        }
        try JSONEncoder().encode(completed + [paused]).write(to: url)
        let manager = RoutineManager(runsFileURL: url)
        #expect(manager.recordRun(RoutineRun(routineId: UUID(), routineName: "New", prompt: "done", status: .completed)))
        let reopened = RoutineManager(runsFileURL: url)
        #expect(reopened.recentRuns.contains { $0.id == paused.id })
        #expect(reopened.recentRuns.filter { $0.status == .completed }.count == 200)
    }

    @Test @MainActor
    func routinePersistedBotNeverFallsBackToReplacementWithSameName() throws {
        let bots = BotManager(orchestrator: AgentOrchestrator())
        _ = bots.createBot(name: "Replacement-184", title: "", descriptionText: "replacement")
        let fallback = BotProfile(name: "Apex")
        let savedID = UUID()
        let replacement = RoutineRunStep(index: 0, prompt: "test", botName: "Replacement-184", botID: savedID)
        #expect(RoutineManager.resolvedBot(for: replacement, botManager: bots, fallbackBot: fallback) == nil)
        let synthetic = RoutineRunStep(
            index: 0, prompt: "test", botName: "Apex", botID: savedID, usesSyntheticBot: true
        )
        #expect(RoutineManager.resolvedBot(for: synthetic, botManager: bots, fallbackBot: fallback)?.id == savedID)
    }

    @Test @MainActor
    func interruptedLegacyReceiptCanCloseWithoutRunningOrLosingEvidence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let routine = Routine(name: "Legacy receipt", descriptionText: "Fixture", trigger: .manual)
        let receipt = RoutineRun(routineId: routine.stableUUID, routineName: routine.name,
                                 prompt: "Fixture", status: .running)
        try JSONEncoder().encode([receipt]).write(to: url)
        let manager = RoutineManager(runsFileURL: url)
        let bots = BotManager(orchestrator: AgentOrchestrator())
        manager.botManager = bots
        var calls = 0
        manager.stepExecutor = { _ in
            calls += 1
            return .routed(.completed(output: "new run"))
        }
        let paused = try #require(manager.recentRuns.first)
        #expect(paused.interruptedStepNeedsReview == true)
        await manager.runNow(routine)
        #expect(calls == 0)
        #expect(manager.closeInterruptedLegacyReceipt(paused))
        #expect(!manager.closeInterruptedLegacyReceipt(paused))
        let persisted = try #require(RoutineManager(runsFileURL: url).recentRuns.first)
        #expect(persisted.id == receipt.id)
        #expect(persisted.status == .cancelled)
        #expect(calls == 0)
        await manager.runNow(routine)
        #expect(calls == 1)
    }

    @Test @MainActor
    func implicitRoutineBindingKeepsPinnedDefaultDespiteDuplicateNames() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let manager = RoutineManager(runsFileURL: url)
        let bots = BotManager(orchestrator: AgentOrchestrator())
        let first = bots.createBot(name: "Pinned-default-361", title: "First", descriptionText: "first")
        let pinned = bots.createBot(name: "Pinned-default-361", title: "Second", descriptionText: "second")
        pinned.isPinned = true
        #expect(first.id != pinned.id)
        #expect(bots.allBots.first?.id == pinned.id)
        manager.botManager = bots
        var observed: UUID?
        manager.stepExecutor = { step in
            observed = step.botID
            return .routed(.completed(output: "done"))
        }
        let output = await manager.execute(Routine(name: "Pinned", descriptionText: "Fixture", trigger: .manual))
        #expect(output == "done")
        #expect(observed == pinned.id)
    }

    @Test @MainActor
    func routineStepRunnerRejectsEmptyCompletedOutput() async {
        let steps = [
            RoutineRunStep(index: 0, prompt: "one"),
            RoutineRunStep(index: 1, prompt: "two")
        ]
        let run = RoutineRun(
            routineId: UUID(),
            routineName: "empty-output",
            prompt: "one",
            trigger: .manual,
            status: .running,
            steps: steps
        )

        var seen: [String] = []
        let runner = RoutineStepRunner { step in
            seen.append(step.prompt)
            return step.prompt == "one"
                ? .routed(.completed(output: "  \n "))
                : .routed(.completed(output: "two"))
        }

        let finished = await runner.run(run, startIndex: 0)
        #expect(finished.status == .failed)
        #expect(finished.steps?[0].status == .failed)
        #expect(finished.steps?[0].error == RuntimeTerminalState.emptyOutput.terminalDescription)
        #expect(seen == ["one"])
    }

    @Test @MainActor
    func routineStepRunnerPreservesCancellationDescription() async {
        let run = RoutineRun(
            routineId: UUID(),
            routineName: "cancelled",
            prompt: "one",
            trigger: .manual,
            status: .running,
            steps: [RoutineRunStep(index: 0, prompt: "one")]
        )
        let runner = RoutineStepRunner { _ in .routed(.cancelled(reason: "Stopped")) }

        let finished = await runner.run(run, startIndex: 0)
        #expect(finished.status == .cancelled)
        #expect(finished.steps?[0].status == .cancelled)
        #expect(finished.steps?[0].error == RuntimeTerminalState.cancelled(reason: "Stopped").terminalDescription)
    }

    @MainActor
    @Test func routineManagerRunsMultiStepAndResumesSameReceipt() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("routine-runs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let manager = RoutineManager(runsFileURL: url)
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        manager.botManager = botManager
        var attempt = 0
        manager.stepExecutor = { step in
            // Simulate a bot that is busy on the first attempt and clears on resume.
            if step.index == 1 {
                attempt += 1
                if attempt == 1 {
                    return .routed(.fallbackExhausted(errors: ["model limit"]))
                }
                return .routed(.completed(output: "two"))
            }
            switch step.index {
            case 0:
                return .routed(.completed(output: "one"))
            default:
                return .routed(.completed(output: "three"))
            }
        }

        let routine = Routine(
            name: "multi-step",
            descriptionText: "legacy fallback",
            trigger: .manual,
            steps: [
                RoutineStep(prompt: "one"),
                RoutineStep(prompt: "two"),
                RoutineStep(prompt: "three")
            ],
            doneCriterion: "all steps complete"
        )

        let output = await manager.execute(routine, origin: .manual)
        #expect(output == nil)

        let paused = try #require(manager.recentRuns.first { $0.status == .paused })
        #expect(paused.steps?.count == 3)
        #expect(paused.doneCriterion == "all steps complete")
        #expect(paused.steps?[0].status == .completed)
        #expect(paused.steps?[1].status == .paused)
        #expect(paused.steps?[2].status == .pending)

        let resumedOutput = await manager.resumeRun(paused)
        #expect(resumedOutput == "three")
        let finished = try #require(manager.recentRuns.first { $0.id == paused.id })
        #expect(finished.status == .completed)
        #expect(finished.output == "three")
        #expect(finished.steps?[1].status == .completed)
        #expect(finished.steps?[2].status == .completed)
        #expect(manager.recentRuns.count == 1)
    }

    @Test @MainActor
    func routineManagerRunNowResumesPausedManualReceipt() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("routine-runs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let manager = RoutineManager(runsFileURL: url)
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        manager.botManager = botManager
        var attempt = 0
        manager.stepExecutor = { step in
            if step.index == 1 {
                attempt += 1
                return attempt == 1
                    ? .routed(.fallbackExhausted(errors: ["model limit"]))
                    : .routed(.completed(output: "two"))
            }
            return .routed(.completed(output: "one"))
        }

        let routine = Routine(
            name: "resume-manual",
            descriptionText: "legacy fallback",
            trigger: .manual,
            steps: [
                RoutineStep(prompt: "one"),
                RoutineStep(prompt: "two")
            ]
        )

        let output = await manager.execute(routine, origin: .manual)
        #expect(output == nil)
        let paused = try #require(manager.recentRuns.first { $0.status == .paused })
        #expect(paused.routineId == routine.stableUUID)
        #expect(paused.routineId != routine.scheduleID)

        await manager.runNow(routine)
        let finished = try #require(manager.recentRuns.first { $0.id == paused.id })
        #expect(finished.status == .completed)
        #expect(finished.output == "two")
        #expect(manager.recentRuns.count == 1)
    }

    @MainActor
    @Test func routineManagerMissingBotFailsWithoutRerouting() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("routine-runs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let manager = RoutineManager(runsFileURL: url)
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        manager.botManager = botManager

        let routine = Routine(
            name: "missing-bot",
            descriptionText: "legacy fallback",
            trigger: .manual,
            steps: [RoutineStep(prompt: "do it", botName: "NoSuchBot-184")]
        )

        let output = await manager.execute(routine, origin: .manual)
        #expect(output == nil)
        let run = try #require(manager.recentRuns.first)
        #expect(run.status == .failed)
        #expect(run.steps?[0].status == .failed)
        #expect(run.steps?[0].error == "Bot orchestrator unavailable")
        #expect(run.steps?[0].botName == "NoSuchBot-184")
    }

    @Test @MainActor
    func routineStepResolverUsesPersistedBotIDAfterRename() throws {
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        let bot = botManager.createBot(
            name: "Old-184",
            title: "Old",
            descriptionText: "rename test"
        )
        let step = RoutineRunStep(
            index: 0,
            prompt: "resume",
            botName: "Old-184",
            botID: bot.id
        )
        #expect(RoutineManager.resolvedBot(
            for: step,
            botManager: botManager,
            fallbackBot: bot
        )?.id == bot.id)

        botManager.updateBot(bot, name: "New-184")
        let renamedStep = RoutineRunStep(
            index: 0,
            prompt: "resume",
            botName: "Old-184",
            botID: bot.id
        )
        #expect(RoutineManager.resolvedBot(
            for: renamedStep,
            botManager: botManager,
            fallbackBot: bot
        )?.id == bot.id)

        let staleIDStep = RoutineRunStep(
            index: 0,
            prompt: "resume",
            botName: "NoSuch-184",
            botID: UUID()
        )
        #expect(RoutineManager.resolvedBot(
            for: staleIDStep,
            botManager: botManager,
            fallbackBot: bot
        ) == nil)
    }

    @Test @MainActor
    func routineStepResolverPreservesFallbackAndRejectsMissingExplicitBot() throws {
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        let fallback = BotProfile(name: "Fallback-184")
        let fallbackStep = RoutineRunStep(
            index: 0,
            prompt: "fallback",
            botName: fallback.name,
            botID: fallback.id
        )
        #expect(RoutineManager.resolvedBot(
            for: fallbackStep,
            botManager: botManager,
            fallbackBot: fallback
        ) != nil)

        let missingStep = RoutineRunStep(
            index: 0,
            prompt: "missing",
            botName: "NoSuchBot-184",
            botID: nil
        )
        #expect(RoutineManager.resolvedBot(
            for: missingStep,
            botManager: botManager,
            fallbackBot: fallback
        ) == nil)
    }

    @MainActor
    @Test func routineManagerLegacySingleStepStillRuns() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("routine-runs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let manager = RoutineManager(runsFileURL: url)
        let botManager = BotManager(orchestrator: AgentOrchestrator())
        manager.botManager = botManager
        manager.stepExecutor = { _ in .routed(.completed(output: "legacy done")) }

        let routine = Routine(name: "legacy", descriptionText: "legacy prompt", trigger: .manual)
        let output = await manager.execute(routine, origin: .manual)

        #expect(output == "legacy done")
        let run = try #require(manager.recentRuns.first)
        #expect(run.status == .completed)
        #expect(run.steps?.count == 1)
        #expect(run.steps?[0].prompt == "legacy prompt")
    }
}
