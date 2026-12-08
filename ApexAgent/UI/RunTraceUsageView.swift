import SwiftUI

/// Shows the recorded model calls for the selected run without changing the trace.
struct RunTraceUsageView: View {
    let usage: RunTraceUsage
    var isDailySummary = false

    var body: some View {
        DisclosureGroup(isDailySummary ? "Daily recorded model usage" : "Model Usage") {
            summaryView(usage.summary)
            Text("Cost estimates cover recorded calls only and are not billing totals.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
                .accessibilityIdentifier(isDailySummary ? "spaceDailyModelBreakdown" : "runTraceModelBreakdown")
            }
            attributionBreakdowns
            if usage.unclassifiedModelEventCount > 0 {
                Text("Unclassified model events: \(usage.unclassifiedModelEventCount). Their timing is unavailable in the execution summary.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
            if usage.calls.isEmpty {
                Text(isDailySummary ? "No confirmed model calls were found for this day." : "No confirmed model calls were recorded for this run.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            } else if !isDailySummary {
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
        .accessibilityIdentifier(isDailySummary ? "spaceDailyUsageMetrics" : "runTraceUsage")
    }

    @ViewBuilder
    private var attributionBreakdowns: some View {
        if !isDailySummary, !usage.spaceBreakdown.isEmpty {
            attributionGroup("By Space", rows: usage.spaceBreakdown) { group in
                attributionRow(group.spaceID?.uuidString ?? "Space unavailable", summary: group.summary)
            }
            .accessibilityIdentifier("runTraceSpaceBreakdown")
        }
        if !usage.skillContextBreakdown.isEmpty {
            attributionGroup("By activated skill set", rows: usage.skillContextBreakdown) { group in
                let label = group.activatedSkillIDs.map {
                    $0.isEmpty ? "No skills activated" : $0.joined(separator: ", ")
                } ?? "Skill context unavailable"
                attributionRow(label, summary: group.summary)
            }
            .accessibilityIdentifier(isDailySummary ? "spaceDailySkillBreakdown" : "runTraceSkillBreakdown")
        }
    }

    private func attributionGroup<Row: Identifiable, RowView: View>(
        _ title: LocalizedStringKey,
        rows: [Row],
        @ViewBuilder row: @escaping (Row) -> RowView
    ) -> some View {
        DisclosureGroup(title) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(rows, content: row)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 175)
        }
    }

    private func attributionRow(_ label: String, summary: RunTraceUsage.Summary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .textSelection(.enabled)
            summaryView(summary)
        }
    }

    private func summaryView(_ summary: RunTraceUsage.Summary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                if let estimate = summary.totalCostEstimateUSD {
                    if summary.hasPartialCostTotal {
                        Text("Model cost estimate (partial): \(estimate, format: .number.precision(.fractionLength(2...6))) USD")
                    } else {
                        Text("Model cost estimate: \(estimate, format: .number.precision(.fractionLength(2...6))) USD")
                    }
                } else {
                    Text("Model cost estimate: Unavailable")
                }
                Text("Cost estimated for \(summary.costEstimateCallCount) of \(summary.callCount) confirmed calls")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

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


/// Keeps the original workspace verification entry available in a Space.
struct SpaceRunVerificationScope: View {
    let workspacePath: String
    let spaceID: UUID
    @State private var showingSpaceUsage = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("Run source", selection: $showingSpaceUsage) {
                Text("Workspace runs").tag(false)
                Text("This Space’s model usage").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(8)

            if showingSpaceUsage {
                RunVerificationView(privateSpaceUsageID: spaceID)
                    .id(spaceID)
            } else {
                RunVerificationView(workspacePath: workspacePath)
            }
        }
    }
}
