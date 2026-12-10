import SwiftUI
import Accessibility
import UniformTypeIdentifiers
import Darwin

// MARK: - Run Verification View Model

@MainActor
public final class RunVerificationViewModel: ObservableObject {
    @Published public var selectedRunId: String = ""
    @Published public var availableRunIds: [String] = []
    @Published public var currentTrace: RunTrace?
    @Published public var artifacts: [VerificationArtifact] = []
    @Published public var newCommentTexts: [String: String] = [:]
    @Published public var commentAuthor: String = "User"
    @Published public var statusMessage: String?
    @Published public var isLoading: Bool = false

    @Published private(set) var isSavingEvalFeedback = false
    @Published private var auditReloadRevision = 0

    public let workspacePath: String?
    private let evalFeedbackDataset: LocalEvalFeedbackDataset
    private let privateSpaceUsageID: UUID?

    public convenience init(workspacePath: String? = nil, initialRunId: String? = nil) {
        self.init(workspacePath: workspacePath, initialRunId: initialRunId, evalFeedbackDataset: .shared)
    }

    init(
        workspacePath: String?,
        initialRunId: String?,
        evalFeedbackDataset: LocalEvalFeedbackDataset,
        privateSpaceUsageID: UUID? = nil
    ) {
        self.workspacePath = workspacePath
        self.evalFeedbackDataset = evalFeedbackDataset
        self.privateSpaceUsageID = privateSpaceUsageID
        loadAvailableRuns(selectRunId: initialRunId)
    }

    func canSaveEvalFeedback(_ source: EvalFeedbackCandidate.Source) -> Bool {
        guard privateSpaceUsageID == nil, let trace = currentTrace, trace.id == selectedRunId else { return false }
        return EvalFeedbackCandidate.Outcome(rawValue: trace.status) != nil
            && (source != .failedRun || trace.status == "failed")
    }

    func saveEvalFeedback(_ source: EvalFeedbackCandidate.Source) async {
        guard !isSavingEvalFeedback, canSaveEvalFeedback(source), let trace = currentTrace,
              let candidate = EvalFeedbackCandidate(trace: trace, source: source) else { return }
        isSavingEvalFeedback = true
        defer { isSavingEvalFeedback = false }

        do {
            let inserted = try await evalFeedbackDataset.insert(candidate)
            guard selectedRunId == trace.id else { return }
            statusMessage = inserted
                ? "Saved a redacted candidate to the local eval dataset."
                : "An equivalent candidate is already in the local eval dataset."
        } catch {
            guard selectedRunId == trace.id else { return }
            statusMessage = "Couldn't save to the local eval dataset. No run content was exported."
        }
    }

    /// Discovers all available run traces on disk and selects a target run.
    public func loadAvailableRuns(selectRunId: String? = nil) {
        let discovered: [String]
        if let privateSpaceUsageID {
            discovered = SpaceDailyRunTraceUsage.runIDs(for: privateSpaceUsageID)
        } else {
            discovered = RunTraceStorage.listTraces(workspacePath: workspacePath, limit: 100)
                .map { $0.deletingPathExtension().lastPathComponent }
        }
        self.availableRunIds = discovered

        let targetId = selectRunId ?? discovered.first ?? ""
        if !targetId.isEmpty {
            selectRun(runId: targetId)
        }
    }

    /// Selects and loads a run trace from disk into the verification UI.
    public func selectRun(runId: String) {
        self.selectedRunId = runId
        self.isLoading = true
        defer { self.isLoading = false }

        do {
            let selected: RunTrace?
            if let privateSpaceUsageID {
                selected = SpaceDailyRunTraceUsage.trace(runID: runId, spaceID: privateSpaceUsageID)
            } else {
                selected = try RunTraceStorage.loadTrace(for: runId, workspacePath: workspacePath)
            }
            if let trace = selected {
                self.currentTrace = trace
                if privateSpaceUsageID != nil {
                    self.artifacts = []
                } else if !trace.artifacts.isEmpty {
                    self.artifacts = trace.artifacts
                } else {
                    self.artifacts = VerificationArtifactExtractor.extractArtifacts(from: trace)
                }
                self.statusMessage = "Loaded \(self.artifacts.count) artifact(s) for run \(runId)"
            } else {
                self.currentTrace = nil
                self.artifacts = []
                self.statusMessage = "Trace not found on disk for \(runId)"
            }
        } catch {
            self.currentTrace = nil
            self.artifacts = []
            self.statusMessage = "Error loading trace: \(error.localizedDescription)"
        }
    }

