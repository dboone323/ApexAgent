import Foundation
import SwiftData

// MARK: - RoutineRun: a receipt for one execution of a Routine
//
// RoutineManager.execute() is fire-and-forget today. A run receipt snapshots
// the work so an edited/deleted definition cannot rewrite history, and lets
// the UI (and, later, webhooks) show queued → running → completed/failed/cancelled
// with the output/error that ended it.

enum RoutineRunStatus: String, Codable, Sendable {
    case queued = "queued"
    case running = "running"
    case completed = "completed"
    case failed = "failed"
    case paused = "paused"
    case cancelled = "cancelled"

    var isActive: Bool { self == .queued || self == .running || self == .paused }
}

enum RoutineRunStepStatus: String, Codable, Sendable {
    case pending = "pending"
    case running = "running"
    case completed = "completed"
    case failed = "failed"
    case paused = "paused"
    case cancelled = "cancelled"

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .paused, .cancelled:
            return true
        case .pending, .running:
            return false
        }
    }
}

struct RoutineRunStep: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let index: Int
    let prompt: String
    let botName: String?
    let botID: UUID?
    var status: RoutineRunStepStatus
    var startedAt: Date?
    var finishedAt: Date?
    var output: String?
    var error: String?

    init(
        id: UUID = UUID(),
        index: Int,
        prompt: String,
        botName: String? = nil,
        botID: UUID? = nil,
        status: RoutineRunStepStatus = .pending,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        output: String? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.index = index
        self.prompt = prompt
        self.botName = botName
        self.botID = botID
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.output = output
        self.error = error
    }
}

/// Sequential step executor. Pure orchestration so tests can inject outcomes
/// without a live BotManager; RoutineManager supplies the bot/session closure.
@MainActor
struct RoutineStepRunner {
    let execute: (RoutineRunStep) async -> IsolatedTurnOutcome

    func run(
        _ initial: RoutineRun,
        startIndex: Int,
        persist: ((RoutineRun) async -> Void)? = nil
    ) async -> RoutineRun {
        var run = initial
        guard var steps = run.steps, !steps.isEmpty else {
            run.status = .failed
            run.error = "Routine has no steps"
            run.finishedAt = Date()
            return run
        }

        let lower = max(0, min(startIndex, steps.count))
        for index in lower..<steps.count {
            var step = steps[index]
            step.status = .running
            step.startedAt = Date()
            step.finishedAt = nil
            step.output = nil
            step.error = nil

            let outcome = await execute(step)
            switch outcome {
            case .emptyPrompt:
                step.status = .failed
                step.error = "Routine step prompt is empty"
                step.finishedAt = Date()
            case .busy:
                step.status = .paused
                step.error = "Bot is busy"
            case .missingOrchestrator:
                step.status = .failed
                step.error = "Bot orchestrator unavailable"
                step.finishedAt = Date()
            case .routed(let terminal):
                switch terminal {
                case .completed(let output):
                    if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        step.status = .failed
                        step.error = RuntimeTerminalState.emptyOutput.terminalDescription
                        step.finishedAt = Date()
                    } else {
                        step.status = .completed
                        step.output = output
                        step.finishedAt = Date()
                    }
                case .failed:
                    step.status = .failed
                    step.error = terminal.terminalDescription
                    step.finishedAt = Date()
                case .cancelled:
                    step.status = .cancelled
                    step.error = terminal.terminalDescription
                    step.finishedAt = Date()
                case .timedOut:
                    step.status = .paused
                    step.error = terminal.terminalDescription
                case .emptyOutput:
                    step.status = .failed
                    step.error = terminal.terminalDescription
                    step.finishedAt = Date()
                case .fallbackExhausted:
                    step.status = .paused
                    step.error = terminal.terminalDescription
                }
            }

            steps[index] = step
            run.steps = steps
            await persist?(run)

            guard step.status == .completed else {
                run.status = step.status == .paused ? .paused : (step.status == .cancelled ? .cancelled : .failed)
                run.pausedAtStep = step.status == .paused ? index : nil
                run.finishedAt = step.status == .paused ? nil : Date()
                run.output = step.output ?? steps.last?.output
                run.error = step.error
                return run
            }
        }

        run.status = .completed
        run.finishedAt = Date()
        run.output = steps.last?.output
        run.error = nil
        run.pausedAtStep = nil
        await persist?(run)
        return run
    }
}

