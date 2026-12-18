import Foundation

// MARK: - Autopilot core (first #178 slice)
//
// A Space-resident agent session with an explicit tool scope, plus a per-Space
// queue that owns pending work and dispatches the next item only after the
// current item reaches a terminal state. This is the seam the existing
// checkpoint/budget substrate will supervise; it does not reimplement either.

public enum AutopilotError: Error, Equatable, Sendable, LocalizedError {
    case emptyWorkItem
    case emptyIdentity
    case spaceMismatch(spaceID: UUID, sessionSpaceID: UUID)
    case invalidMaxItems
    case duplicateWorkItem(UUID)
    case notRunning(UUID)
    case runnerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyWorkItem:
            return "Autopilot work item needs a non-empty title and prompt."
        case .emptyIdentity:
            return "Autopilot agent identity needs a non-empty display name and memory namespace."
        case .spaceMismatch(let spaceID, let sessionSpaceID):
            return "Autopilot queue belongs to space \(spaceID.uuidString), not \(sessionSpaceID.uuidString)."
        case .invalidMaxItems:
            return "Autopilot maxItems must be greater than zero."
        case .duplicateWorkItem(let id):
            return "Autopilot work item \(id.uuidString) has already been enqueued or completed."
        case .notRunning(let id):
            return "Autopilot item \(id.uuidString) is not the active claim."
        case .runnerFailed(let message):
            return "Autopilot agent runner failed: \(message)"
        }
    }
}

/// Explicit tool scope for an autopilot agent. The default is read-only:
/// destructive tools are denied unless the policy explicitly allows them.
public struct AutopilotToolPolicy: Sendable, Equatable {
    public static let destructiveTools: Set<String> = [
        // Mirrors the high-risk entries in AgentSecurity.toolRiskMap. The core
        // target cannot import the app target, so the canonical list is kept
        // here explicitly; adding a high-risk tool to one without the other
        // would silently allow it under the default read-only policy.
        "run_shell_command",
        "computer_use",
        "github",
        "discord_bot",
        "discord_webhook",
        "manage_sandbox",
        "simctl",
        "mail_automation",
        "deep_link",
        "execute_dynamic_tool",
        "delete_file",
        "write_file",
        "run_applescript",
        "create_skill",
        "control_app",
        "control_accessibility",
        "control_browser",
        "patch_file",
        "dispatch_swarm",
        "calendar",
        "reminders",
        "run_shortcut",
        // Legacy alias for patch_file.
        "apply_patch"
    ]

    public let allowedTools: Set<String>
    public let deniedTools: Set<String>
    public let allowDestructiveTools: Bool

    public init(
        allowedTools: Set<String>,
        deniedTools: Set<String> = [],
        allowDestructiveTools: Bool = false
    ) {
        self.allowedTools = allowedTools
        self.deniedTools = deniedTools
        self.allowDestructiveTools = allowDestructiveTools
    }

    public func permits(_ tool: String) -> Bool {
        guard allowedTools.contains(tool), !deniedTools.contains(tool) else { return false }
        if Self.destructiveTools.contains(tool) {
            return allowDestructiveTools
        }
        return true
    }
}

/// A long-lived agent identity inside one Space. The session carries the
/// participant/identity and the memory namespace; it does not own the queue.
public struct AutopilotAgentSession: Sendable, Equatable {
    public let sessionID: UUID
    public let spaceID: UUID
    public let participantID: UUID
    public let displayName: String
    public let memoryNamespace: String
    public let toolPolicy: AutopilotToolPolicy

    private init(
        sessionID: UUID = UUID(),
        spaceID: UUID,
        participantID: UUID,
        displayName: String,
        memoryNamespace: String,
        toolPolicy: AutopilotToolPolicy
    ) {
        self.sessionID = sessionID
        self.spaceID = spaceID
        self.participantID = participantID
        self.displayName = displayName
        self.memoryNamespace = memoryNamespace
        self.toolPolicy = toolPolicy
    }

    public static func make(
        spaceID: UUID,
        participantID: UUID,
        displayName: String,
        memoryNamespace: String,
        allowedTools: Set<String>,
        deniedTools: Set<String> = [],
        allowDestructiveTools: Bool = false
    ) throws -> AutopilotAgentSession {
        guard !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !memoryNamespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AutopilotError.emptyIdentity
        }
        return AutopilotAgentSession(
            spaceID: spaceID,
            participantID: participantID,
            displayName: displayName,
            memoryNamespace: memoryNamespace,
            toolPolicy: AutopilotToolPolicy(
                allowedTools: allowedTools,
                deniedTools: deniedTools,
                allowDestructiveTools: allowDestructiveTools
            )
        )
    }

    public func authorizes(_ tool: String) -> Bool {
        toolPolicy.permits(tool)
    }
}

public struct AutopilotWorkItem: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let prompt: String
    public let priority: Int
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        prompt: String,
        priority: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.priority = priority
        self.createdAt = createdAt
    }
}

