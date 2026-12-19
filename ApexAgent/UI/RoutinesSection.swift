import SwiftUI
import SwiftData

// MARK: - RoutinesSection: persisted routine registry UI for Settings

/// Renders the list of user-defined Routines, mirroring the SwiftData-backed
/// registry.  Each row exposes the routine name, trigger type, schedule (if
/// applicable), and enable/disable / run-now / delete actions.
struct RoutinesSection: View {
    @Environment(RoutineManager.self) private var envRoutineManager: RoutineManager?
    @Environment(\.modelContext) private var modelContext
    private var routineManager: RoutineManager {
        envRoutineManager ?? RoutineManager.shared
    }

    @Query(sort: \Routine.name) private var routines: [Routine]

    @State private var isConfirmingDelete: Bool = false
    @State private var pendingRoutine: Routine?
    @State private var isRecordingRoutine: Bool = false
    @State private var isAddingRoutine: Bool = false
    @State private var isShowingRunHistory: Bool = false

    var body: some View {
        Section("Routines") {
            if routines.isEmpty {
                EmptyView()
            } else {
                ForEach(routines) { routine in
                    RoutineRow(routine: routine) {
                        pendingRoutine = routine
                        isConfirmingDelete = true
                    }
                }
            }

            HStack(spacing: 12) {
                Button("Add Routine") {
                    isAddingRoutine = true
                }
                .accessibilityIdentifier("addRoutineButton")
                .accessibilityHint("Opens the sheet to create a new routine")
                
                Button("Teach a Bot (Record Routine)") {
                    isRecordingRoutine = true
                }
                .accessibilityIdentifier("recordRoutineButton")
                .accessibilityHint("Opens the routine recorder to teach a bot by demonstration")

                Button("Execution History (\(routineManager.recentRuns.count))") {
                    isShowingRunHistory = true
                }
                .accessibilityIdentifier("routineExecutionHistoryButton")
                .accessibilityLabel("Execution history, \(routineManager.recentRuns.count) runs")
            }
        }
        .confirmationDialog(
            "Delete this routine?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Routine", role: .destructive) {
                if let routine = pendingRoutine {
                    routineManager.delete(routine)
                    pendingRoutine = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingRoutine = nil
            }
        } message: {
            Text("This permanently removes the routine. This cannot be undone.")
        }
        .sheet(isPresented: $isRecordingRoutine) {
            RoutineRecordingSheet()
        }
        .sheet(isPresented: $isAddingRoutine) {
            CreateRoutineSheet()
        }
        .sheet(isPresented: $isShowingRunHistory) {
            RoutineRunHistorySheet()
        }
    }
}

// MARK: - RoutineRow: one persisted routine

struct RoutineRow: View {
    let routine: Routine
    let onDelete: () -> Void

