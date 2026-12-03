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

    let calls: [Call]

    init(trace: RunTrace) {
        calls = trace.events.compactMap { $0.kind == .modelCall ? Call(event: $0) : nil }
    }
}