    var scopedAuditRequest: ScopedRunAuditRequest? {
        guard let spaceID = privateSpaceUsageID, let trace = currentTrace,
              trace.id == selectedRunId else { return nil }
        return ScopedRunAuditRequest(spaceID: spaceID, runID: trace.id, revision: auditReloadRevision)
    }

    /// Reloads the active run trace from disk to verify persistence across reloads.
    public func reload() {
        if privateSpaceUsageID != nil {
            loadAvailableRuns(selectRunId: selectedRunId.isEmpty ? nil : selectedRunId)
            auditReloadRevision &+= 1
        } else if !selectedRunId.isEmpty {
            selectRun(runId: selectedRunId)
        }
    }

    /// Attaches a comment to a verification artifact and persists it immediately with the run's trace.
    public func attachComment(to artifactId: String) {
        let text = (newCommentTexts[artifactId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard privateSpaceUsageID == nil, !text.isEmpty, !selectedRunId.isEmpty else { return }

        let comment = VerificationComment(
            author: commentAuthor.isEmpty ? "User" : commentAuthor,
            text: text,
            timestamp: Date()
        )

        do {
            let updatedArtifact = try RunTraceManager.shared.attachComment(
                to: artifactId,
                runId: selectedRunId,
                comment: comment,
                workspacePath: workspacePath
            )
            // Update in-memory state
            if let idx = artifacts.firstIndex(where: { $0.id == artifactId }) {
                artifacts[idx] = updatedArtifact
            }
            newCommentTexts[artifactId] = ""
            statusMessage = "Comment attached to \(updatedArtifact.kind.displayName)"
        } catch {
            statusMessage = "Failed to attach comment: \(error.localizedDescription)"
        }
    }
}

// MARK: - Run Verification View (Issue #114)

public struct RunVerificationView: View {
    @StateObject private var viewModel: RunVerificationViewModel
    @Environment(\.dismiss) private var dismiss
    private let privateSpaceUsageID: UUID?
    @State private var dailyUsage: SpaceDailyRunTraceUsage?
    @State private var dailyCostAlert: SpaceDailyCostAlert?
    @State private var dailyRefreshRevision = 0
    @State private var choosingCSV = false
    @State private var showingSheetDraft = false
    @State private var selectedCSV: URL?
    @State private var csvPreview: LocalCSVPreview?
    @State private var csvError = ""
    @State private var showingCSVError = false

    public init(workspacePath: String? = nil, runId: String? = nil) {
        privateSpaceUsageID = nil
        _viewModel = StateObject(wrappedValue: RunVerificationViewModel(workspacePath: workspacePath, initialRunId: runId))
    }

    init(privateSpaceUsageID: UUID) {
        self.privateSpaceUsageID = privateSpaceUsageID
        _viewModel = StateObject(wrappedValue: RunVerificationViewModel(
            workspacePath: nil, initialRunId: nil, evalFeedbackDataset: .shared, privateSpaceUsageID: privateSpaceUsageID
        ))
    }

    private var dailyUsageSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let dailyUsage {
                Text("This Space on \(dailyUsage.dayStart, format: .dateTime.month().day()): \(dailyUsage.contributingRunCount) runs with recorded calls")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("spaceDailyRunUsage")
                if let dailyCostAlert {
                    let amount = NSDecimalNumber(decimal: dailyCostAlert.estimateUSD).stringValue
                    Text("First positive model cost estimate: \(amount) USD at \(dailyCostAlert.recordedAt, format: .dateTime.hour().minute()). Estimate only, not a bill.")
                        .font(.callout)
                        .accessibilityIdentifier("spaceDailyCostAlert")
                }
                RunTraceUsageView(usage: dailyUsage.usage, isDailySummary: true)
                if dailyUsage.hitTraceLimit {
                    Text("Trace limit reached. Totals may be incomplete.")
                        .font(.caption)
                }
                if dailyUsage.skippedTraceCount > 0 {
                    Text("Excluded \(dailyUsage.skippedTraceCount) unreadable, linked, or oversized trace files.")
                        .font(.caption)
                }
                Text("""
                    Checked \(dailyUsage.sampledTraceCount) of up to \(SpaceDailyRunTraceUsage.traceLimit) retained trace files.
                    Archived and expired files are not included; each file is limited to \(SpaceDailyRunTraceUsage.traceByteLimit / 1_024) KiB.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView("Reading this Space’s usage…")
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header bar
            headerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(AppTheme.Palette.windowBackground)

            Divider()

            // Summary metrics
            summaryBar
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            if let privateSpaceUsageID {
                // Leave the header and status outside: expanded dimensions stay reachable
                // within the available native sheet even when more than one is open.
                ScrollView {
                    VStack(spacing: 0) {
                        dailyUsageSection
                            .task(id: dailyRefreshRevision) {
                                let snapshot = await Task.detached(priority: .utility) {
                                    let now = Date()
                                    let calendar = Calendar.current
                                    return (
                                        SpaceDailyRunTraceUsage.load(spaceID: privateSpaceUsageID, now: now, calendar: calendar),
                                        SpaceDailyCostAlertStore(calendar: calendar).load(spaceID: privateSpaceUsageID, now: now)
                                    )
                                }.value
                                guard !Task.isCancelled else { return }
                                (dailyUsage, dailyCostAlert) = snapshot
                            }
                            .onReceive(NotificationCenter.default.publisher(for: SpaceDailyCostAlertStore.didRecord)
                                .receive(on: DispatchQueue.main)) { receipt in
                                guard receipt.object as? UUID == privateSpaceUsageID else { return }
                                dailyRefreshRevision &+= 1
                            }
                            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
                                .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
                                .receive(on: DispatchQueue.main)) { _ in
                                dailyRefreshRevision &+= 1
                            }
                        Divider()
                        selectedRunDetail
                        if let request = viewModel.scopedAuditRequest {
                            ScopedRunAuditSection(request: request)
                        }
                        verificationArtifacts
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                selectedRunDetail
                verificationArtifacts
            }

            if let status = viewModel.statusMessage {
                Divider()
                HStack {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(AppTheme.Palette.windowBackground)
            }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 480, idealHeight: 560)
        .background(AppTheme.Palette.windowBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("runVerificationView")
        .accessibilityLabel("Run verification view")
        .fileImporter(isPresented: $choosingCSV, allowedContentTypes: [.commaSeparatedText]) { result in
            do {
                selectedCSV = try result.get()
            } catch {
                csvError = error.localizedDescription
                showingCSVError = true
            }
        }
        .task(id: selectedCSV) {
            guard let url = selectedCSV else { return }
            do {
                let preview = try await LocalCSVPreview.loadOffMain(from: url)
                guard !Task.isCancelled, selectedCSV == url else { return }
                csvPreview = preview
            } catch {
                guard !Task.isCancelled, selectedCSV == url else { return }
                csvError = error.localizedDescription
                showingCSVError = true
            }
            selectedCSV = nil
        }
        .sheet(isPresented: $showingSheetDraft) {
            LocalSheetDraftView()
        }
        .sheet(item: $csvPreview) { preview in
            LocalCSVPreviewSheet(preview: preview)
        }
        .alert("Cannot preview CSV", isPresented: $showingCSVError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: csvError)
        }
    }

    @ViewBuilder
    private var selectedRunDetail: some View {
        if let trace = viewModel.currentTrace {
            RunTraceUsageView(usage: RunTraceUsage(trace: trace))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            if viewModel.canSaveEvalFeedback(.negativeFeedback) {
                evalFeedbackBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            Divider()
        }
    }

    @ViewBuilder
    private var verificationArtifacts: some View {
        if viewModel.artifacts.isEmpty {
            emptyStateView
        } else {
            artifactListView
        }
    }

    private var evalFeedbackBar: some View {
        HStack {
            Text("Eval feedback stays on this Mac. No run text or IDs are copied.")
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
            Spacer()
            Button {
                Task { await viewModel.saveEvalFeedback(.negativeFeedback) }
            } label: {
                Label("Save negative feedback", systemImage: "hand.thumbsdown")
            }
            .accessibilityIdentifier("verificationSaveNegativeFeedback")
            if viewModel.canSaveEvalFeedback(.failedRun) {
                Button("Save failed run for eval") {
                    Task { await viewModel.saveEvalFeedback(.failedRun) }
                }
                .accessibilityIdentifier("verificationSaveFailedRunForEval")
            }
        }
        .disabled(viewModel.isSavingEvalFeedback)
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 20))
                .foregroundStyle(AppTheme.Palette.accent)

            VStack(alignment: .leading, spacing: 2) {
                Text("Verification Artifacts")
                    .font(.headline)
                    .foregroundStyle(AppTheme.Palette.textPrimary)

                if !viewModel.availableRunIds.isEmpty {
                    Picker("Run", selection: $viewModel.selectedRunId) {
                        ForEach(viewModel.availableRunIds, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 320)
                    .accessibilityIdentifier("runIdPicker")
                    .onChange(of: viewModel.selectedRunId) { _, newRunId in
                        viewModel.selectRun(runId: newRunId)
                    }
                } else {
                    Text("No run traces available")
                        .font(.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }

            Spacer()

            if selectedCSV != nil {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading local CSV")
                Button("Cancel CSV") {
                    selectedCSV = nil
                }
                .buttonStyle(.bordered)
            }

            Button {
                choosingCSV = true
            } label: {
                Label("Preview CSV", systemImage: "tablecells")
            }
            .buttonStyle(.bordered)
            .disabled(selectedCSV != nil)
            .accessibilityIdentifier("verificationLocalCSVButton")
            .help("Open a local CSV as a read-only table")

            Button {
                showingSheetDraft = true
            } label: {
                Label("New Sheet Draft", systemImage: "square.grid.3x3")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("verificationNewSheetDraft")
            .help("Open an editable, in-memory sheet without changing any files")

            Button {
                viewModel.reload()
                dailyRefreshRevision &+= 1
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("verificationReloadButton")
            .accessibilityLabel("Reload verification artifacts")
            .help("Reload artifacts and comments from disk trace")

            Button("Done") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - Summary Bar

    private var summaryBar: some View {
        HStack(spacing: 16) {
            let total = viewModel.artifacts.count
            let passed = viewModel.artifacts.filter { $0.effectiveStatus == .passed }.count
            let failed = viewModel.artifacts.filter { $0.effectiveStatus == .failed }.count
            let missing = viewModel.artifacts.filter { $0.effectiveStatus == .missing }.count

            HStack(spacing: 4) {
                Text("Total:")
                    .fontWeight(.medium)
                Text("\(total)")
            }
            .font(.subheadline)

            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Passed: \(passed)")
            }
            .font(.subheadline)

            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Text("Failed: \(failed)")
            }
            .font(.subheadline)

            if missing > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Missing: \(missing)")
                }
                .font(.subheadline)
            }

            Spacer()

            if let trace = viewModel.currentTrace {
                Text("Status: \(trace.status)")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(trace.status == "completed" ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
                    .foregroundStyle(trace.status == "completed" ? Color.green : Color.red)
                    .clipShape(Capsule())
            }
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 44))
                .foregroundStyle(AppTheme.Palette.textTertiary)
            Text("No Artifacts Available")
                .font(.headline)
                .foregroundStyle(AppTheme.Palette.textSecondary)
            Text("This run does not contain any plans, diffs, recordings, or checklists.")
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textTertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Artifact List

    private var artifactListView: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(viewModel.artifacts) { artifact in
                    artifactCard(for: artifact)
                        .accessibilityIdentifier("artifactRow_\(artifact.id)")
                }
            }
            .padding(16)
        }
    }

    // MARK: - Artifact Card

    private func artifactCard(for artifact: VerificationArtifact) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Card header
            HStack {
                Label(artifact.kind.displayName, systemImage: artifact.kind.systemImage)
                    .font(.headline)
                    .foregroundStyle(AppTheme.Palette.textPrimary)
                    .accessibilityIdentifier("artifactKind_\(artifact.kind.rawValue)")

                if let trialId = artifact.trialId {
                    Text("Trial: \(trialId)")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                Spacer()

                statusBadge(for: artifact.effectiveStatus)
                    .accessibilityIdentifier("artifactStatus_\(artifact.id)")
            }

            // Path information if present
            if let path = artifact.path, !path.isEmpty {
                HStack(spacing: 4) {
                    Text("File Path:")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Text(path)
                        .font(.caption)
                        .fontDesign(.monospaced)
                        .foregroundStyle(AppTheme.Palette.textPrimary)
                }
            }

            // Content preview
            if let content = artifact.content, !content.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(content)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(AppTheme.Palette.textPrimary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
            } else if artifact.path == nil || artifact.path?.isEmpty == true {
                Text("Artifact content missing")
                    .font(.caption)
                    .italic()
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .padding(.vertical, 4)
            }

            Divider()

            // Comments section
            commentsSection(for: artifact)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
    }

    // MARK: - Status Badge

    private func statusBadge(for status: VerificationArtifactStatus) -> some View {
        HStack(spacing: 4) {
            switch status {
            case .passed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Passed")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.green)
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Text("Failed")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.red)
            case .missing:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Missing")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            (status == .passed ? Color.green : (status == .failed ? Color.red : Color.orange)).opacity(0.12)
        )
        .clipShape(Capsule())
    }

    // MARK: - Comments Section

    private func commentsSection(for artifact: VerificationArtifact) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Comments (\(artifact.comments.count))")
                .font(.caption)
                .fontWeight(.bold)
                .foregroundStyle(AppTheme.Palette.textSecondary)

            if !artifact.comments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(artifact.comments) { comment in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(comment.author)
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(AppTheme.Palette.textPrimary)
                                Spacer()
                                Text(comment.timestamp, style: .time)
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.Palette.textTertiary)
                            }
                            Text(comment.text)
                                .font(.caption)
                                .foregroundStyle(AppTheme.Palette.textPrimary)
                        }
                        .padding(6)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .accessibilityIdentifier("commentList_\(artifact.id)")
            }

            // Input row for new comment
            HStack(spacing: 8) {
                let textBinding = Binding<String>(
                    get: { viewModel.newCommentTexts[artifact.id] ?? "" },
                    set: { viewModel.newCommentTexts[artifact.id] = $0 }
                )

                TextField("Attach a comment...", text: textBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .accessibilityIdentifier("commentInput_\(artifact.id)")

                Button("Attach") {
                    viewModel.attachComment(to: artifact.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled((viewModel.newCommentTexts[artifact.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("addCommentButton_\(artifact.id)")
            }
        }
    }
}

// MARK: - Scoped run audit

struct ScopedRunAuditRequest: Hashable, Sendable {
    let spaceID: UUID
    let runID: String
    let revision: Int

    func load(from auditLog: AgentAuditLog = .shared) async -> AgentAuditLog.ScopedHistory {
        await auditLog.scopedHistory(spaceID: spaceID, runID: runID)
    }
}

private struct ScopedRunAuditSection: View {
    let request: ScopedRunAuditRequest
    @State private var loaded: (request: ScopedRunAuditRequest, history: AgentAuditLog.ScopedHistory)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Stored tool audit").font(.headline)
            if let loaded, loaded.request == request {
                let history = loaded.history
                switch history.coverage {
                case .missing:
                    Text("No audit log is available.")
                case .unreadable:
                    Text("The audit log could not be read.")
                case .read, .partial:
                    if history.total == 0 {
                        Text("No matching audit rows were found in the retained data checked.")
                    } else {
                        Text("""
                            \(history.total) recorded rows: \(history.succeeded) succeeded, \(history.failed) failed, \(history.denied) denied, \(history.started) started, \
                            \(history.autoApproved) auto-approved, \(history.other) other.
                            """)
                    }
                    if history.coverage == .partial {
                        Text("Partial view: limited or damaged audit data.")
                    }
                }
                Text("Read-only summary. Does not verify log integrity or include unscoped rows.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView("Reading this run’s audit…").controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .accessibilityIdentifier("scopedRunAudit")
        .task(id: request) {
            let history = await request.load()
            guard !Task.isCancelled else { return }
            loaded = (request, history)
        }
    }
}

// MARK: - Local CSV artifact preview

struct LocalCSVPreview: Identifiable, Sendable {
    static let byteLimit = 256 * 1024
    static let rowLimit = 200
    static let columnLimit = 32
    static let cellLimit = 16 * 1024

    let id = UUID()
    let fileName: String
    let rows: [[String]]

    var columns: Int { rows.map(\.count).max() ?? 0 }

    enum PreviewError: LocalizedError, Equatable {
        case unsupportedFile, empty, encoding, malformed, limits

        var errorDescription: String? {
            switch self {
            case .unsupportedFile: "Choose a regular CSV file on a local volume."
            case .empty: "The file contains no CSV records."
            case .encoding: "The CSV must use UTF-8 text."
            case .malformed: "The CSV contains an invalid quoted field."
            case .limits: "Preview limits: 256 KB, 200 rows, 32 columns, and 16 KB per cell."
            }
        }
    }

    static func loadOffMain(from url: URL) async throws -> Self {
        let worker = Task.detached(priority: .userInitiated) { try Self.load(from: url) }
        return try await withTaskCancellationHandler {
            let preview = try await worker.value
            try Task.checkCancellation()
            return preview
        } onCancel: {
            worker.cancel()
        }
    }

    private static func load(from url: URL) throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL else { throw PreviewError.unsupportedFile }
        let hasScope = url.startAccessingSecurityScopedResource()
        defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PreviewError.unsupportedFile }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard Darwin.fstat(fd, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { throw PreviewError.unsupportedFile }
        // Check the opened object, not its pathname, before reading any data.
        var volume = statfs()
        guard Darwin.fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw PreviewError.unsupportedFile
        }
        guard attributes.st_size <= off_t(byteLimit) else { throw PreviewError.limits }
        try Task.checkCancellation()
        let bytes = try file.read(upToCount: byteLimit + 1) ?? Data()
        return Self(fileName: url.lastPathComponent, rows: try parse(bytes))
    }

    static func parse(_ bytes: Data) throws -> [[String]] {
        guard bytes.count <= byteLimit else { throw PreviewError.limits }
        let data = Array(bytes)
        var index = data.starts(with: [239, 187, 191]) ? 3 : 0
        guard index < data.count else { throw PreviewError.empty }
        guard String(bytes: data[index...], encoding: .utf8) != nil,
              !data.contains(where: { $0 < 32 && $0 != 9 && $0 != 10 && $0 != 13 })
        else { throw PreviewError.encoding }

        enum State { case start, plain, quoted, closedQuote }
        var state = State.start
        var cell: [UInt8] = []
        var row: [String] = []
        var rows: [[String]] = []

        func append(_ byte: UInt8) throws {
            guard cell.count < cellLimit else { throw PreviewError.limits }
            cell.append(byte)
        }

        func finishCell() throws {
            guard row.count < columnLimit else { throw PreviewError.limits }
            row.append(String(decoding: cell, as: UTF8.self))
            cell.removeAll(keepingCapacity: true)
            state = .start
        }

        func finishRow() throws {
            try finishCell()
            guard rows.count < rowLimit else { throw PreviewError.limits }
            rows.append(row)
            row.removeAll(keepingCapacity: true)
        }

        while index < data.count {
            let byte = data[index]
            index += 1
            if state == .quoted {
                if byte == 34 { state = .closedQuote } else { try append(byte) }
                continue
            }

            if byte == 34 {
                switch state {
                case .start: state = .quoted
                case .closedQuote:
                    try append(byte)
                    state = .quoted
                case .plain, .quoted: throw PreviewError.malformed
                }
            } else if byte == 44 {
                try finishCell()
            } else if byte == 10 || byte == 13 {
                try finishRow()
                if byte == 13 && index < data.count && data[index] == 10 { index += 1 }
            } else {
                guard state != .closedQuote else { throw PreviewError.malformed }
                try append(byte)
                state = .plain
            }
        }

        guard state != .quoted else { throw PreviewError.malformed }
        if state != .start || !row.isEmpty { try finishRow() }
        return rows
    }
}

struct LocalCSVPreviewSheet: View {
    let preview: LocalCSVPreview
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: preview.fileName).font(.headline)
                    Text("\(preview.rows.count) rows, \(preview.columns) columns • Local, read-only")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            Divider()
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(preview.rows.indices, id: \.self) { rowIndex in
                        HStack(alignment: .top, spacing: 1) {
                            Text("\(rowIndex + 1)").font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 35, alignment: .trailing)
                                .accessibilityLabel("Row \(rowIndex + 1)")
                            ForEach(0..<preview.columns, id: \.self) { column in
                                let row = preview.rows[rowIndex]
                                let value = row.indices.contains(column) ? row[column] : ""
                                Text(verbatim: value)
                                    .textSelection(.enabled)
                                    .frame(width: 155, alignment: .leading)
                                    .padding(5)
                                    .accessibilityLabel(Text(verbatim: value))
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 420)
    }
}


// MARK: - Local, in-memory sheet draft

struct LocalSheetDraft {
    static let side = 3
    static let byteLimit = 4_096
    static let editLimit = 100

    struct Cell: Hashable {
        let row: Int
        let column: Int

        var label: String {
            "Row \(row + 1), column \(column + 1)"
        }
    }

    struct Change: Identifiable, Equatable {
        let cell: Cell
        let before: String
        let after: String
        var id: Cell { cell }
    }

    enum DraftError: LocalizedError, Equatable {
        case cell, text, history

        var errorDescription: String? {
            switch self {
            case .cell: "That cell is outside the draft."
            case .text: "Use plain text, up to 4 KB per cell."
            case .history: "The draft has 100 edit steps. Undo one before adding another."
            }
        }
    }

    private var rows = Array(repeating: Array(repeating: "", count: Self.side), count: Self.side)
    private var undoStack: [Change] = []

    var canUndo: Bool { !undoStack.isEmpty }

    var changes: [Change] {
        rows.indices.flatMap { row -> [Change] in
            rows[row].indices.compactMap { column -> Change? in
                let value = rows[row][column]
                guard !value.isEmpty else { return nil }
                return Change(cell: Cell(row: row, column: column), before: "", after: value)
            }
        }
    }

    func value(at cell: Cell) -> String? {
        guard rows.indices.contains(cell.row), rows[cell.row].indices.contains(cell.column) else { return nil }
        return rows[cell.row][cell.column]
    }

    mutating func apply(_ text: String, to cell: Cell) throws {
        guard let previous = value(at: cell) else { throw DraftError.cell }
        guard text.utf8.count <= Self.byteLimit,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw DraftError.text }
        guard previous != text else { return }
        guard undoStack.count < Self.editLimit else { throw DraftError.history }
        rows[cell.row][cell.column] = text
        undoStack.append(Change(cell: cell, before: previous, after: text))
    }

    mutating func undo() {
        guard let previous = undoStack.popLast() else { return }
        rows[previous.cell.row][previous.cell.column] = previous.before
    }
}

private struct LocalSheetDraftView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = LocalSheetDraft()
    @State private var selected: LocalSheetDraft.Cell?
    @State private var editedText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Local Sheet Draft").font(.headline)
            Text("Edits stay in this draft. Closing discards them. Formulas are treated as text.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(0..<LocalSheetDraft.side, id: \.self) { row in
                    GridRow {
                        ForEach(0..<LocalSheetDraft.side, id: \.self) { column in
                            cellButton(row: row, column: column)
                        }
                    }
                }
            }

            if let selected {
                HStack {
                    TextField(selected.label, text: $editedText)
                        .accessibilityIdentifier("sheetDraftCellEditor")
                    Button("Apply Edit") {
                        do {
                            try draft.apply(editedText, to: selected)
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .accessibilityIdentifier("sheetDraftApply")
                }
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }

            Divider()
            let changes = draft.changes
            Text(changes.count == 1 ? "1 edited cell" : "\(changes.count) edited cells")
                .font(.subheadline.bold())
                .accessibilityIdentifier("sheetDraftChangedCount")
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(changes) { change in
                        HStack(alignment: .top) {
                            Text("\(change.cell.label): Blank →")
                            Text(verbatim: change.after).textSelection(.enabled)
                                .lineLimit(3)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 32, maxHeight: 120)

            HStack {
                Button("Undo Last Edit") {
                    draft.undo()
                    if let selected { editedText = draft.value(at: selected) ?? "" }
                    errorMessage = nil
                }
                .disabled(!draft.canUndo)
                .accessibilityIdentifier("sheetDraftUndo")
                Spacer()
                Button(changes.isEmpty ? "Close Draft" : "Discard & Close") { dismiss() }
                    .accessibilityIdentifier("sheetDraftClose")
            }
        }
        .padding(18)
        .frame(minWidth: 500)
        .interactiveDismissDisabled(!draft.changes.isEmpty)
    }

    private func cellButton(row: Int, column: Int) -> some View {
        let cell = LocalSheetDraft.Cell(row: row, column: column)
        let value = draft.value(at: cell) ?? ""
        return Button {
            selected = cell
            editedText = value
            errorMessage = nil
        } label: {
            Text(verbatim: value.isEmpty ? "Blank" : value)
                .lineLimit(1)
                .frame(width: 115, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(cell.label)
        .accessibilityValue(value.isEmpty ? "Blank" : value)
        .accessibilityIdentifier("sheetDraftCell-\(row)-\(column)")
    }
}