public enum AutopilotRunOutcome: String, Sendable, Equatable {
    case completed
    case idle
    case paused
    case failed
    case limitReached
    case busy
}

public struct AutopilotRunSummary: Sendable, Equatable {
    public let outcome: AutopilotRunOutcome
    public let processed: Int
    public let pending: Int
    public let completed: Int
    public let failed: Int
}

public struct AutopilotQueueSnapshot: Sendable, Equatable {
    public let spaceID: UUID
    public let pending: [UUID]
    public let completed: [UUID]
    public let failed: [UUID]
    public let running: UUID?
    public let paused: Bool
}

public protocol AutopilotAgentRunner: Sendable {
    func run(
        _ item: AutopilotWorkItem,
        using session: AutopilotAgentSession
    ) async throws -> String
}

/// Per-Space queue ownership. Claims are actor-serialized, so two callers
/// cannot dispatch the same item. The queue stops on an explicit pause, on a
/// runner failure without retry, or when a fresh audit finds no pending work.
public actor AutopilotQueue {
    public let spaceID: UUID

    private var pending: [AutopilotWorkItem]
    private var completed: [UUID: String] = [:]
    private var failed: [UUID: String] = [:]
    private var completedOrder: [UUID] = []
    private var failedOrder: [UUID] = []
    private var runningID: UUID?
    private var paused = false
    private var isRunning = false
    private var acceptedIDs: Set<UUID> = []

    public init(spaceID: UUID) {
        self.spaceID = spaceID
        self.pending = []
    }

    public func enqueue(_ item: AutopilotWorkItem) throws {
        guard !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !item.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AutopilotError.emptyWorkItem
        }
        guard !acceptedIDs.contains(item.id) else {
            throw AutopilotError.duplicateWorkItem(item.id)
        }
        acceptedIDs.insert(item.id)
        pending.append(item)
    }

    public func pause() {
        paused = true
    }

    public func resume() {
        paused = false
    }

    public func snapshot() -> AutopilotQueueSnapshot {
        AutopilotQueueSnapshot(
            spaceID: spaceID,
            pending: pending.map(\.id),
            completed: completedOrder,
            failed: failedOrder,
            running: runningID,
            paused: paused
        )
    }

    /// Dispatches pending items in priority order (highest first), then oldest,
    /// then stable UUID order. Returns when the queue drains, hits `maxItems`,
    /// is paused, or a runner fails. A runner failure marks the item failed and
    /// stops dispatch; the queue never retries it automatically.
    @discardableResult
    public func run(
        using runner: any AutopilotAgentRunner,
        session: AutopilotAgentSession,
        maxItems: Int? = nil
    ) async throws -> AutopilotRunSummary {
        guard session.spaceID == spaceID else {
            throw AutopilotError.spaceMismatch(spaceID: spaceID, sessionSpaceID: session.spaceID)
        }
        if let maxItems, maxItems <= 0 {
            throw AutopilotError.invalidMaxItems
        }
        // Actor methods are reentrant across awaits. Claim state is not a
        // mutex, so take an explicit run lock before the first suspension;
        // a second caller must not enter and overwrite runningID.
        guard !isRunning else {
            return makeSummary(.busy, processed: 0)
        }
        isRunning = true
        defer { isRunning = false }

        var processed = 0
        while true {
            if paused {
                return makeSummary(.paused, processed: processed)
            }
            guard let item = claimNext() else {
                let outcome: AutopilotRunOutcome
                if pending.isEmpty {
                    outcome = processed == 0 ? .idle : .completed
                } else {
                    outcome = .limitReached
                }
                return makeSummary(outcome, processed: processed)
            }

            do {
                let output = try await runner.run(item, using: session)
                complete(item.id, output: output)
                processed += 1
            } catch {
                fail(item.id, error: error.localizedDescription)
                return makeSummary(.failed, processed: processed)
            }

            if let maxItems, processed >= maxItems {
                let outcome: AutopilotRunOutcome = pending.isEmpty ? .completed : .limitReached
                return makeSummary(outcome, processed: processed)
            }
        }
    }

    private func claimNext() -> AutopilotWorkItem? {
        guard !paused, !pending.isEmpty else { return nil }
        pending.sort { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let item = pending.removeFirst()
        runningID = item.id
        return item
    }

    private func complete(_ id: UUID, output: String) {
        guard runningID == id else { return }
        completed[id] = output
        completedOrder.append(id)
        runningID = nil
    }

    private func fail(_ id: UUID, error: String) {
        guard runningID == id else { return }
        failed[id] = error
        failedOrder.append(id)
        runningID = nil
    }

    private func makeSummary(
        _ outcome: AutopilotRunOutcome,
        processed: Int
    ) -> AutopilotRunSummary {
        AutopilotRunSummary(
            outcome: outcome,
            processed: processed,
            pending: pending.count,
            completed: completedOrder.count,
            failed: failedOrder.count
        )
    }
}