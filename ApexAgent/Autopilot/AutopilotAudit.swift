import Foundation

// MARK: - Autopilot audit loop (#322 core slice)

/// The state of one Autopilot work item as observed by the audit loop.
public enum AutopilotRunState: String, Sendable, Equatable, Codable {
    case pending
    case running
    case completed
    case failed
    case cancelled
}

/// Why a failed run ended. Start failures are safe to retry with a new work
/// item; execution failures are not retried automatically.
public enum AutopilotFailureKind: String, Sendable, Equatable, Codable {
    case startFailure
    case executionFailure
    case cancelled
    case unknown
}

public struct AutopilotRunStatus: Sendable, Equatable, Codable {
    public let workItemID: UUID
    public let state: AutopilotRunState
    public let startedAt: Date?
    public let finishedAt: Date?
    public let failureKind: AutopilotFailureKind
    public let failureMessage: String?

    public init(
        workItemID: UUID,
        state: AutopilotRunState,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        failureKind: AutopilotFailureKind = .unknown,
        failureMessage: String? = nil
    ) {
        self.workItemID = workItemID
        self.state = state
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.failureKind = failureKind
        self.failureMessage = failureMessage
    }
}

public struct AutopilotAuditInput: Sendable, Equatable {
    public let spaceID: UUID
    public let items: [AutopilotWorkItem]
    public let statuses: [UUID: AutopilotRunStatus]
    public let now: Date
    public let stuckAfter: TimeInterval
    /// Finding IDs the live coordinator has already acted on. Re-audits after
    /// a successful action must not create duplicate retries.
    public let recentlyActedFindingIDs: Set<String>

    public init(
        spaceID: UUID,
        items: [AutopilotWorkItem],
        statuses: [UUID: AutopilotRunStatus],
        now: Date,
        stuckAfter: TimeInterval = 60 * 60,
        recentlyActedFindingIDs: Set<String> = []
    ) {
        self.spaceID = spaceID
        self.items = items
        self.statuses = statuses
        self.now = now
        self.stuckAfter = stuckAfter
        self.recentlyActedFindingIDs = recentlyActedFindingIDs
    }
}

public enum AutopilotAuditAction: String, Sendable, Equatable, Codable {
    case requeue
    case escalate
    case ignore
}

public struct AutopilotAuditFinding: Sendable, Equatable, Identifiable {
    public let id: String
    public let workItemID: UUID
    public let title: String
    public let action: AutopilotAuditAction
    public let reason: String
    public let detail: String
    public let suggestedWorkItem: AutopilotWorkItem?
    public let escalation: String?
    public let requiresUserDecision: Bool

    public var isActionable: Bool {
        action != .ignore
    }

    public init(
        id: String,
        workItemID: UUID,
        title: String,
        action: AutopilotAuditAction,
        reason: String,
        detail: String,
        suggestedWorkItem: AutopilotWorkItem? = nil,
        escalation: String? = nil,
        requiresUserDecision: Bool = false
    ) {
        self.id = id
        self.workItemID = workItemID
        self.title = title
        self.action = action
        self.reason = reason
        self.detail = detail
        self.suggestedWorkItem = suggestedWorkItem
        self.escalation = escalation
        self.requiresUserDecision = requiresUserDecision
    }
}

public struct AutopilotAuditReport: Sendable, Equatable {
    public let spaceID: UUID
    public let findings: [AutopilotAuditFinding]
    public let pending: Int
    public let running: Int
    public let completed: Int
    public let failed: Int
    public let cancelled: Int

    public init(
        spaceID: UUID,
        findings: [AutopilotAuditFinding],
        pending: Int,
        running: Int,
        completed: Int,
        failed: Int,
        cancelled: Int
    ) {
        self.spaceID = spaceID
        self.findings = findings
        self.pending = pending
        self.running = running
        self.completed = completed
        self.failed = failed
        self.cancelled = cancelled
    }

    public var actionable: [AutopilotAuditFinding] {
        findings.filter(\.isActionable)
    }

    public var needsAction: Bool {
        !actionable.isEmpty
    }

    public var summary: String {
        guard needsAction else {
            return "Autopilot audit is clean: \(pending) pending, \(running) running, \(completed) completed, \(failed) failed, \(cancelled) cancelled."
        }
        let requeues = findings.filter { $0.action == .requeue }.count
        let escalations = findings.filter { $0.action == .escalate }.count
        return "Autopilot audit needs \(requeues) requeue(s) and \(escalations) escalation(s)."
    }
}

