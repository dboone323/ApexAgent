import XCTest
@testable import ApexAgentCore

private func money(_ value: String) -> Decimal {
    Decimal(string: value) ?? 0
}

private func auditRecord(
    id: String,
    agent: String,
    model: String?,
    outcome: RunOutcome,
    promptTokens: Int,
    completionTokens: Int,
    cost: Decimal,
    valuePoints: Int = 0,
    at: Date = Date(timeIntervalSince1970: 1_800_000_000)
) -> RunUsageRecord {
    RunUsageRecord(
        runID: id,
        agentID: agent,
        modelID: model,
        startedAt: at,
        outcome: outcome,
        promptTokens: promptTokens,
        completionTokens: completionTokens,
        totalTokens: promptTokens + completionTokens,
        costUSD: cost,
        valuePoints: valuePoints
    )
}

final class AutopilotAuditCostTests: XCTestCase {
    private func status(
        _ id: UUID,
        state: AutopilotRunState,
        startedAt: Date? = nil,
        failureKind: AutopilotFailureKind = .unknown,
        failureMessage: String? = nil
    ) -> AutopilotRunStatus {
        AutopilotRunStatus(
            workItemID: id,
            state: state,
            startedAt: startedAt,
            failureKind: failureKind,
            failureMessage: failureMessage
        )
    }

    func testAuditRequeuesStartFailureAndEscalatesEverythingElse() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let startFailure = UUID()
        let executionFailure = UUID()
        let cancelled = UUID()
        let stuck = UUID()
        let pending = UUID()
        let completed = UUID()

        let items = [
            AutopilotWorkItem(id: startFailure, title: "Start failure", prompt: "start", createdAt: now.addingTimeInterval(-1000)),
            AutopilotWorkItem(id: executionFailure, title: "Execution failure", prompt: "exec", createdAt: now.addingTimeInterval(-900)),
            AutopilotWorkItem(id: cancelled, title: "Cancelled", prompt: "cancel", createdAt: now.addingTimeInterval(-800)),
            AutopilotWorkItem(id: stuck, title: "Stuck", prompt: "stuck", createdAt: now.addingTimeInterval(-700)),
            AutopilotWorkItem(id: pending, title: "Pending", prompt: "pending", createdAt: now.addingTimeInterval(-600)),
            AutopilotWorkItem(id: completed, title: "Completed", prompt: "done", createdAt: now.addingTimeInterval(-500))
        ]

        let input = AutopilotAuditInput(
            spaceID: UUID(),
            items: items,
            statuses: [
                startFailure: status(startFailure, state: .failed, failureKind: .startFailure, failureMessage: "spawn failed"),
                executionFailure: status(executionFailure, state: .failed, failureKind: .executionFailure, failureMessage: "model error"),
                cancelled: status(cancelled, state: .cancelled, failureKind: .cancelled, failureMessage: "operator cancelled"),
                stuck: status(stuck, state: .running, startedAt: now.addingTimeInterval(-3_600)),
                pending: status(pending, state: .pending),
                completed: status(completed, state: .completed)
            ],
            now: now,
            stuckAfter: 1_800
        )