    var toggleAccessibilityLabel: String {
        "Enable routine \(routine.name)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(routine.name)
                .font(.headline)

            Text(routine.descriptionText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(3)

            HStack {
                HStack(spacing: 4) {
                    Image(systemName: triggerIcon)
                        .font(.caption)
                    Text(triggerLabel)
                        .font(.caption)
                }
                .foregroundStyle(.tertiary)

                if routine.trigger == .timeInterval && routine.scheduledMinutes > 0 {
                    Text("every \(routine.scheduledMinutes) min")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else if routine.trigger == .cron {
                    Text(routine.effectiveScheduleDescription)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Toggle(isOn: Binding(
                    get: { routine.enabled },
                    set: { _ in
                        RoutineManager.shared.toggle(routine)
                    }
                )) {
                    EmptyView()
                }
                .labelsHidden()
                .accessibilityIdentifier("routineToggle_\(routine.name)")
                .accessibilityLabel(toggleAccessibilityLabel)
                .accessibilityHint("Toggles whether \(routine.name) runs on schedule")
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("routineRow_\(routine.name)")
        .contextMenu {
            Button("Run Now") {
                Task { @MainActor in
                    await RoutineManager.shared.runNow(routine)
                }
            }
            Button("Delete", role: .destructive) {
                onDelete()
            }
        }
    }

    private var triggerIcon: String {
        switch routine.trigger {
        case .manual:      return "hand.tap"
        case .timeInterval: return "clock"
        case .cron:        return "calendar.badge.clock"
        case .onError:     return "exclamationmark.triangle"
        case .onSuccess:   return "checkmark.circle"
        case .onMessage:   return "message"
        case .webhook:     return "bolt"
        case .fileChange:  return "folder"
        case .mailArrival: return "envelope"
        case .calendarEvent: return "calendar"
        case .lanPeer:     return "antenna.radiowaves.left.and.right"
        }
    }

    private var triggerLabel: String {
        switch routine.trigger {
        case .manual:      return "Manual"
        case .timeInterval: return "Every \(routine.scheduledMinutes) min"
        case .cron:        return "Cron Schedule"
        case .onError:     return "On failure"
        case .onSuccess:   return "On success"
        case .onMessage:   return "On message"
        case .webhook:     return "Webhook"
        case .fileChange:  return "On file change"
        case .mailArrival: return "On mail arrival"
        case .calendarEvent: return "On calendar event"
        case .lanPeer:     return "On LAN peer message"
        }
    }
}

// MARK: - RoutineManager env key + accessors

private struct RoutineManagerEnvironmentKey: EnvironmentKey {
    static var defaultValue: RoutineManager {
        MainActor.assumeIsolated { RoutineManager() }
    }
}

extension EnvironmentValues {
    var routineManager: RoutineManager {
        get { self[RoutineManagerEnvironmentKey.self] }
        set { self[RoutineManagerEnvironmentKey.self] = newValue }
    }
}
struct ScheduledLocalNoteSettings: View {
    @Environment(\.dismiss) private var dismiss
    private let queue = ScheduledLocalNotes.shared
    @State private var chooseTime = false
    @State private var date = Date().addingTimeInterval(3_600)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Schedule a Local Status Note").font(.headline)
            Text("Objective: \(ScheduledLocalNote.objective)")
            Text("Done when: \(ScheduledLocalNote.doneCriterion)")
            Text("Cost: \(ScheduledLocalNote.cost). Prepares only while this app is open; nothing is published without approval.")
                .font(.caption).foregroundStyle(.secondary)
            if let active = queue.active {
                Text("Existing schedule: \(active.scheduledAt.formatted())")
                    .accessibilityIdentifier("scheduledLocalNoteSaved")
                Text(active.phase == .pending ? "Review the note in the Decision Inbox." : "Waiting for its app-open check.")
                    .foregroundStyle(.secondary)
            } else {
                Toggle("Choose a specific date and time", isOn: $chooseTime)
                if chooseTime {
                    DatePicker("Run once at", selection: $date, displayedComponents: [.date, .hourAndMinute])
                } else {
                    Text("Run once on the next check while the app is open.").foregroundStyle(.secondary)
                }
                Button("Schedule Once") { queue.schedule(at: chooseTime ? date : Date()) }
                    .accessibilityIdentifier("scheduleLocalNoteOnce")
            }
            if let error = queue.errorMessage { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("scheduledLocalNoteSettingsDone")
            }
        }
        .padding(20)
        .frame(width: 470)
    }
}

// MARK: - Routine Run Receipts & History

struct RoutineRunHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(RoutineManager.self) private var envRoutineManager: RoutineManager?
    private var routineManager: RoutineManager {
        envRoutineManager ?? RoutineManager.shared
    }
    @State private var selectedRun: RoutineRun?
    private let scheduledNotes = ScheduledLocalNotes.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if routineManager.recentRuns.isEmpty && scheduledNotes.history.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock.badge.checkmark")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text("No Execution Receipts Yet")
                            .font(.headline)
                        Text("When routines run automatically or via 'Run Now', durable execution receipts, status, and output will appear here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    List {
                        if !scheduledNotes.history.isEmpty {
                            Section("Scheduled local notes") {
                                ForEach(scheduledNotes.history) { entry in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ScheduledLocalNote.title).font(.headline)
                                        Text("Scheduled: \(entry.scheduledAt.formatted()) · Cost: \(ScheduledLocalNote.cost)")
                                        if let time = entry.decidedAt { Text("Decided: \(time.formatted())") }
                                        if let note = entry.publishedNote {
                                            Text("Approved and published locally").font(.caption.bold())
                                            Text(verbatim: note).accessibilityIdentifier("scheduledPublishedNote")
                                        } else if let reason = entry.skipReason {
                                            Text(reason).accessibilityIdentifier("scheduledSkippedNote")
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                            }
                        }
                        ForEach(routineManager.recentRuns) { run in
                            RoutineRunRow(run: run)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    selectedRun = run
                                }
                        }
                    }
                }
            }
            .navigationTitle("Routine Execution Receipts")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }.accessibilityIdentifier("routineRunHistoryClose")
                }
                if !routineManager.recentRuns.isEmpty {
                    ToolbarItem(placement: .destructiveAction) {
                        Button("Clear Receipts") {
                            routineManager.clearRuns()
                        }
                    }
                }
            }
            .sheet(item: $selectedRun) { run in
                RoutineRunDetailSheet(initialRun: run)
            }
        }
        .frame(minWidth: 540, minHeight: 400)
    }
}

