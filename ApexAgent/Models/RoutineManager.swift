import Foundation
import Darwin
import SwiftData
import Observation
import AppKit
import SwiftUI

// MARK: - RoutineManager: discovers, persists, and executes Routines

/// RoutineManager is the runtime service for Routines.  It owns the persisted
/// routine registry, exposes a "Run now" entry point, and (for time-based
/// routines) keeps a lightweight Timer-based scheduler so they fire on schedule.
///
/// Execution is routed through the shared BotManager: `execute(_:)` picks the
/// target Bot, sends the routine's prompt, and captures the assistant response
/// once generation completes.  Outcome-reactive triggers (`.onError`/`.onSuccess`)
/// are dispatched by an external caller (e.g. ReflectionManager or a tool
/// result handler) when the relevant event is detected.
@MainActor
final class RoutineManager: Observable {
    static let shared = RoutineManager()

    /// The SwiftData context used to persist routine definitions.
    var modelContext: ModelContext?

    /// The BotManager used to route routine execution messages.
    weak var botManager: BotManager?

    /// All persisted routines, refreshed from disk on demand.
    var routines: [Routine] = []

    // MARK: - Durable Automation Receipts

    var recentRuns: [RoutineRun] = []
    /// Test seam for step execution; production uses BotManager sessions.
    var stepExecutor: ((RoutineRunStep) async -> IsolatedTurnOutcome)?
    private static let maxRunsRetained = 200
    private static var defaultRunsFileURL: URL {
        ApexAgentStoragePaths.directory("routine_runs").appendingPathComponent("runs.json")
    }

    private let runsFileURL: URL

    private let scheduler: ExactCronScheduler
    private let ticker: TickerScheduler
    private let heartbeatID = "RoutineManager.heartbeat." + UUID().uuidString

    init(runsFileURL: URL? = nil, scheduler: ExactCronScheduler = .shared, ticker: TickerScheduler = .shared) {
        self.scheduler = scheduler
        self.ticker = ticker
        self.runsFileURL = runsFileURL ?? Self.defaultRunsFileURL
        loadRuns()
    }

