import SwiftUI

/// Shows the recorded model calls for the selected run without changing the trace.
struct RunTraceUsageView: View {
    let usage: RunTraceUsage

    var body: some View {
        DisclosureGroup("Model Usage") {
            if usage.calls.isEmpty {
                Text("No model calls were recorded for this run.")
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
