import Foundation

// MARK: - Autopilot cost/value tracking (#322 core slice)

public enum RunOutcome: String, Sendable, Equatable, Codable {
    case completed
    case failed
    case cancelled
    case running
}

/// One recorded run's cost/value observation. Costs are app estimates, not
/// invoices; missing measurements stay zero here only when the caller has no
/// data, and totals expose coverage counts so partial records remain visible.
public struct RunUsageRecord: Sendable, Equatable, Codable {
    public let runID: String
    public let agentID: String
    public let modelID: String?
    public let spaceID: UUID?
    public let startedAt: Date
    public let finishedAt: Date?
    public let outcome: RunOutcome
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int
    public let costUSD: Decimal
    public let valuePoints: Int

    public init(
        runID: String,
        agentID: String,
        modelID: String? = nil,
        spaceID: UUID? = nil,
        startedAt: Date,
        finishedAt: Date? = nil,
        outcome: RunOutcome,
        promptTokens: Int,
        completionTokens: Int,
        totalTokens: Int? = nil,
        costUSD: Decimal,
        valuePoints: Int = 0
    ) {
        self.runID = runID
        self.agentID = agentID
        self.modelID = modelID
        self.spaceID = spaceID
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.outcome = outcome
        self.promptTokens = max(0, promptTokens)
        self.completionTokens = max(0, completionTokens)
        self.totalTokens = max(0, totalTokens ?? promptTokens + completionTokens)
        self.costUSD = max(0, costUSD)
        self.valuePoints = max(0, valuePoints)
    }
}

public struct CostValueTotals: Sendable, Equatable {
    public let runs: Int
    public let completedRuns: Int
    public let failedRuns: Int
    public let cancelledRuns: Int
    public let runningRuns: Int
    public let tokens: Int
    public let costUSD: Decimal
    public let valuePoints: Int

    public init(
        runs: Int,
        completedRuns: Int,
        failedRuns: Int,
        cancelledRuns: Int,
        runningRuns: Int,
        tokens: Int,
        costUSD: Decimal,
        valuePoints: Int
    ) {
        self.runs = runs
        self.completedRuns = completedRuns
        self.failedRuns = failedRuns
        self.cancelledRuns = cancelledRuns
        self.runningRuns = runningRuns
        self.tokens = tokens
        self.costUSD = costUSD
        self.valuePoints = valuePoints
    }

    public static let zero = CostValueTotals(
        runs: 0,
        completedRuns: 0,
        failedRuns: 0,
        cancelledRuns: 0,
        runningRuns: 0,
        tokens: 0,
        costUSD: 0,
        valuePoints: 0
    )

    public var costPerCompletedRun: Decimal? {
        guard completedRuns > 0 else { return nil }
        return costUSD / Decimal(completedRuns)
    }

    public var valuePerDollar: Decimal? {
        guard costUSD > 0 else { return nil }
        return Decimal(valuePoints) / costUSD
    }
}

public enum CostValueScope: String, Sendable, Equatable, Codable {
    case agent
    case model
    case run
}

public struct CostValueBreakdown: Sendable, Equatable, Identifiable {
    public let scope: CostValueScope
    public let key: String
    public let totals: CostValueTotals

    public var id: String { "\(scope.rawValue):\(key)" }

    public init(scope: CostValueScope, key: String, totals: CostValueTotals) {
        self.scope = scope
        self.key = key
        self.totals = totals
    }
}

public struct CostValueReport: Sendable, Equatable {
    public let totals: CostValueTotals
    public let byAgent: [CostValueBreakdown]
    public let byModel: [CostValueBreakdown]
    public let byRun: [CostValueBreakdown]

    public init(totals: CostValueTotals, byAgent: [CostValueBreakdown], byModel: [CostValueBreakdown], byRun: [CostValueBreakdown]) {
        self.totals = totals
        self.byAgent = byAgent
        self.byModel = byModel
        self.byRun = byRun
    }

    public init(records: [RunUsageRecord]) {
        self.totals = CostValueTracker.totals(for: records)
        self.byAgent = Self.breakdown(records, scope: .agent)
        self.byModel = Self.breakdown(records, scope: .model)
        self.byRun = Self.breakdown(records, scope: .run)
    }

    public static let empty = CostValueReport(
        totals: .zero,
        byAgent: [],
        byModel: [],
        byRun: []
    )

