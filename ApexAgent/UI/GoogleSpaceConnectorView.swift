import AppKit
import SwiftUI

struct GoogleSpaceConnectorView: View {
    let spaceID: UUID
    let spaceName: String
    @Environment(\.dismiss) private var dismiss
    @State private var clientID = ""
    @State private var secret = ""
    @State private var status: GoogleSpaceConnector.Status?
    @State private var calendars: [GoogleSpaceConnector.Calendar]?
    @State private var error: String?
    @State private var work: Task<Void, Never>?
    @State private var callback: GoogleOAuthLoopback?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Google Calendar for \(spaceName)")
                .font(.headline)
                .accessibilityIdentifier("spaceGoogleTitle")
            Text("Read calendar names only. No event details, writes, or agent access.")
                .foregroundStyle(.secondary)
            if let status {
                Toggle("Enable calendar reads in this Space", isOn: Binding(get: { status.enabled }, set: { enabled in
                    calendars = nil
                    run { try await GoogleSpaceConnector.shared.setEnabled(enabled, in: spaceID) }
                }))
                .disabled(work != nil || status.expired)
                if status.expired { Text("Authorization expired. Forget the connection to reconnect.") }
                HStack {
                    Button("List calendars (up to 25)") {
                        run { calendars = try await GoogleSpaceConnector.shared.calendars(in: spaceID) }
                    }
                    .disabled(work != nil || !status.enabled || status.expired)
                    Button("Forget locally") {
                        calendars = nil
                        run { try await GoogleSpaceConnector.shared.forget(in: spaceID) }
                    }
                    .disabled(work != nil)
                }
                if let calendars {
                    if calendars.isEmpty { Text("No calendars returned.") }
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(calendars) { Text($0.summary) }
                        }
                    }.frame(maxHeight: 160)
                }
            } else {
                Text("Not connected").accessibilityIdentifier("spaceGoogleDisconnected")
                TextField("Google Desktop OAuth Client ID", text: $clientID)
                    .accessibilityIdentifier("spaceGoogleClientID")
                SecureField("Google Desktop OAuth Client Secret", text: $secret)
                    .accessibilityIdentifier("spaceGoogleClientSecret")
                Button("Connect in browser") {
                    run { try await connect() }
                }
                .disabled(work != nil || clientID.isEmpty || secret.isEmpty)
                .accessibilityIdentifier("spaceGoogleConnect")
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if work != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.accessibilityIdentifier("spaceGoogleDone")
            }
        }
        .padding(20)
        .frame(width: 450)
        .task { await refresh() }
        .onDisappear {
            work?.cancel()
            callback?.stop()
            secret = ""
            calendars = nil
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        error = nil
        work = Task { @MainActor in
            defer { work = nil }
            do { try await action() }
            catch let failure as GoogleConnectorError { error = failure.localizedDescription }
            catch is CancellationError {}
            catch { self.error = GoogleConnectorError.unavailable.localizedDescription }
            if !Task.isCancelled { await refresh() }
        }
    }

    private func refresh() async {
        do { status = try await GoogleSpaceConnector.shared.status(in: spaceID) }
        catch { self.error = GoogleConnectorError.keychain.localizedDescription }
    }

    private func connect() async throws {
        let client = try GoogleSpaceConnector.Client(id: clientID, secret: secret)
        secret = ""
        let authorization = try GoogleSpaceConnector.Authorization()
        let listener = try GoogleOAuthLoopback(state: authorization.state)
        callback = listener
        defer { listener.stop(); callback = nil }
        var redirect: URL?
        for try await event in listener.events {
            try Task.checkCancellation()
            switch event {
            case .ready(let url):
                redirect = url
                guard NSWorkspace.shared.open(authorization.url(client: client, loopback: url)) else {
                    throw GoogleConnectorError.unavailable
                }
            case .code(let code):
                guard let redirect else { throw GoogleConnectorError.authorization }
                try await GoogleSpaceConnector.shared.connect(code, authorization: authorization,
                                                              client: client, redirect: redirect, in: spaceID)
                return
            }
        }
        throw GoogleConnectorError.authorization
    }
}
