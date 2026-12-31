import SwiftUI

/// Local settings for the exact Space whose header opened this sheet.
struct GitHubSpaceConnectorView: View {
    let spaceID: UUID
    let spaceName: String
    @Environment(\.dismiss) private var dismiss
    @State private var status: GitHubSpaceConnector.Status?
    @State private var activity: Task<Void, Never>?
    @State private var device: GitHubSpaceConnector.DeviceCode?
    @State private var clientID = ""
    @State private var repository = ""
    @State private var issueNumber = ""
    @State private var issue: GitHubIssuePreview?
    @State private var comment = ""
    @State private var message = ""
    @State private var confirmComment = false
    @State private var confirmForget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("GitHub for \(spaceName)").font(.headline)
                .accessibilityIdentifier("spaceGitHubTitle")
            Form {
                if let status {
                    Section("Connection") {
                        LabeledContent("Repository", value: status.repository)
                        if status.expired { Text("Authorization expired. Forget locally and reconnect.") }
                        Toggle("Enable GitHub in this Space", isOn: Binding(get: { status.enabled }, set: { enabled in
                            run { try await GitHubSpaceConnector.shared.setEnabled(enabled, in: spaceID) }
                        }))
                        .disabled(activity != nil || (status.expired && !status.enabled))
                        Button("Forget Local Connection", role: .destructive) { confirmForget = true }
                            .disabled(activity != nil)
                    }
                    if status.enabled && !status.expired {
                        Section("Repository issues") {
                            TextField("Issue number", text: $issueNumber)
                                .onChange(of: issueNumber) { issue = nil }
                            Button("Read Issue") {
                                guard let number = Int(issueNumber), number > 0 else { return }
                                run {
                                    issue = try await GitHubSpaceConnector.shared.readIssue(number, in: spaceID)
                                }
                            }
                            .disabled(activity != nil || (Int(issueNumber) ?? 0) <= 0)
                            if let issue, issue.number == Int(issueNumber) {
                                Text("#\(issue.number) · \(issue.state) · \(issue.title)")
                                TextField("Comment", text: $comment, axis: .vertical)
                                    .lineLimit(3...5)
                                Button("Review Comment") { confirmComment = true }
                                    .disabled(activity != nil || !canComment)
                            }
                        }
                    }
                } else {
                    Section("Connect") {
                        Text("Not connected").accessibilityIdentifier("spaceGitHubDisconnected")
                        TextField("GitHub App client ID", text: $clientID)
                            .accessibilityIdentifier("spaceGitHubClientID")
                        TextField("Repository (owner/name)", text: $repository)
                            .accessibilityIdentifier("spaceGitHubRepository")
                        Text("Use a GitHub App installed only on the selected repository, with device flow and expiring user tokens enabled. No client secret is used.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Get Device Code") {
                            run {
                                let repo = try GitHubRepository(repository)
                                device = try await GitHubSpaceConnector.shared.begin(
                                    in: spaceID, clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines), repository: repo
                                )
                                guard let device else { return }
                                try await GitHubSpaceConnector.shared.finish(device.attempt, in: spaceID)
                                message = "Connected. Enable GitHub when ready."
                            }
                        }
                        .accessibilityIdentifier("spaceGitHubDeviceCode")
                        .disabled(activity != nil || clientID.isEmpty || repository.isEmpty)
                        if let device {
                            LabeledContent("Code", value: device.userCode)
                                .textSelection(.enabled)
                            Link("Open GitHub device authorization", destination: GitHubSpaceConnector.verificationURL)
                        }
                    }
                }
                if !message.isEmpty { Text(message).textSelection(.enabled) }
            }
            .formStyle(.grouped)
            HStack {
                if activity != nil {
                    ProgressView().controlSize(.small)
                    Button("Cancel Request") { activity?.cancel() }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("spaceGitHubDone")
            }
        }
        .padding(20)
        .frame(width: 520, height: 490)
        .task { await refresh() }
        .onDisappear { activity?.cancel() }
        .confirmationDialog("Post this comment to GitHub?", isPresented: $confirmComment, titleVisibility: .visible) {
            Button("Post to GitHub") {
                guard let issue, issue.number == Int(issueNumber), let status, canComment else { return }
                let body = comment
                run {
                    try await GitHubSpaceConnector.shared.postComment(body, issue: issue.number, expectedRepository: status.repository, in: spaceID)
                    comment = ""
                    message = "Comment posted."
                }
            }
        } message: {
            Text("\(status?.repository ?? "") #\(issue?.number ?? 0)\n\n\(comment)")
        }
        .confirmationDialog("Remove this Space’s saved GitHub credential?", isPresented: $confirmForget) {
            Button("Forget Locally", role: .destructive) {
                run {
                    try await GitHubSpaceConnector.shared.forget(in: spaceID)
                    issue = nil
                    comment = ""
                }
            }
        } message: {
            Text("This removes it from this Mac, not from your GitHub account’s authorized apps.")
        }
    }

    private var canComment: Bool {
        !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && comment.utf8.count <= 4000
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        message = ""
        activity = Task { @MainActor in
            defer { activity = nil; device = nil }
            do {
                try await action()
            } catch is CancellationError {
                if let device { await GitHubSpaceConnector.shared.cancel(device.attempt, in: spaceID) }
            } catch let error as GitHubConnectorError {
                message = error.localizedDescription
            } catch {
                message = GitHubConnectorError.unavailable.localizedDescription
            }
            await refresh()
        }
    }

    private func refresh() async {
        do {
            status = try await GitHubSpaceConnector.shared.status(in: spaceID)
        } catch let error as GitHubConnectorError {
            status = nil
            message = error.localizedDescription
        } catch {
            status = nil
            message = GitHubConnectorError.unavailable.localizedDescription
        }
    }
}
