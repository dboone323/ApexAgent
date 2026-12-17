import SwiftUI

// MARK: - Plugins and existing MCP connections

/// Lists the MCP servers registered with the shared `MCPManager` and exposes a
/// per-server delete action. Removing a server also refreshes the dynamic tool
/// registry so stale tools disappear from the toolbox immediately.
struct DynamicToolboxManagerSection: View {
    @State private var mcpManager = MCPManager.shared
    @State private var showDashboard = false
    @State private var showScriptEditor = false
    @State private var showRegistry = false
    @State private var checkingConnections: Set<UUID> = []
    @State private var connectionChecks: [UUID: MCPManager.ConnectionCheck] = [:]

    var body: some View {
        VStack(spacing: 8) {
            ForEach(mcpManager.servers) { config in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(config.name)
                            .fontWeight(.medium)
                        Text("MCP")
                            .font(AppTheme.Font.mono(10))
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }
                    Spacer()
                    Toggle(isOn: Binding(
                        get: { mcpManager.enabledServers.contains { $0.id == config.id } },
                        set: { isOn in
                            mcpManager.setEnabled(isOn, id: config.id)
                            Task { await DynamicToolbox.shared.loadMCPTools() }
                        }
                    )) {
                        Text("Enabled")
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("pluginEnabled-\(config.id.uuidString)")
                    if let check = connectionChecks[config.id], let status = statusText(for: check) {
                        Text(status)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                            .accessibilityIdentifier("pluginHealthResult-\(config.id.uuidString)")
                    }
                    Button(checkingConnections.contains(config.id) ? "Checking…" : "Check Health") {
                        let id = config.id
                        guard checkingConnections.insert(id).inserted else { return }
                        connectionChecks[id] = nil
                        Task {
                            defer { checkingConnections.remove(id) }
                            let result = await mcpManager.checkRunningConnection(id: id)
                            if result != .notRegistered {
                                connectionChecks[id] = result
                            }
                        }
                    }
                    .disabled(checkingConnections.contains(config.id))
                    .accessibilityLabel("Check Health for \(config.name)")
                    .accessibilityIdentifier("pluginHealthCheck-\(config.id.uuidString)")
                    Button(role: .destructive) {
                        connectionChecks[config.id] = nil
                        mcpManager.removeServer(id: config.id)
                        DynamicToolbox.shared.loadTools()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("Enabled MCP tools still pass through the existing confirmation and risk tiers.")
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)

            Divider()
                .padding(.vertical, 4)

            HStack(spacing: 12) {
                Button {
                    showDashboard = true
                } label: {
                    Label("Connection Health", systemImage: "server.rack")
                }
                .accessibilityIdentifier("pluginConnectionHealth")

                Button {
                    showRegistry = true
                } label: {
                    Label("MCP Registry", systemImage: "globe")
                }

                Button {
                    showScriptEditor = true
                } label: {
                    Label("Script Editor", systemImage: "terminal")
                }

                Spacer()
            }
        }
        .sheet(isPresented: $showDashboard) {
            VStack {
                HStack {
                    Spacer()
                    Button("Close") { showDashboard = false }
                        .padding()
                }
                MCPServerDashboardView()
            }
        }
        .sheet(isPresented: $showRegistry) {
            VStack {
                HStack {
                    Spacer()
                    Button("Close") { showRegistry = false }
                        .padding()
                }
                MCPRegistryBrowserView()
            }
        }
        .sheet(isPresented: $showScriptEditor) {
            VStack {
                HStack {
                    Spacer()
                    Button("Close") { showScriptEditor = false }
                        .padding()
                }
                DynamicScriptEditorView()
            }
        }
    }

    private func statusText(for result: MCPManager.ConnectionCheck) -> String? {
        switch result {
        case .responding: "Last check: Responding"
        case .notResponding: "Last check: No response"
        case .notRunning: "Last check: Not running"
        case .notRegistered: nil
        }
    }
}

/// One entry point for existing connections and the existing manual MCP setup.
struct PluginsHubView: View {
    @State private var mcpManager = MCPManager.shared
    @State private var newServerName = ""
    @State private var newServerCommand = ""
    @State private var newServerArgs = ""

    var body: some View {
        Form {
            Section("Connections") {
                DynamicToolboxManagerSection()
            }
            addConnectionSection
        }
        .formStyle(.grouped)
        .navigationTitle("Plugins")
        .accessibilityIdentifier("pluginsHub")
    }

    private var addConnectionSection: some View {
        Section("Add a connection") {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
                Text("MCP command")
                    .font(AppTheme.Font.headline(11))
                    .bold()
                TextField("Server Name (e.g. Postgres)", text: $newServerName)
                    .accessibilityLabel("New Server Name")
                    .accessibilityIdentifier("pluginConnectionName")
                TextField("Command (e.g. node, npx, python)", text: $newServerCommand)
                    .autocorrectionDisabled()
                    .accessibilityLabel("New Server Command")
                TextField("Arguments (space-separated)", text: $newServerArgs)
                    .autocorrectionDisabled()
                    .accessibilityLabel("New Server Arguments")

                Button("Add Server & Load Tools") {
                    let args = newServerArgs.split(separator: " ").map { String($0) }
                    let config = MCPServerConfig(name: newServerName, command: newServerCommand, arguments: args)
                    mcpManager.addServer(config)

                    newServerName = ""
                    newServerCommand = ""
                    newServerArgs = ""

                    DynamicToolbox.shared.loadTools()
                }
                .disabled(newServerName.isEmpty || newServerCommand.isEmpty)
                .buttonStyle(.bordered)
                .padding(.top, AppTheme.Spacing.sm)
            }
        }
    }
}