    func loadRuns() {
        let file = runsFileURL
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let data = try Data(contentsOf: file)
            let decoded = try JSONDecoder().decode([RoutineRun].self, from: data)
            recentRuns = decoded.map { $0.recoveredAfterRestart() }
        } catch {
            AppLog.error(.routine, "⚠️ Failed to load routine runs: \(error)")
        }
    }

    /// Stage the proposed ledger before publishing it to observers.
    private func persistRuns(_ proposed: [RoutineRun]) -> Bool {
        let file = runsFileURL
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(proposed)
            try data.write(to: file, options: [.atomic])
            return true
        } catch {
            AppLog.error(.routine, "Failed to save routine runs: \(error)")
            return false
        }
    }

    @discardableResult
    func recordRun(_ run: RoutineRun) -> Bool {
        var next = recentRuns
        if let index = next.firstIndex(where: { $0.id == run.id }) {
            next[index] = run
        } else {
            next.insert(run, at: 0)
        }
        var terminalCount = 0
        next = next.filter { receipt in
            if receipt.status.isActive { return true }
            terminalCount += 1
            return terminalCount <= Self.maxRunsRetained
        }
        guard persistRuns(next) else { return false }
        recentRuns = next
        return true
    }

    func clearRuns() {
        let active = recentRuns.filter { $0.status.isActive }
        if persistRuns(active) { recentRuns = active }
    }

    func runReceipts(for routineId: UUID? = nil) -> [RoutineRun] {
        if let routineId {
            return recentRuns.filter { $0.routineId == routineId }
        }
        return recentRuns
    }

    // MARK: - Timer scheduler for time-interval and cron routines

    private struct Registration: Equatable, Sendable {
        let id: UUID
        let name: String
        let prompt: String
        let trigger: RoutineTrigger
        let expression: String?
        let minutes: Int
        let updated: Date

        init?(_ routine: Routine) {
            guard routine.enabled, let identity = routine.scheduleID,
                  routine.trigger == .timeInterval || routine.trigger == .cron else { return nil }
            id = identity
            name = routine.name
            prompt = routine.descriptionText
            trigger = routine.trigger
            expression = routine.cronExpression
            minutes = routine.scheduledMinutes
            updated = routine.updatedAt
        }
    }

    private var active = false
    private var registrations: [UUID: Registration] = [:]
    private(set) var registrationTask: Task<Void, Never>?

    // MARK: - Load / Persist / Toggle / Delete

    func reset() {
        stopScheduledRoutines()
        routines.removeAll()
        modelContext = nil
        botManager = nil
    }

    func loadRoutines() {
        guard let context = modelContext else {
            routines = []
            return
        }
        let descriptor = FetchDescriptor<Routine>(
            sortBy: [SortDescriptor(\Routine.createdAt, order: .forward)]
        )
        do {
            routines = try context.fetch(descriptor)
            if active { reconcileSchedules() }
        } catch {
            AppLog.error(.routine, "⚠️ Failed to load routines: \(error.localizedDescription)")
            routines = []
        }
    }

    func save(_ routine: Routine) {
        guard let context = modelContext else { return }
        if routine.modelContext == nil {
            // A unique-name SwiftData upsert replaces the definition, not its identity.
            // Cached models can be invalid after a context reset.
            let name = routine.name
            var query = FetchDescriptor<Routine>(predicate: #Predicate { $0.name == name })
            query.fetchLimit = 1
            do {
                if let existing = try context.fetch(query).first {
                    routine.scheduleID = existing.scheduleID ?? UUID()
                }
            } catch {
                AppLog.error(.routine, "Failed to resolve schedule identity: \(error.localizedDescription)")
                return
            }
            context.insert(routine)
        }
        guard persist(context) else { return }
        SpotlightIndexer.indexRoutine(
            id: routine.stableUUID.uuidString,
            name: routine.name,
            descriptionText: routine.descriptionText,
            trigger: routine.trigger.rawValue
        )
        loadRoutines()
    }

    func delete(_ routine: Routine) {
        guard let context = modelContext else { return }
        let routineId = routine.stableUUID.uuidString
        context.delete(routine)
        guard persist(context) else { return }
        SpotlightIndexer.removeRoutine(id: routineId)
        loadRoutines()
    }

    func toggle(_ routine: Routine) {
        guard let context = modelContext else { return }
        routine.enabled.toggle()
        routine.updatedAt = Date()
        guard persist(context) else { return }
        loadRoutines()
    }

    private func persist(_ context: ModelContext) -> Bool {
        do {
            try context.save()
            return true
        } catch {
            AppLog.error(.routine, "Routine save failed: \(error)")
            return false
        }
    }

    // MARK: - Execution

    private func makeStepRunner(botManager: BotManager) -> RoutineStepRunner {
        let executorBotManager = botManager
        let fallbackBot = Self.defaultApexBot()
        return RoutineStepRunner { [weak self] step in
            if let stepExecutor = self?.stepExecutor {
                return await stepExecutor(step)
            }
            guard let bot = Self.resolvedBot(for: step, botManager: executorBotManager, fallbackBot: fallbackBot) else {
                return .missingOrchestrator
            }
            return await executorBotManager.session(for: bot).executeIsolatedTurnOutcome(prompt: step.prompt)
        }
    }

    /// Resolves a step target without rerouting explicit bot overrides. A
    /// synthesized default (no persisted bots) is allowed through the fallback.
    static func resolvedBot(
        for step: RoutineRunStep,
        botManager: BotManager,
        fallbackBot: BotProfile
    ) -> BotProfile? {
        if step.usesSyntheticBot == true, let id = step.botID {
            return defaultApexBot(id: id)
        }
        if let id = step.botID {
            return botManager.bot(byId: id) ?? (id == fallbackBot.id ? fallbackBot : nil)
        }
        guard let name = step.botName, !name.isEmpty else { return nil }
        return botManager.botByName(name)
    }

    private func botBinding(
        for step: RoutineStep,
        legacy: Bool,
        defaultBot: BotProfile,
        botManager: BotManager
    ) -> (name: String, id: UUID?, prompt: String, synthetic: Bool?) {
        if let configured = step.botName, !configured.isEmpty {
            if let bot = botManager.botByName(configured) {
                return (bot.name, bot.id, step.prompt, nil)
            }
            // Explicit multi-step targets must never fall back to another bot.
            if !legacy { return (configured, nil, step.prompt, nil) }
        }
        if legacy, let colon = step.prompt.firstIndex(of: ":") {
            let candidate = String(step.prompt[..<colon]).trimmingCharacters(in: .whitespaces)
            if let bot = botManager.botByName(candidate) {
                let prompt = String(step.prompt[step.prompt.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
                return (bot.name, bot.id, prompt, nil)
            }
        }
        // allBots ranks the selected default; a second name lookup would
        // substitute an unpinned namesake from a differently ordered list.
        return (defaultBot.name, defaultBot.id, step.prompt, botManager.allBots.isEmpty ? true : nil)
    }

    private func makeRunSteps(
        for routine: Routine,
        defaultBot: BotProfile,
        botManager: BotManager
    ) -> [RoutineRunStep] {
        let legacy = (routine.stepsJSON?.isEmpty ?? true)
        return routine.stepList.enumerated().map { index, step in
            let binding = botBinding(for: step, legacy: legacy, defaultBot: defaultBot, botManager: botManager)
            return RoutineRunStep(
                index: index, prompt: binding.prompt, botName: binding.name,
                botID: binding.id, usesSyntheticBot: binding.synthetic
            )
        }
    }

    /// Executes a routine immediately by running its steps in order and
    /// capturing each step's output in the run receipt.
    ///
    /// The routine's `descriptionText` is treated as `<BotName>: <prompt>` for
    /// legacy single-step routines; multi-step routines carry explicit steps
    /// and an optional per-step bot override.
    ///
    /// - Parameter routine: the routine to run.
    /// - Returns: the final step output, or `nil` if execution paused/failed.
    func execute(_ routine: Routine, origin: RoutineRunOrigin? = nil, scheduledID: UUID? = nil) async -> String? {
        let ids = Set([scheduledID, routine.scheduleID, routine.stableUUID].compactMap { $0 })
        guard !recentRuns.contains(where: { $0.status.isActive && ids.contains($0.routineId) }) else {
            return nil
        }
        guard let botManager = botManager else {
            AppLog.error(.routine, "⚠️ No BotManager — cannot execute routine '\(routine.name)'")
            let failedRun = RoutineRun(
                routineId: scheduledID ?? routine.stableUUID,
                routineName: routine.name,
                prompt: routine.descriptionText,
                trigger: routine.trigger,
                origin: origin,
                status: .failed,
                startedAt: Date(),
                finishedAt: Date(),
                output: nil,
                error: "BotManager unavailable"
            )
            recordRun(failedRun)
            return nil
        }

        let defaultBot = botManager.allBots.first ?? Self.defaultApexBot()
        let steps = makeRunSteps(for: routine, defaultBot: defaultBot, botManager: botManager)
        guard let first = steps.first, !first.prompt.isEmpty else {
            let failedRun = RoutineRun(
                routineId: scheduledID ?? routine.stableUUID,
                routineName: routine.name,
                prompt: "",
                botId: defaultBot.id,
                trigger: routine.trigger,
                origin: origin,
                status: .failed,
                startedAt: Date(),
                finishedAt: Date(),
                output: nil,
                error: "Routine prompt is empty",
                steps: steps,
                doneCriterion: routine.doneCriterion
            )
            recordRun(failedRun)
            return nil
        }

        let run = RoutineRun(
            routineId: scheduledID ?? routine.stableUUID,
            routineName: routine.name,
            prompt: first.prompt,
            botId: first.botID,
            trigger: routine.trigger,
            origin: origin,
            status: .running,
            startedAt: Date(),
            steps: steps,
            doneCriterion: routine.doneCriterion
        )
        guard recordRun(run) else { return nil }
        return await runSteps(run, from: 0, botManager: botManager)
    }

    private func runSteps(
        _ run: RoutineRun, from index: Int, botManager: BotManager
    ) async -> String? {
        let runner = makeStepRunner(botManager: botManager)
        let result = await runner.runWithCheckpoints(run, startIndex: index, checkpoint: { [weak self] snapshot in
            self?.recordRun(snapshot) ?? false
        })
        if result.status == .paused, recentRuns.first(where: { $0.id == result.id }) != result,
           !recordRun(result), let i = recentRuns.firstIndex(where: { $0.id == result.id }) {
            // Keep this process fail-closed even while storage is unavailable.
            // The disk's last in-flight marker independently protects restart.
            recentRuns[i] = result
        }
        return result.output
    }

    /// Never trust an old sheet/caller snapshot or implicitly retry a step
    /// whose external effects were not confirmed.
    @discardableResult
    func resumeRun(_ supplied: RoutineRun, confirmInterruptedStep: Bool = false) async -> String? {
        guard let current = recentRuns.first(where: { $0.id == supplied.id }),
              current == supplied, current.status == .paused,
              current.interruptedStepNeedsReview != true || confirmInterruptedStep,
              let botManager, let steps = current.steps, !steps.isEmpty
        else { return nil }
        var resumed = current
        resumed.status = .running
        resumed.finishedAt = nil
        resumed.pausedAtStep = nil
        resumed.interruptedStepNeedsReview = nil
        guard recordRun(resumed) else { return nil }
        let start = steps.firstIndex { $0.status != .completed } ?? steps.count
        return await runSteps(resumed, from: start, botManager: botManager)
    }

    /// Older receipts do not include a step boundary. The user can close
    /// that receipt without executing an action or deleting its evidence.
    @discardableResult
    func closeInterruptedLegacyReceipt(_ supplied: RoutineRun) -> Bool {
        guard let current = recentRuns.first(where: { $0.id == supplied.id }),
              current == supplied, current.status == .paused,
              current.interruptedStepNeedsReview == true, current.steps?.isEmpty != false
        else { return false }
        var cancelled = current
        cancelled.status = .cancelled
        cancelled.finishedAt = Date()
        cancelled.pausedAtStep = nil
        cancelled.interruptedStepNeedsReview = nil
        cancelled.error = "Closed without retrying the interrupted legacy run; its prior effects are unknown."
        return recordRun(cancelled)
    }

    /// Persist the router state independently of the text shown by conversation callers.
    @discardableResult
    func finishRun(_ running: RoutineRun, outcome: IsolatedTurnOutcome) -> String? {
        var run = running
        run.finishedAt = Date()
        run.status = .failed
        run.output = nil
        run.error = nil
        switch outcome {
        case .busy:
            run.error = "Bot is busy"
        case .emptyPrompt:
            run.error = "Routine prompt is empty"
        case .missingOrchestrator:
            run.error = "Bot orchestrator unavailable"
        case .routed(.completed(let output)):
            if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                run.error = RuntimeTerminalState.emptyOutput.terminalDescription
            } else {
                run.status = .completed
                run.output = output
            }
        case .routed(let terminal):
            if case .cancelled = terminal { run.status = .cancelled }
            run.error = terminal.terminalDescription
        }
        recordRun(run)
        return run.output
    }

    func runNow(_ routine: Routine) async {
        let runIDs: Set<UUID> = Set([routine.scheduleID, routine.stableUUID].compactMap { $0 })
        if let paused = recentRuns.first(where: { $0.status == .paused && runIDs.contains($0.routineId) }) {
            _ = await resumeRun(paused)
        } else {
            _ = await execute(routine, origin: .manual)
        }
    }

    // MARK: - Scheduled execution

    func startScheduledRoutines() {
        active = true
        reconcileSchedules()
        ticker.register(
            id: heartbeatID,
            policy: PollPolicy(baseInterval: 60, minInterval: 60, maxInterval: 120)
        ) { [weak self] in
            Task { @MainActor in await self?.evaluateHeartbeat() }
            return true
        }
        ticker.start(checkIntervalSeconds: 5)
    }

    func stopScheduledRoutines() {
        active = false
        ticker.unregister(id: heartbeatID)
        reconcileSchedules()
    }

    private func reconcileSchedules() {
        if active, let context = modelContext {
            let legacy = routines.filter { $0.scheduleID == nil }
            if !legacy.isEmpty {
                for routine in legacy { routine.scheduleID = UUID() }
                guard persist(context) else {
                    for routine in legacy { routine.scheduleID = nil }
                    return
                }
            }
        }
        let previous = registrations
        var desired: [UUID: Registration] = [:]
        if active {
            for registration in routines.compactMap(Registration.init) {
                desired[registration.id] = registration
            }
        }
        registrations = desired
        let removed = previous.values.filter { $0.trigger == .cron && desired[$0.id] != $0 }
        let added = desired.values.filter { $0.trigger == .cron && previous[$0.id] != $0 }
        guard !removed.isEmpty || !added.isEmpty else { return }
        // Serialize snapshots so a late unregister cannot remove a newer definition.
        let predecessor = registrationTask
        registrationTask = Task { [weak self, scheduler] in
            await predecessor?.value
            for old in removed { await scheduler.unregister(id: old.id) }
            for entry in added {
                guard self?.registrations[entry.id] == entry, let expression = entry.expression else { continue }
                do {
                    try await scheduler.registerOccurrence(id: entry.id, name: entry.name, expression: expression) { [weak self] date in
                        await self?.fire(entry, at: date)
                    }
                } catch {
                    AppLog.error(.routine, "Cron registration failed: \(error)")
                }
            }
            if !added.isEmpty { await scheduler.start() }
        }
    }

    // Keep the legacy explicit entry point, but never choose an ambiguous namesake.
    func executeCronRoutine(named name: String) async {
        let matches = routines.filter { $0.name == name && $0.enabled && $0.trigger == .cron }
        guard matches.count == 1, let routine = matches.first else { return }
        if let id = routine.scheduleID, let entry = registrations[id] {
            await fire(entry, at: Date())
        } else if routine.cronExpression == nil {
            let runID = routine.scheduleID ?? routine.stableUUID
            if recentRuns.contains(where: { $0.routineId == runID && $0.status == .paused }) {
                AppLog.error(.routine, "Cron run skipped: '\(routine.name)' has a paused run; resume it first.")
                return
            }
            _ = await execute(routine, origin: .cron)
        }
    }

    func evaluateHeartbeat(at now: Date = Date()) async {
        // Cron has a single timer owner. Intervals use their definition's stable
        // time grid so delayed heartbeats and restarts identify the same slot.
        for entry in registrations.values where entry.trigger == .timeInterval && entry.minutes > 0 {
            let interval = Double(entry.minutes) * 60
            let elapsed = floor(now.timeIntervalSince(entry.updated) / interval)
            guard elapsed >= 1 else { continue }
            await fire(entry, at: entry.updated.addingTimeInterval(elapsed * interval))
        }
    }

    private func fire(_ entry: Registration, at occurrence: Date) async {
        guard active, registrations[entry.id] == entry,
              let routine = routines.first(where: { $0.scheduleID == entry.id }),
              Registration(routine) == entry else { return }
        do {
            guard try claim(entry.id, at: occurrence) else { return }
        } catch {
            AppLog.error(.routine, "Scheduled occurrence could not be persisted: \(error)")
            return
        }
        if recentRuns.contains(where: { $0.routineId == entry.id && $0.status == .paused }) {
            AppLog.error(.routine, "Scheduled occurrence skipped: '\(routine.name)' has a paused run; resume it first.")
            return
        }
        _ = await execute(routine, origin: entry.trigger == .cron ? .cron : .interval, scheduledID: entry.id)
    }

    // One high-water mark per routine, independent of bounded/clearable run history.
    // Lock a separate inode so an atomic replacement never drops the advisory lock.
    private func claim(_ id: UUID, at date: Date) throws -> Bool {
        let directory = runsFileURL.appendingPathExtension("occurrences")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(id.uuidString)
        let fd = open(path.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let minute = Int64(floor(date.timeIntervalSince1970 / 60))
        do {
            let last = try JSONDecoder().decode(Int64.self, from: Data(contentsOf: path))
            if minute <= last { return false }
        } catch CocoaError.fileReadNoSuchFile {
            // First occurrence for this persisted ID.
        }
        try JSONEncoder().encode(minute).write(to: path, options: .atomic)
        return true
    }

    // MARK: - Outcome-reactive dispatch

    /// Called by an external observer (e.g. ReflectionManager, tool result
    /// handler) when a failure or success signal is detected.  Runs every
    /// enabled `.onError` / `.onSuccess` routine.
    func dispatchReaction(signal: RoutineTrigger, contextMessage: String) async {
        let candidates = routines.filter { $0.enabled && $0.trigger == signal }
        for routine in candidates {
            _ = await execute(routine, origin: .reaction)
        }
    }

    // MARK: - Message-reactive dispatch

    /// Evaluates and executes any enabled `.onMessage` routines matching the incoming text.
    @discardableResult
    func dispatchOnMessage(text: String, fromBotId: UUID? = nil) async -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        loadRoutines()
        let candidates = routines.filter { $0.enabled && $0.trigger == .onMessage }
        var outputs: [String] = []
        for routine in candidates {
            if let filter = routine.messageFilter, !filter.isEmpty {
                let matches = trimmed.localizedCaseInsensitiveContains(filter)
                if !matches { continue }
            }
            if let out = await execute(routine, origin: .message) {
                outputs.append(out)
            }
        }
        return outputs
    }

    // MARK: - Webhook dispatch (O5)

    /// Fire the enabled `.webhook` routine matching `routineName`. Returns the
    /// assistant response, or nil when no such routine exists / no BotManager
    /// is wired / generation did not produce output in time.
    @discardableResult
    func dispatchWebhook(routineName: String) async -> String? {
        loadRoutines()
        guard let routine = routines.first(where: {
            $0.enabled && $0.trigger == .webhook && $0.name == routineName
        }) else {
            AppLog.error(.routine, "⚠️ No enabled .webhook routine named '\(routineName)'")
            return nil
        }
        return await execute(routine, origin: .webhook)
    }

    // MARK: - Helpers

    private static func defaultApexBot(id: UUID = UUID()) -> BotProfile {
        BotProfile(
            id: id,
            name: "Apex",
            title: "General Assistant",
            descriptionText: "You are Apex, a helpful AI assistant running on this Mac.",
            avatarName: "person.fill",
            isPinned: false
        )
    }

    // MARK: - Markdown Summaries

    public func exportRoutinesSummaryAsMarkdown() -> String {
        guard !routines.isEmpty else {
            return "No automated routines configured."
        }

        var md = "### ⏱️ Configured Automation Routines\n\n"
        md += "| Routine Name | Enabled | Schedule / Trigger | Last Updated |\n"
        md += "|---|---|---|---|\n"

        for r in routines {
            let enabledBadge = r.enabled ? "🟢 Enabled" : "⚪️ Disabled"
            let triggerText = r.effectiveScheduleDescription
            md += "| **\(r.name)** | \(enabledBadge) | `\(triggerText)` | `\(r.updatedAt)` |\n"
        }
        return md
    }

    public func exportRoutineRunsSummary(limit: Int = 20) -> String {
        guard !recentRuns.isEmpty else {
            return "No routine execution receipts recorded."
        }

        let runs = Array(recentRuns.prefix(limit))
        var md = "### 📜 Automation Routine Run Receipts (\(runs.count) entries)\n\n"
        md += "| Routine Name | Status | Duration (s) | Started At |\n"
        md += "|---|---|---|---|\n"

        for run in runs {
            let statusBadge: String
            switch run.status {
            case .completed: statusBadge = "✅ Completed"
            case .failed: statusBadge = "❌ Failed"
            case .paused: statusBadge = "⏸️ Paused"
            case .running: statusBadge = "⏳ Running"
            case .queued: statusBadge = "📋 Queued"
            case .cancelled: statusBadge = "⏹️ Cancelled"
            }
            let durationSeconds = (run.finishedAt?.timeIntervalSince(run.startedAt)) ?? 0.0
            let durationStr = String(format: "%.2f", durationSeconds)
            md += "| **\(run.routineName)** | \(statusBadge) | `\(durationStr)` | `\(run.startedAt)` |\n"
        }
        return md
    }

}

// MARK: - Local one-shot status note (Issue #184)

/// No generic executor: an approval commits this one note to local history.
struct ScheduledLocalNote: Codable, Equatable, Identifiable, Sendable {
    enum Phase: String, Codable, Sendable {
        case scheduled, claimed, pending, published, skipped
        var isTerminal: Bool { self == .published || self == .skipped }
    }

    static let title = "Local status note"
    static let objective = "Prepare a status note for the owner to review."
    static let doneCriterion = "The current approved note appears once in local run history."
    static let reason = "The one-time schedule is due. Only local run history will change."
    static let cost = "$0.00"
    static let defaultNote = "Scheduled check-in: review what changed and decide the next step."

    let scheduleID: UUID
    let id: UUID
    let scheduledAt: Date
    var phase: Phase
    var claimedAt: Date?
    var revision: UUID?
    var note: String?
    var decidedAt: Date?

    var publishedNote: String? { phase == .published ? note : nil }
    var skipReason: String? { phase == .skipped ? "Rejected by owner; nothing was published." : nil }
}

struct ScheduledLocalNoteStore: Sendable {
    enum StoreError: LocalizedError, Equatable {
        case storage, invalidTime, full, active, stale, invalidNote

        var errorDescription: String? {
            switch self {
            case .storage: "Local schedule storage is unavailable. No decision was applied."
            case .invalidTime: "Choose a valid date for the one-time schedule."
            case .full: "Local run history is full. No new schedule was saved."
            case .active: "Finish the existing one-time schedule first."
            case .stale: "The proposal changed or was already decided. Review the current revision."
            case .invalidNote: "Enter a note of 1 to 2,048 UTF-8 bytes using plain text."
            }
        }
    }

    private struct Ledger: Codable {
        var schema = 1
        var entries: [ScheduledLocalNote] = []
    }

    let directory: URL
    private var ledgerURL: URL { directory.appendingPathComponent("scheduled-local-notes-v1.json") }
    private static let maxBytes = 256 * 1024

    func schedule(at date: Date) throws -> [ScheduledLocalNote] {
        guard date.timeIntervalSinceReferenceDate.isFinite else { throw StoreError.invalidTime }
        return try locked { ledger in
            guard !ledger.entries.contains(where: { !$0.phase.isTerminal }) else { throw StoreError.active }
            guard ledger.entries.count < 40 else { throw StoreError.full }
            ledger.entries.append(ScheduledLocalNote(
                scheduleID: UUID(), id: UUID(), scheduledAt: date, phase: .scheduled
            ))
            try persist(ledger)
            return ledger.entries
        }
    }

    /// Called only by the running Mac UI. The claim is persisted before
    /// preparation. A restart can finish the same claim, never create a new run.
    func prepareDue(now: Date = Date()) throws -> [ScheduledLocalNote] {
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else { return [] }
        return try locked { ledger in
            guard let index = ledger.entries.firstIndex(where: { !$0.phase.isTerminal }) else { return ledger.entries }
            if ledger.entries[index].phase == .scheduled && ledger.entries[index].scheduledAt <= now {
                ledger.entries[index].phase = .claimed
                ledger.entries[index].claimedAt = now
                try persist(ledger)
            }
            if ledger.entries[index].phase == .claimed {
                ledger.entries[index].phase = .pending
                ledger.entries[index].revision = UUID()
                ledger.entries[index].note = ScheduledLocalNote.defaultNote
                try persist(ledger)
            }
            return ledger.entries
        }
    }

    func edit(id: UUID, revision: UUID, note: String) throws -> [ScheduledLocalNote] {
        let clean = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf8.count <= 2_048,
              !clean.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
              }) else { throw StoreError.invalidNote }
        return try decide(id: id, revision: revision) {
            $0.note = clean
            $0.revision = UUID()
        }
    }

    func approve(id: UUID, revision: UUID, now: Date = Date()) throws -> [ScheduledLocalNote] {
        try decide(id: id, revision: revision) {
            $0.phase = .published
            $0.decidedAt = now
        }
    }

    func reject(id: UUID, revision: UUID, now: Date = Date()) throws -> [ScheduledLocalNote] {
        try decide(id: id, revision: revision) {
            $0.phase = .skipped
            $0.decidedAt = now
            $0.note = nil
        }
    }

    // One atomic replacement records the decision and its outcome. The local
    // history reads this source directly; there is no second publication write.
    private func decide(id: UUID, revision: UUID, action: (inout ScheduledLocalNote) -> Void) throws -> [ScheduledLocalNote] {
        try locked { ledger in
            guard let index = ledger.entries.firstIndex(where: {
                $0.id == id && $0.phase == .pending && $0.revision == revision && $0.note != nil
            }) else { throw StoreError.stale }
            action(&ledger.entries[index])
            try persist(ledger)
            return ledger.entries
        }
    }

    private func locked<T>(_ body: (inout Ledger) throws -> T) throws -> T {
        guard directory.isFileURL,
              (try? directory.deletingLastPathComponent().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        else { throw StoreError.storage }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
            } catch where !fm.fileExists(atPath: directory.path) {
                throw StoreError.storage
            } catch {}
        }
        let meta = try directory.resourceValues(forKeys: [.volumeIsLocalKey, .isDirectoryKey, .isSymbolicLinkKey])
        let permissions = try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        guard meta.volumeIsLocal == true, meta.isDirectory == true, meta.isSymbolicLink == false,
              let permissions, permissions.intValue & 0o077 == 0 else {
            throw StoreError.storage
        }
        let path = directory.appendingPathComponent("scheduled-local-notes-v1.lock").path
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreError.storage }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw StoreError.storage }
        defer { _ = flock(fd, LOCK_UN) }
        var ledger = try load()
        return try body(&ledger)
    }

    private func load() throws -> Ledger {
        let fd = Darwin.open(ledgerURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return Ledger() }
        guard fd >= 0 else { throw StoreError.storage }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size <= off_t(Self.maxBytes),
              let data = try file.read(upToCount: Self.maxBytes + 1), data.count <= Self.maxBytes,
              let ledger = try? JSONDecoder().decode(Ledger.self, from: data), ledger.schema == 1,
              ledger.entries.count <= 40 else { throw StoreError.storage }
        return ledger
    }

    private func persist(_ ledger: Ledger) throws {
        let data = try JSONEncoder().encode(ledger)
        guard data.count <= Self.maxBytes else { throw StoreError.storage }
        try data.write(to: ledgerURL, options: .atomic)
    }
}

