import SwiftUI

struct ActionApprovalQueueView: View {
    @ObservedObject var queue: ActionApprovalQueue
    @State private var selected: ActionApprovalRequest?

    var body: some View {
        NavigationStack {
            List {
                if queue.pending.isEmpty {
                    Text("No pending approvals")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(queue.pending) { request in
                        Button {
                            selected = request
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(request.title)
                                    .font(.headline)
                                Text(request.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                                Text("\(request.risk.rawValue.uppercased())\(request.amountText.map { " • \($0)" } ?? "")")
                                    .font(.caption2)
                                    .foregroundStyle(request.risk.requiresExplicitApproval ? Color.orange : Color.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Approval Queue")
            .sheet(item: $selected) { request in
                ActionApprovalDetailView(request: request, queue: queue)
            }
        }
    }
}

private struct ActionApprovalDetailView: View {
    let request: ActionApprovalRequest
    @ObservedObject var queue: ActionApprovalQueue
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(request.title)
                        .font(.title2.bold())
                    Text(request.status.rawValue.capitalized)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let amount = request.amountText {
                        Text("Amount: \(amount)")
                            .font(.headline)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Why")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                        Text(request.rationale)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Touches")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                        ForEach(request.touches, id: \.self) { touch in
                            Text("• \(touch)")
                    }
                    }
                    Text("Revision \(request.revision) • source: \(request.source)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("Approval")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if request.status == .pending {
                    HStack {
                        Button("Approve") {
                            isSaving = true
                            Task { @MainActor in
                                defer { isSaving = false }
                                do {
                                    try await queue.approve(request.id)
                                    dismiss()
                                } catch {
                                    self.error = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Reject") {
                            isSaving = true
                            Task { @MainActor in
                                defer { isSaving = false }
                                do {
                                    try await queue.reject(request.id, note: "Rejected")
                                    dismiss()
                                } catch {
                                    self.error = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    .disabled(isSaving)
                    .padding()
                    .background(.regularMaterial)
                } else if let note = request.resolutionNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
            .alert("Approval error", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
        }
    }
}