    private static func breakdown(_ records: [RunUsageRecord], scope: CostValueScope) -> [CostValueBreakdown] {
        let grouped: [(String, [RunUsageRecord])] = {
            switch scope {
            case .agent:
                return Dictionary(grouping: records, by: \.agentID).map { ($0.key, $0.value) }
            case .model:
                return Dictionary(grouping: records, by: { $0.modelID ?? "unattributed" }).map { ($0.key, $0.value) }
            case .run:
                return Dictionary(grouping: records, by: \.runID).map { ($0.key, $0.value) }
            }
        }()
        return grouped
            .map { key, group in
                CostValueBreakdown(
                    scope: scope,
                    key: key,
                    totals: CostValueTracker.totals(for: group)
                )
            }
            .sorted { $0.key < $1.key }
    }
}

public struct CostBudget: Sendable, Equatable {
    public let scope: String
    public let limitUSD: Decimal
    public let alertThresholdPercent: Double
    public let spendUSD: Decimal

    public init(
        scope: String,
        limitUSD: Decimal,
        alertThresholdPercent: Double = 0.80,
        spendUSD: Decimal
    ) {
        self.scope = scope
        self.limitUSD = max(0, limitUSD)
        self.alertThresholdPercent = min(100, max(0, alertThresholdPercent))
        self.spendUSD = max(0, spendUSD)
    }

    public var isUncapped: Bool {
        limitUSD == 0
    }

    public var utilizationPercent: Double {
        guard limitUSD > 0 else { return spendUSD > 0 ? 100 : 0 }
        return NSDecimalNumber(decimal: spendUSD / limitUSD).doubleValue * 100
    }

    public var isExceeded: Bool {
        guard limitUSD > 0 else { return false }
        return spendUSD >= limitUSD
    }

    public var isApproachingLimit: Bool {
        guard limitUSD > 0 else { return false }
        return utilizationPercent >= alertThresholdPercent && !isExceeded
    }

    public var alertMessage: String? {
        let spent = money(spendUSD)
        let cap = money(limitUSD)
        if isExceeded {
            return "\(scope) has spent $\(spent) of its $\(cap) cap; stop before more spend."
        }
        if isApproachingLimit {
            let percent = Int(utilizationPercent.rounded())
            return "\(scope) has reached \(percent)% of its $\(cap) cap."
        }
        return nil
    }

    private func money(_ value: Decimal) -> String {
        let number = NSDecimalNumber(decimal: value)
        return String(format: "%.2f", number.doubleValue)
    }
}

public struct CostValueTracker: Sendable, Equatable {
    public let records: [RunUsageRecord]

    public init(records: [RunUsageRecord]) {
        self.records = records
    }

    public var report: CostValueReport {
        CostValueReport(records: records)
    }

    public func totals(for scope: CostValueScope, key: String) -> CostValueTotals {
        let filtered: [RunUsageRecord]
        switch scope {
        case .agent:
            filtered = records.filter { $0.agentID == key }
        case .model:
            filtered = records.filter { ($0.modelID ?? "unattributed") == key }
        case .run:
            filtered = records.filter { $0.runID == key }
        }
        return Self.totals(for: filtered)
    }

    public func budget(
        scope: String,
        limitUSD: Decimal,
        alertThresholdPercent: Double = 0.80
    ) -> CostBudget {
        CostBudget(
            scope: scope,
            limitUSD: limitUSD,
            alertThresholdPercent: alertThresholdPercent,
            spendUSD: report.totals.costUSD
        )
    }

    public func budget(
        for scope: CostValueScope,
        key: String,
        limitUSD: Decimal,
        alertThresholdPercent: Double = 0.80
    ) -> CostBudget {
        CostBudget(
            scope: "\(scope.rawValue):\(key)",
            limitUSD: limitUSD,
            alertThresholdPercent: alertThresholdPercent,
            spendUSD: totals(for: scope, key: key).costUSD
        )
    }

    public static func totals(for records: [RunUsageRecord]) -> CostValueTotals {
        var completed = 0
        var failed = 0
        var cancelled = 0
        var running = 0
        var tokens = 0
        var cost = Decimal.zero
        var value = 0
        for record in records {
            switch record.outcome {
            case .completed: completed += 1
            case .failed: failed += 1
            case .cancelled: cancelled += 1
            case .running: running += 1
            }
            tokens += record.totalTokens
            cost += record.costUSD
            value += record.valuePoints
        }
        return CostValueTotals(
            runs: records.count,
            completedRuns: completed,
            failedRuns: failed,
            cancelledRuns: cancelled,
            runningRuns: running,
            tokens: tokens,
            costUSD: cost,
            valuePoints: value
        )
    }
}