        let report = AutopilotAuditEngine.detect(input)
        XCTAssertEqual(report.findings.count, 4)
        XCTAssertEqual(report.pending, 1)
        XCTAssertEqual(report.running, 1)
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.failed, 2)
        XCTAssertEqual(report.cancelled, 1)

        let start = try? XCTUnwrap(report.findings.first { $0.workItemID == startFailure })
        XCTAssertEqual(start?.action, .requeue)
        XCTAssertEqual(start?.reason, "Failed to start")
        XCTAssertFalse(start?.requiresUserDecision ?? true)
        let suggested = try? XCTUnwrap(start?.suggestedWorkItem)
        XCTAssertEqual(suggested?.title, "Start failure")
        XCTAssertEqual(suggested?.prompt, "start")
        XCTAssertEqual(suggested?.priority, 0)
        XCTAssertNotEqual(suggested?.id, startFailure)

        let execution = report.findings.first { $0.workItemID == executionFailure }
        XCTAssertEqual(execution?.action, .escalate)
        XCTAssertEqual(execution?.reason, "Execution failure")
        XCTAssertTrue(execution?.requiresUserDecision ?? false)
        XCTAssertNil(execution?.suggestedWorkItem)

        let cancellation = report.findings.first { $0.workItemID == cancelled }
        XCTAssertEqual(cancellation?.action, .escalate)
        XCTAssertEqual(cancellation?.reason, "Cancelled run")

        let stuckFinding = report.findings.first { $0.workItemID == stuck }
        XCTAssertEqual(stuckFinding?.action, .escalate)
        XCTAssertEqual(stuckFinding?.reason, "Stuck run")
        XCTAssertTrue(stuckFinding?.detail.contains("3600") ?? false)
    }

    func testAuditDoesNotDuplicateAlreadyActedFindings() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let startFailure = UUID()
        let item = AutopilotWorkItem(id: startFailure, title: "Retry me", prompt: "prompt", createdAt: now)
        let input = AutopilotAuditInput(
            spaceID: UUID(),
            items: [item],
            statuses: [
                startFailure: status(startFailure, state: .failed, failureKind: .startFailure, failureMessage: "spawn failed")
            ],
            now: now,
            stuckAfter: 60
        )
        let first = AutopilotAuditEngine.detect(input)
        let acted = Set(first.findings.map(\.id))
        let second = AutopilotAuditEngine.detect(
            AutopilotAuditInput(
                spaceID: input.spaceID,
                items: input.items,
                statuses: input.statuses,
                now: input.now,
                stuckAfter: input.stuckAfter,
                recentlyActedFindingIDs: acted
            )
        )
        XCTAssertTrue(second.findings.isEmpty)
        XCTAssertFalse(second.needsAction)
    }

    func testAuditIgnoresHealthyWorkAndMissingStatusesAsPending() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pending = UUID()
        let completed = UUID()
        let items = [
            AutopilotWorkItem(id: pending, title: "Pending", prompt: "p", createdAt: now),
            AutopilotWorkItem(id: completed, title: "Done", prompt: "d", createdAt: now)
        ]
        let report = AutopilotAuditEngine.detect(
            AutopilotAuditInput(
                spaceID: UUID(),
                items: items,
                statuses: [
                    pending: status(pending, state: .pending),
                    completed: status(completed, state: .completed)
                ],
                now: now,
                stuckAfter: 60
            )
        )
        XCTAssertTrue(report.findings.isEmpty)
        XCTAssertEqual(report.pending, 1)
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.summary, "Autopilot audit is clean: 1 pending, 0 running, 1 completed, 0 failed, 0 cancelled.")
    }

    func testCostTotalsAndBreakdownsByAgentModelAndRun() {
        let records = [
            auditRecord(id: "r1", agent: "agent-a", model: "model-m", outcome: .completed, promptTokens: 100, completionTokens: 50, cost: 1.25, valuePoints: 2),
            auditRecord(id: "r2", agent: "agent-b", model: "model-m", outcome: .completed, promptTokens: 50, completionTokens: 25, cost: 0.75, valuePoints: 1),
            auditRecord(id: "r3", agent: "agent-a", model: "model-n", outcome: .failed, promptTokens: 10, completionTokens: 5, cost: 0.10),
            auditRecord(id: "r4", agent: "agent-b", model: "model-n", outcome: .running, promptTokens: 5, completionTokens: 0, cost: 0.00)
        ]
        let tracker = CostValueTracker(records: records)
        let totals = tracker.report.totals

        XCTAssertEqual(totals.runs, 4)
        XCTAssertEqual(totals.completedRuns, 2)
        XCTAssertEqual(totals.failedRuns, 1)
        XCTAssertEqual(totals.cancelledRuns, 0)
        XCTAssertEqual(totals.runningRuns, 1)
        XCTAssertEqual(totals.tokens, 245)
        XCTAssertEqual(totals.costUSD, money("2.10"))
        XCTAssertEqual(totals.valuePoints, 3)
        XCTAssertEqual(totals.costPerCompletedRun, money("2.10") / 2)

        XCTAssertEqual(tracker.report.byAgent.map(\.key), ["agent-a", "agent-b"])
        let agentA = try? XCTUnwrap(tracker.report.byAgent.first { $0.key == "agent-a" })
        XCTAssertEqual(agentA?.totals.runs, 2)
        XCTAssertEqual(agentA?.totals.costUSD, money("1.35"))
        XCTAssertEqual(tracker.report.byModel.map(\.key), ["model-m", "model-n"])
        let modelM = try? XCTUnwrap(tracker.report.byModel.first { $0.key == "model-m" })
        XCTAssertEqual(modelM?.totals.completedRuns, 2)
        XCTAssertEqual(modelM?.totals.costUSD, money("2.00"))
        XCTAssertEqual(tracker.report.byRun.map(\.key), ["r1", "r2", "r3", "r4"])
        XCTAssertEqual(tracker.totals(for: .agent, key: "agent-b").runs, 2)
        XCTAssertEqual(tracker.totals(for: .model, key: "model-n").failedRuns, 1)
        XCTAssertEqual(tracker.totals(for: .run, key: "r4").runningRuns, 1)
    }

    func testCostBudgetAlertsAtThresholdAndExceededAndUncapped() {
        let tracker = CostValueTracker(records: [
            auditRecord(id: "r1", agent: "agent-a", model: "model-m", outcome: .completed, promptTokens: 100, completionTokens: 50, cost: 1.35)
        ])

        let approaching = tracker.budget(for: .agent, key: "agent-a", limitUSD: 1.40)
        XCTAssertFalse(approaching.isExceeded)
        XCTAssertTrue(approaching.isApproachingLimit)
        XCTAssertNotNil(approaching.alertMessage)
        XCTAssertEqual(approaching.alertMessage, "agent:agent-a has reached 96% of its $1.40 cap.")

        let exceeded = tracker.budget(for: .agent, key: "agent-a", limitUSD: 1.30)
        XCTAssertTrue(exceeded.isExceeded)
        XCTAssertFalse(exceeded.isApproachingLimit)
        XCTAssertNotNil(exceeded.alertMessage)

        let uncapped = tracker.budget(for: .agent, key: "agent-a", limitUSD: 0)
        XCTAssertTrue(uncapped.isUncapped)
        XCTAssertNil(uncapped.alertMessage)
        XCTAssertEqual(uncapped.utilizationPercent, 100)
    }

    func testDefaultBudgetThresholdUsesPercentScale() {
        let tracker = CostValueTracker(records: [
            auditRecord(id: "r1", agent: "agent-a", model: "model-m", outcome: .completed, promptTokens: 10, completionTokens: 5, cost: 1.00)
        ])
        let nearlyFree = tracker.budget(for: .agent, key: "agent-a", limitUSD: 100)
        XCTAssertFalse(nearlyFree.isApproachingLimit)
        XCTAssertNil(nearlyFree.alertMessage)

        let approaching = tracker.budget(for: .agent, key: "agent-a", limitUSD: 1.20)
        XCTAssertTrue(approaching.isApproachingLimit)
        XCTAssertNotNil(approaching.alertMessage)
    }

    func testCancelledStateRequiresUserDecision() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cancelled = UUID()
        let item = AutopilotWorkItem(id: cancelled, title: "Cancelled work", prompt: "p", createdAt: now)
        let report = AutopilotAuditEngine.detect(
            AutopilotAuditInput(
                spaceID: UUID(),
                items: [item],
                statuses: [cancelled: status(cancelled, state: .cancelled, failureKind: .cancelled, failureMessage: "operator cancelled")],
                now: now,
                stuckAfter: 60
            )
        )
        let finding = try? XCTUnwrap(report.findings.first)
        XCTAssertEqual(finding?.action, .escalate)
        XCTAssertTrue(finding?.requiresUserDecision ?? false)
        XCTAssertNotNil(finding?.escalation)
    }

    func testEmptyCostTrackerIsZeroAndBudgetIsQuiet() throws {
        let tracker = CostValueTracker(records: [])
        XCTAssertEqual(tracker.report.totals, .zero)
        XCTAssertTrue(tracker.report.byAgent.isEmpty)
        let budget = tracker.budget(for: .run, key: "missing", limitUSD: 1.00)
        XCTAssertFalse(budget.isExceeded)
        XCTAssertFalse(budget.isApproachingLimit)
        XCTAssertNil(budget.alertMessage)
    }
}