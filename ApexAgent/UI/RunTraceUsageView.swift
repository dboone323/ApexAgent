import SwiftUI

/// Shows the recorded model calls for the selected run without changing the trace.
struct RunTraceUsageView: View {
    let usage: RunTraceUsage

    var body: some View {
        DisclosureGroup("Model Usage") {
            summaryView(usage.summary)
            if !usage.modelBreakdown.isEmpty {
                DisclosureGroup("By recorded model or provider") {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(usage.modelBreakdown) { group in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.recordedLabel ?? "Model or provider unavailable")
                                        .font(.subheadline.weight(.medium))
                                    summaryView(group.summary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 175)
                }
                .accessibilityIdentifier("runTraceModelBreakdown")
            }
            if usage.unclassifiedModelEventCount > 0 {
                Text("Unclassified model events: \(usage.unclassifiedModelEventCount). Their timing is unavailable in the execution summary.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
            if usage.calls.isEmpty {
                Text("No confirmed model calls were recorded for this run.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(usage.calls) { call in
                            usageRow(call)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 190)
                .padding(.top, 6)
            }
        }
        .accessibilityIdentifier("runTraceUsage")
    }

    private func summaryView(_ summary: RunTraceUsage.Summary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                if let tokens = summary.totalReportedTokens {
                    if summary.hasPartialTokenTotal {
                        Text("Total reported tokens (partial): \(tokens, format: .number)")
                    } else {
                        Text("Total reported tokens: \(tokens, format: .number)")
                    }
                } else {
                    Text("Total reported tokens: Unavailable")
                }
                Text("Tokens reported for \(summary.tokenCallCount) of \(summary.callCount) confirmed calls")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: 2) {
                if let average = summary.averageCallLatencyMilliseconds {
                    Text("Average recorded call latency: \(average, format: .number.precision(.fractionLength(0...3))) ms")
                } else {
                    Text("Average recorded call latency: Unavailable")
                }
                Text("Latency recorded for \(summary.latencyCallCount) of \(summary.callCount) confirmed calls")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .font(.caption)
        .padding(.top, 6)
        .accessibilityIdentifier("runTraceUsageSummary")
    }

    private func usageRow(_ call: RunTraceUsage.Call) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Call \(call.sequence): \(call.model ?? "Model unavailable")")
                .font(.subheadline.weight(.medium))

            if let milliseconds = call.latencyMilliseconds {
                Text("Latency: \(milliseconds, format: .number.precision(.fractionLength(0...3))) ms")
            } else {
                Text("Latency: Unavailable")
            }

            if let tokens = call.reportedTokens {
                Text("Reported tokens: \(tokens.totalTokens) total")
                Text("\(tokens.promptTokens) input, \(tokens.completionTokens) output")
                    .foregroundStyle(.secondary)
            } else {
                Text("Reported tokens: Unavailable")
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}