@Observable @MainActor
final class ScheduledLocalNotes {
    static let shared = ScheduledLocalNotes(
        environment: ProcessInfo.processInfo.environment,
        home: FileManager.default.homeDirectoryForCurrentUser
    )

    private let store: ScheduledLocalNoteStore?
    private let forbiddenTestHome: URL?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var tickQueued = false

    init(environment: [String: String], home: URL) {
        let root: URL
        forbiddenTestHome = environment["APEX_TEST_MODE"] == "1" ? home : nil
        if environment["APEX_TEST_MODE"] == "1" {
            guard let workspace = environment["APEX_WORKSPACE"], workspace.hasPrefix("/") else {
                store = nil
                return
            }
            root = URL(fileURLWithPath: workspace, isDirectory: true).standardizedFileURL
            guard root.path != "/" && root.path != home.standardizedFileURL.path else {
                store = nil
                return
            }
        } else {
            root = home
        }
        store = ScheduledLocalNoteStore(directory: root.appendingPathComponent(".apex-local-scheduled-notes", isDirectory: true))
    }

    private(set) var entries: [ScheduledLocalNote] = []
    private(set) var errorMessage: String?
    var active: ScheduledLocalNote? { entries.first { !$0.phase.isTerminal } }
    var pending: ScheduledLocalNote? { active?.phase == .pending ? active : nil }
    var history: [ScheduledLocalNote] { entries.reversed().filter { $0.phase.isTerminal } }