struct RoutineRunRow: View {
    let run: RoutineRun

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            statusBadge

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(run.routineName)
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(run.startedAt, style: .time)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 8) {
                    Text(run.originLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Text("•")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)

                    Text(run.formattedDuration)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    if let error = run.error {
                        Text("•")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch run.status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.system(size: 16))
        case .failed:
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.red)
                                .font(.system(size: 16))
                case .paused:
                            Image(systemName: "pause.circle.fill")
                                .foregroundStyle(.orange)
                                .font(.system(size: 16))
                case .running:
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .foregroundStyle(.blue)
                .font(.system(size: 16))
        case .queued:
            Image(systemName: "hourglass.circle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 16))
        case .cancelled:
            Image(systemName: "slash.circle.fill")
                .foregroundStyle(.secondary)
                .font(.system(size: 16))
        }
    }
}

struct RoutineRunDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(RoutineManager.self) private var routineManager: RoutineManager?
    @State private var isResuming = false
    @State private var showRetryConfirmation = false
    @State private var pendingRetry: RoutineRun?
    @State private var closeFailed = false
    let initialRun: RoutineRun

    /// Keep the sheet bound to the manager's current receipt so resuming
    /// updates status/output instead of showing a stale paused snapshot.
    var run: RoutineRun {
        if let manager = routineManager,
           let updated = manager.recentRuns.first(where: { $0.id == initialRun.id }) {
            return updated
        }
        return initialRun
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(run.routineName)
                                .font(.title2.bold())
                            Text("Configured trigger: \(run.trigger.rawValue) • Status: \(run.status.rawValue.capitalized)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("Started by: \(run.originLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if run.status == .paused, !isResuming, run.steps?.isEmpty == false {
                            Button(run.interruptedStepNeedsReview == true ? "Retry Interrupted Step" : "Resume Run") {
                                let snapshot = run
                                if snapshot.interruptedStepNeedsReview == true {
                                    pendingRetry = snapshot
                                    showRetryConfirmation = true
                                } else {
                                    resume(snapshot, confirmed: false)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        } else if run.status == .paused,
                                  run.interruptedStepNeedsReview == true, run.steps?.isEmpty != false {
                            Button("Close Without Retrying") {
                                closeFailed = routineManager?.closeInterruptedLegacyReceipt(run) != true
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Timing")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 16) {
                            VStack(alignment: .leading) {
                                Text("Started")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(run.startedAt.formatted())
                                    .font(.system(size: 12))
                            }
                            if let finishedAt = run.finishedAt {
                                VStack(alignment: .leading) {
                                    Text("Finished")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                    Text(finishedAt.formatted())
                                        .font(.system(size: 12))
                                }
                            }
                            VStack(alignment: .leading) {
                                Text("Duration")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(run.formattedDuration)
                                    .font(.system(size: 12))
                            }
                        }
                        if let steps = run.steps, !steps.isEmpty {
                            let completed = steps.filter { $0.status == .completed }.count
                            Text("Steps: \(completed)/\(steps.count) completed")
                                .font(.caption)
                                .foregroundStyle(run.status == .paused ? .orange : .secondary)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(8)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Prompt")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                        Text(run.prompt)
                            .font(.system(size: 12, design: .monospaced))
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .cornerRadius(8)
                    }

                    if let output = run.output {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Output Receipt")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(output)
                                .font(.system(size: 12, design: .monospaced))
                                .padding()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .cornerRadius(8)
                        }
                    }

                    if let error = run.error {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Error")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .padding()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.1))
                                .cornerRadius(8)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Receipt Details")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 480, minHeight: 400)
        .alert("Could not close the receipt", isPresented: $closeFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The receipt changed or could not be saved. No new run was started.")
        }
        .confirmationDialog("Retry this interrupted step?", isPresented: $showRetryConfirmation) {
            Button("Retry Step") {
                if let pendingRetry { resume(pendingRetry, confirmed: true) }
                pendingRetry = nil
            }
            Button("Cancel", role: .cancel) { pendingRetry = nil }
        } message: {
            Text("Check whether the step already took effect. Retrying can repeat its actions.")
        }
    }

    private func resume(_ snapshot: RoutineRun, confirmed: Bool) {
        isResuming = true
        Task { @MainActor in
            defer { isResuming = false }
            if let manager = routineManager {
                _ = await manager.resumeRun(snapshot, confirmInterruptedStep: confirmed)
            }
        }
    }
}

