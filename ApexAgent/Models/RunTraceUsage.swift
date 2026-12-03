import Foundation

/// Read-only projection of the existing trace. Never infer unreported metrics.
struct RunTraceUsage: Sendable, Equatable {
    struct Call: Identifiable, Sendable, Equatable {
        let id: UUID
        let sequence: Int
        let model: String?
        let latencyMilliseconds: Double?
        let reportedTokens: TokenCountInfo?

        fileprivate init(event: RunTraceEvent) {
            id = event.id
            sequence = event.sequence
            let modelName = event.model?.trimmingCharacters(in: .whitespacesAndNewlines)
            model = modelName.flatMap { $0.isEmpty ? nil : RunTraceEvent.sanitizeSummary($0) }
            latencyMilliseconds = event.durationMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            reportedTokens = event.tokenCounts
        }
    }

    struct Summary: Sendable, Equatable {
        let callCount: Int
        let tokenCallCount: Int
        let latencyCallCount: Int
        let totalReportedTokens: Decimal?
        let averageCallLatencyMilliseconds: Double?

        var hasPartialTokenTotal: Bool {
            tokenCallCount > 0 && tokenCallCount < callCount
        }

        fileprivate init(calls: [Call]) {
            var tokenTotal: Decimal = 0
            var tokensReported = 0
            var latencyAverage = 0.0
            var latenciesRecorded = 0
            for call in calls {
                if let tokens = call.reportedTokens {
                    tokensReported += 1
                    tokenTotal += Decimal(tokens.totalTokens)
                }
                if let latency = call.latencyMilliseconds {
                    latenciesRecorded += 1
                    // Update the mean without summing all the durations first.
                    latencyAverage += (latency - latencyAverage) / Double(latenciesRecorded)
                }
            }
            callCount = calls.count
            tokenCallCount = tokensReported
            latencyCallCount = latenciesRecorded
            totalReportedTokens = tokensReported == 0 ? nil : tokenTotal
            averageCallLatencyMilliseconds = latenciesRecorded == 0 ? nil : latencyAverage
        }
    }

    /// Uses labels already in the execution trace; some providers record only their own name.
    struct ModelBreakdown: Identifiable, Sendable, Equatable {
        let recordedLabel: String?
        let summary: Summary

        var id: String? { recordedLabel }
    }

    let calls: [Call]
    let modelBreakdown: [ModelBreakdown]
    let unclassifiedModelEventCount: Int
    let summary: Summary

    init(trace: RunTrace) {
        var calls: [Call] = []
        var unclassified = 0
        for event in trace.events where event.kind == .modelCall {
            switch event.modelCallOrigin {
            case .confirmedExecution: calls.append(Call(event: event))
            case .routingDecision: break
            case nil: unclassified += 1
            }
        }
        self.calls = calls
        let byLabel = Dictionary(grouping: calls) { call -> String? in
            guard let label = call.model, !label.hasPrefix("«redacted sensitive payload") else { return nil }
            return label
        }
        modelBreakdown = byLabel.map { label, group in
            ModelBreakdown(recordedLabel: label, summary: Summary(calls: group))
        }.sorted { left, right in
            switch (left.recordedLabel, right.recordedLabel) {
            case let (lhs?, rhs?): lhs < rhs
            case (_?, nil): true
            default: false
            }
        }
        unclassifiedModelEventCount = unclassified
        summary = Summary(calls: calls)
    }
}