public enum AutopilotAuditEngine {
    public static func detect(_ input: AutopilotAuditInput) -> AutopilotAuditReport {
        var findings: [AutopilotAuditFinding] = []

        for item in input.items {
            let status = input.statuses[item.id] ?? AutopilotRunStatus(
                workItemID: item.id,
                state: .pending
            )

            switch status.state {
            case .pending, .completed:
                continue

            case .running:
                guard let startedAt = status.startedAt,
                      input.now.timeIntervalSince(startedAt) >= input.stuckAfter
                else { continue }
                let finding = makeFinding(
                    item: item,
                    status: status,
                    action: .escalate,
                    reason: "Stuck run",
                    detail: "Work item \"\(item.title)\" has been running for \(Int(input.now.timeIntervalSince(startedAt)))s, beyond the \(Int(input.stuckAfter))s threshold. Escalate to the operator; do not auto-retry a run that may still be executing."
                )
                if !input.recentlyActedFindingIDs.contains(finding.id) {
                    findings.append(finding)
                }

            case .failed:
                let action: AutopilotAuditAction
                let reason: String
                let detail: String
                let requiresUserDecision: Bool
                let escalation: String?
                let suggestedWorkItem: AutopilotWorkItem?

                switch status.failureKind {
                case .startFailure:
                    action = .requeue
                    reason = "Failed to start"
                    detail = "Work item \"\(item.title)\" failed to start: \(status.failureMessage ?? "unknown error"). Retry with a new work-item ID so the queue can dispatch it safely."
                    requiresUserDecision = false
                    escalation = nil
                    suggestedWorkItem = AutopilotWorkItem(
                        id: UUID(),
                        title: item.title,
                        prompt: item.prompt,
                        priority: item.priority,
                        createdAt: input.now
                    )
                case .executionFailure, .unknown:
                    action = .escalate
                    reason = "Execution failure"
                    detail = "Work item \"\(item.title)\" failed during execution: \(status.failureMessage ?? "unknown error"). Escalate for operator review; do not auto-retry an execution failure."
                    requiresUserDecision = true
                    escalation = "Escalate \"\(item.title)\" for operator review after an execution failure."
                    suggestedWorkItem = nil
                case .cancelled:
                    action = .escalate
                    reason = "Cancelled run"
                    detail = "Work item \"\(item.title)\" was cancelled. Escalate; do not auto-restart a cancelled run without an explicit decision."
                    requiresUserDecision = true
                    escalation = "Escalate \"\(item.title)\" after a cancellation."
                    suggestedWorkItem = nil
                }

                let finding = makeFinding(
                    item: item,
                    status: status,
                    action: action,
                    reason: reason,
                    detail: detail,
                    suggestedWorkItem: suggestedWorkItem,
                    escalation: escalation,
                    requiresUserDecision: requiresUserDecision
                )
                if !input.recentlyActedFindingIDs.contains(finding.id) {
                    findings.append(finding)
                }

            case .cancelled:
                let finding = makeFinding(
                    item: item,
                    status: status,
                    action: .escalate,
                    reason: "Cancelled run",
                    detail: "Work item \"\(item.title)\" was cancelled. Escalate; do not auto-restart a cancelled run without an explicit decision.",
                    escalation: "Escalate \"\(item.title)\" after a cancellation.",
                    requiresUserDecision: true
                )
                if !input.recentlyActedFindingIDs.contains(finding.id) {
                    findings.append(finding)
                }
            }
        }

        findings.sort { lhs, rhs in
            if lhs.action != rhs.action {
                return lhs.action == .requeue
            }
            return lhs.workItemID.uuidString < rhs.workItemID.uuidString
        }

        return AutopilotAuditReport(
            spaceID: input.spaceID,
            findings: findings,
            pending: input.items.filter { (input.statuses[$0.id]?.state ?? .pending) == .pending }.count,
            running: input.items.filter { (input.statuses[$0.id]?.state ?? .pending) == .running }.count,
            completed: input.items.filter { (input.statuses[$0.id]?.state ?? .pending) == .completed }.count,
            failed: input.items.filter { (input.statuses[$0.id]?.state ?? .pending) == .failed }.count,
            cancelled: input.items.filter { (input.statuses[$0.id]?.state ?? .pending) == .cancelled }.count
        )
    }

    private static func makeFinding(
        item: AutopilotWorkItem,
        status: AutopilotRunStatus,
        action: AutopilotAuditAction,
        reason: String,
        detail: String,
        suggestedWorkItem: AutopilotWorkItem? = nil,
        escalation: String? = nil,
        requiresUserDecision: Bool = false
    ) -> AutopilotAuditFinding {
        let id = [
            item.id.uuidString,
            status.state.rawValue,
            status.failureKind.rawValue,
            action.rawValue,
            status.failureMessage ?? ""
        ].joined(separator: "|")
        return AutopilotAuditFinding(
            id: id,
            workItemID: item.id,
            title: item.title,
            action: action,
            reason: reason,
            detail: detail,
            suggestedWorkItem: suggestedWorkItem,
            escalation: escalation,
            requiresUserDecision: requiresUserDecision
        )
    }
}