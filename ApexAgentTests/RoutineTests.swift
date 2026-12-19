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