    @discardableResult
    func tick() -> Task<Void, Never>? {
        guard !tickQueued else { return tail }
        return enqueue(isTick: true) { try $0.prepareDue() }
    }

    @discardableResult
    func schedule(at date: Date) -> Task<Void, Never>? {
        enqueue {
            _ = try $0.schedule(at: date)
            return try $0.prepareDue()
        }
    }

    @discardableResult
    func edit(_ proposal: ScheduledLocalNote, note: String) -> Task<Void, Never>? {
        guard let revision = proposal.revision else { return nil }
        return enqueue { try $0.edit(id: proposal.id, revision: revision, note: note) }
    }

    @discardableResult
    func approve(_ proposal: ScheduledLocalNote) -> Task<Void, Never>? {
        guard let revision = proposal.revision else { return nil }
        return enqueue { try $0.approve(id: proposal.id, revision: revision) }
    }

    @discardableResult
    func reject(_ proposal: ScheduledLocalNote) -> Task<Void, Never>? {
        guard let revision = proposal.revision else { return nil }
        return enqueue { try $0.reject(id: proposal.id, revision: revision) }
    }

    private func enqueue(
        isTick: Bool = false,
        _ operation: @escaping @Sendable (ScheduledLocalNoteStore) throws -> [ScheduledLocalNote]
    ) -> Task<Void, Never>? {
        let storageError = ScheduledLocalNoteStore.StoreError.storage.localizedDescription
        guard let store else {
            if errorMessage != storageError { errorMessage = storageError }
            return nil
        }
        if isTick { tickQueued = true }
        let previous = tail
        let forbidden = forbiddenTestHome
        // Order requests and publish their results on MainActor. All filesystem
        // work, including test-workspace validation, executes in the detached task.
        let next = Task { @MainActor [weak self] in
            await previous?.value
            let job = Task.detached(priority: .utility) {
                if let forbidden {
                    let root = store.directory.deletingLastPathComponent().resolvingSymlinksInPath().path
                    guard root != "/", root != forbidden.resolvingSymlinksInPath().path else {
                        throw ScheduledLocalNoteStore.StoreError.storage
                    }
                }
                return try operation(store)
            }
            defer { if isTick { self?.tickQueued = false } }
            do {
                let latest = try await job.value
                guard let self else { return }
                if entries != latest { entries = latest }
                if !isTick || errorMessage == storageError { errorMessage = nil }
            } catch let error as ScheduledLocalNoteStore.StoreError {
                self?.errorMessage = error.localizedDescription
            } catch {
                self?.errorMessage = storageError
            }
        }
        tail = next
        return next
    }
}