enum RoutineRunOrigin: String, Codable, Sendable {
    case manual = "Run Now"
    case commandLine = "Command line"
    case interval = "Interval"
    case cron = "Cron"
    case reaction = "Outcome reaction"
    case message = "Message"
    case webhook = "Webhook"
}

/// A snapshot of one routine execution, keyed independently of the Routine so
/// history survives edits/deletes. Lightweight — not currently backed by
/// SwiftData (kept as a value type so tests and the UI can share it freely).
struct RoutineRun: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let routineId: UUID
    let routineName: String
    /// Snapshot the work so an edited/deleted definition cannot rewrite history.
    let prompt: String
    let botId: UUID?
    let trigger: RoutineTrigger
    let origin: RoutineRunOrigin?
    var status: RoutineRunStatus
    var startedAt: Date
    var finishedAt: Date?
    var output: String?
    var error: String?
    /// Per-step receipts for multi-step routines. Older receipts have nil and
    /// remain valid; the runner populates them before completing a run.
    var steps: [RoutineRunStep]? = nil
    var doneCriterion: String? = nil
    var pausedAtStep: Int? = nil

    init(
        id: UUID = UUID(),
        routineId: UUID,
        routineName: String,
        prompt: String,
        botId: UUID? = nil,
        trigger: RoutineTrigger = .manual,
        origin: RoutineRunOrigin? = nil,
        status: RoutineRunStatus = .queued,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        output: String? = nil,
        error: String? = nil,
        steps: [RoutineRunStep]? = nil,
        doneCriterion: String? = nil,
        pausedAtStep: Int? = nil
    ) {
        self.id = id
        self.routineId = routineId
        self.routineName = routineName
        self.prompt = prompt
        self.botId = botId
        self.trigger = trigger
        self.origin = origin
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.output = output
        self.error = error
        self.steps = steps
        self.doneCriterion = doneCriterion
        self.pausedAtStep = pausedAtStep
    }

    var originLabel: String { origin?.rawValue ?? "Not recorded" }

    var duration: TimeInterval? {
        guard let finishedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }

    var formattedDuration: String {
        guard let duration else { return "Running..." }
        if duration < 1.0 {
            return String(format: "%.0f ms", duration * 1000)
        } else if duration < 60.0 {
            return String(format: "%.1f s", duration)
        } else {
            let mins = Int(duration) / 60
            let secs = Int(duration) % 60
            return "\(mins)m \(secs)s"
        }
    }
}

extension RoutineRunStatus {
    public var badge: String {
        switch self {
        case .queued: return "⏳ Queued"
        case .running: return "⚡️ Running"
        case .completed: return "✅ Completed"
        case .failed: return "❌ Failed"
        case .paused: return "⏸️ Paused"
        case .cancelled: return "🚫 Cancelled"
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        case .queued, .running, .paused: return false
        }
    }
}

extension RoutineRun {
    public func formatAsMarkdown() -> String {
        var md = "### 🔁 Routine Run: `\(routineName)` — \(status.badge)\n\n"
        md += "| Field | Value |\n"
        md += "|---|---|\n"
        md += "| Status | \(status.badge) |\n"
        md += "| Trigger | `\(trigger.rawValue)` |\n"
        md += "| Started by | \(originLabel) |\n"
        md += "| Started | `\(startedAt)` |\n"
        md += "| Duration | `\(formattedDuration)` |\n"
        if let criterion = doneCriterion, !criterion.isEmpty {
            md += "| Done when | \(criterion) |\n"
        }
        if let steps, !steps.isEmpty {
            let completed = steps.filter { $0.status == .completed }.count
            md += "| Steps | \(completed)/\(steps.count) completed"
            if let pausedAt = pausedAtStep, pausedAt < steps.count {
                md += " — paused at step \(pausedAt + 1)"
            }
            md += " |\n"
        }
        if let out = output, !out.isEmpty {
            md += "| Output | \(String(out.prefix(200)).replacingOccurrences(of: "|", with: "\\|")) |\n"
        }
        if let err = error, !err.isEmpty {
            md += "| Error | \(String(err.prefix(200)).replacingOccurrences(of: "|", with: "\\|")) |\n"
        }
        return md
    }

    /// Terminal-state guard: only terminal runs may carry finishedAt.
    public var isConsistent: Bool {
        if status.isTerminal { return true }
        return finishedAt == nil
    }
}
