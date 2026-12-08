import SwiftUI

/// Shows the recorded model calls for the selected run without changing the trace.
struct RunTraceUsageView: View {
    let usage: RunTraceUsage
    var isDailySummary = false

    var body: some View {
        usageDisclosure(
            isDailySummary ? "Daily recorded model usage" : "Model Usage",
            identifier: isDailySummary ? "spaceDailyUsageMetrics" : "runTraceUsage"
        ) {
            summaryView(usage.summary)
            Text("Cost estimates cover recorded calls only and are not billing totals.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !usage.modelBreakdown.isEmpty {
                usageDisclosure(
                    "By recorded model or provider",
                    identifier: isDailySummary ? "spaceDailyModelBreakdown" : "runTraceModelBreakdown"
                ) {
                    usageGroupViewport(rowCount: usage.modelBreakdown.count) {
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
                }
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
    }

    @ViewBuilder
    private func usageDisclosure<Content: View>(
        _ title: LocalizedStringKey, identifier: String, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        if isDailySummary {
            DailyUsageDisclosure(title: title, identifier: identifier, content: content)
        } else {
            DisclosureGroup(title, content: content).accessibilityIdentifier(identifier)
        }
    }

    @ViewBuilder
    private var attributionBreakdowns: some View {
        if !isDailySummary, !usage.spaceBreakdown.isEmpty {
            attributionGroup("By Space", identifier: "runTraceSpaceBreakdown", rows: usage.spaceBreakdown) { group in
                attributionRow(group.spaceID?.uuidString ?? "Space unavailable", summary: group.summary)
            }
        }
        if !usage.skillContextBreakdown.isEmpty {
            attributionGroup(
                "By activated skill set",
                identifier: isDailySummary ? "spaceDailySkillBreakdown" : "runTraceSkillBreakdown",
                rows: usage.skillContextBreakdown
            ) { group in
                let label = group.activatedSkillIDs.map {
                    $0.isEmpty ? "No skills activated" : $0.joined(separator: ", ")
                } ?? "Skill context unavailable"
                attributionRow(label, summary: group.summary)
            }
        }
    }

    private func attributionGroup<Row: Identifiable, RowView: View>(
        _ title: LocalizedStringKey,
        identifier: String,
        rows: [Row],
        @ViewBuilder row: @escaping (Row) -> RowView
    ) -> some View {
        usageDisclosure(title, identifier: identifier) {
            usageGroupViewport(rowCount: rows.count) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(rows, content: row)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func usageGroupViewport<Content: View>(
        rowCount: Int, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        if isDailySummary {
            // A max-only height can collapse to 0 in the macOS verification sheet.
            // Reserve one readable summary row, with a bounded scroll viewport for larger groups.
            ScrollView(content: content).frame(height: rowCount > 1 ? 175 : 130)
        } else {
            ScrollView(content: content).frame(maxHeight: 175)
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


/// A full-row native button for the daily dashboard; the per-run view keeps its original disclosures.
private struct DailyUsageDisclosure<Content: View>: View {
    let title: LocalizedStringKey
    let identifier: String
    let content: Content
    @State private var isExpanded = false

    init(title: LocalizedStringKey, identifier: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.identifier = identifier
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(title)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(isExpanded ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier(identifier)

            if isExpanded {
                content
            }
        }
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
