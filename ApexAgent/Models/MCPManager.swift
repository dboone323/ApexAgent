import Foundation
import FoundationModels
import Observation
import SharedKit

public struct MCPServerConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var command: String
    public var arguments: [String]
    public var transport: String
    public var endpointURL: String?

    public init(
        id: UUID = UUID(),
        name: String,
        command: String,
        arguments: [String] = [],
        transport: String = "stdio",
        endpointURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.arguments = arguments
        self.transport = transport
        self.endpointURL = endpointURL
    }
}

@Observable
@MainActor
final class MCPManager: OrchestratorProvider {
    static let shared = MCPManager()
    
    var dataBus: AppGroupDataBus { AppGroupDataBus.shared }
    
    var servers: [MCPServerConfig] = []
    private var clients: [UUID: MCPClient] = [:]
    private var eventLogger: ToolEventLogger?
    private var disabledServerIDs: Set<UUID> = []
    private static let disabledServersKey = "apex.mcpDisabledServers"

    /// Stable IDs for built-in servers so disabling survives restarts even when
    /// the config is re-seeded or an older version removed it.
    private static let builtinServerIDs: [String: UUID] = [
        "Filesystem MCP": UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
        "Git MCP": UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        "xcode-native": UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
        "xcodebuildmcp": UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    ]

    static func normalizeBuiltinIDs(_ servers: inout [MCPServerConfig]) {
        for index in servers.indices {
            if let stableID = builtinServerIDs[servers[index].name] {
                servers[index].id = stableID
            }
        }
    }
    
    private var _orchestrator: AgentOrchestrator?
    private let persistsConfigs: Bool
    var orchestrator: AgentOrchestrator {
        get {
            if let o = _orchestrator { return o }
            let o = AppDelegate.sharedOrchestrator
            _orchestrator = o
            return o
        }
        set {
            _orchestrator = newValue
        }
    }
    
    init(persistsConfigs: Bool = true) {
        self.persistsConfigs = persistsConfigs
        if persistsConfigs {
            loadConfigs()
        }
    }
    
    func setEventLogger(_ logger: ToolEventLogger) {
        self.eventLogger = logger
    }
    
    func loadConfigs() {
        var loadedServers: [MCPServerConfig] = []
        if let data = UserDefaults.standard.data(forKey: "apex.mcpServers"),
           let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            loadedServers = decoded
        }
        
        // Derive the default workspace without hardcoding any developer path.
        // Priority: configured setting → user's home directory → cwd.
        let finalPath = Self.defaultWorkspacePath()

        if !loadedServers.contains(where: { $0.name == "Filesystem MCP" }) {
            loadedServers.append(MCPServerConfig(
                name: "Filesystem MCP",
                command: "npx",
                arguments: ["-y", "@modelcontextprotocol/server-filesystem", finalPath]
            ))
        }
        
        // Remove any previously-saved Git MCP configs (from older app versions
        // that auto-loaded it) so they cannot bypass the opt-in gate below.
        loadedServers.removeAll(where: { $0.name == "Git MCP" })
        
        // Git MCP requires the python module and a real repo path; only load
        // it when explicitly enabled so beta/CI runs don't spam stderr.
        if ProcessInfo.processInfo.environment["APEX_ENABLE_GIT_MCP"] == "1",
           !loadedServers.contains(where: { $0.name == "Git MCP" }) {
            loadedServers.append(MCPServerConfig(
                name: "Git MCP",
                command: "/usr/bin/env",
                arguments: ["python3", "-m", "mcp_server_git", "--repository", finalPath]
            ))
        }
        
        // Auto-seed Xcode 27 MCP servers if their binaries exist on disk.
        let xcodeBuildMCPPath = "/Users/danielstevens/.local/bin/xcodebuildmcp"
        let resolvedXcodeBuildMCPPath = FileManager.default.fileExists(atPath: xcodeBuildMCPPath)
            ? xcodeBuildMCPPath
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/xcodebuildmcp").path
        if FileManager.default.fileExists(atPath: resolvedXcodeBuildMCPPath),
           !loadedServers.contains(where: { $0.name == "xcodebuildmcp" }) {
            loadedServers.append(MCPServerConfig(
                name: "xcodebuildmcp",
                command: resolvedXcodeBuildMCPPath,
                arguments: ["mcp"]
            ))
        }
        
        if let mcpBridgeCommand = Self.resolveXcodeMCPBridgeCommand() {
            loadedServers.removeAll(where: { $0.name == "xcode-native" })
            loadedServers.append(MCPServerConfig(
                name: "xcode-native",
                command: mcpBridgeCommand.command,
                arguments: mcpBridgeCommand.arguments
            ))
        } else {
            loadedServers.removeAll(where: { $0.name == "xcode-native" })
        }
        
        let oldDisabled = Self.loadDisabledServerIDs()
        let (normalized, migratedDisabled) = Self.normalizeForLoad(loadedServers, disabled: oldDisabled)
        self.servers = normalized
        self.disabledServerIDs = oldDisabled.union(migratedDisabled)
        saveConfigs()
    }

    /// Normalizes IDs on load and migrates disabled-state entries whose old ID
    /// was replaced by a stable built-in ID.
    static func normalizeForLoad(_ servers: [MCPServerConfig], disabled: Set<UUID>) -> (servers: [MCPServerConfig], migratedDisabled: Set<UUID>) {
        var loaded = servers
        let oldIDs = loaded.map(\.id)
        // Preserve saved IDs first: never blanket-promote built-ins to their
        // stable IDs, or duplicate names lose the per-connection identity.
        normalizeDuplicateIDs(&loaded)
        let migrated: Set<UUID> = Set(loaded.indices.compactMap { index in
            guard disabled.contains(oldIDs[index]) else { return nil }
            let stableID = builtinServerIDs[loaded[index].name]
            guard loaded[index].id == oldIDs[index] || stableID == loaded[index].id else {
                return nil
            }
            return loaded[index].id
        })
        return (loaded, migrated)
    }

    /// Replaces duplicate UUIDs with stable built-in IDs or fresh UUIDs so
    /// clients keyed by UUID cannot collide.
    static func normalizeDuplicateIDs(_ servers: inout [MCPServerConfig]) {
        var counts: [UUID: Int] = [:]
        for server in servers {
            counts[server.id, default: 0] += 1
        }
        var assigned: Set<UUID> = []
        for index in servers.indices {
            let id = servers[index].id
            if counts[id] == 1 {
                // Unique saved ID: keep it, even for a built-in name.
                assigned.insert(id)
                continue
            }
            if let stableID = builtinServerIDs[servers[index].name], !assigned.contains(stableID) {
                servers[index].id = stableID
                assigned.insert(stableID)
            } else {
                var candidate = UUID()
                while assigned.contains(candidate) { candidate = UUID() }
                servers[index].id = candidate
                assigned.insert(candidate)
            }
        }
    }

    private static func loadDisabledServerIDs() -> Set<UUID> {
        guard let data = UserDefaults.standard.data(forKey: disabledServersKey),
              let ids = try? JSONDecoder().decode([UUID].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    private func saveDisabledServerIDs() {
        if let data = try? JSONEncoder().encode(Array(disabledServerIDs)) {
            UserDefaults.standard.set(data, forKey: Self.disabledServersKey)
        }
    }

    private static func resolveXcodeMCPBridgeCommand() -> (command: String, arguments: [String])? {
        let directCandidates = [
            "/Applications/Xcode-beta.app/Contents/Developer/usr/bin/mcpbridge",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/mcpbridge"
        ]
        for candidate in directCandidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return (candidate, [])
        }
        let xcrunPath = "/usr/bin/xcrun"
        guard FileManager.default.fileExists(atPath: xcrunPath) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: xcrunPath)
        process.arguments = ["--find", "mcpbridge"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? (xcrunPath, ["mcpbridge"]) : nil
        } catch {
            return nil
        }
    }
    
    func saveConfigs() {
        guard persistsConfigs else { return }
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: "apex.mcpServers")
        }
        saveDisabledServerIDs()
    }

    /// Servers currently exposed to the toolbox and agents.
    var enabledServers: [MCPServerConfig] {
        servers.filter { !disabledServerIDs.contains($0.id) }
    }

    /// Enables or disables an MCP server without removing its configuration.
    /// Disabled servers are omitted from `enabledServers` and tool loading.
    func setEnabled(_ enabled: Bool, id: UUID) {
        guard servers.contains(where: { $0.id == id }) else { return }
        if enabled {
            disabledServerIDs.remove(id)
        } else {
            disabledServerIDs.insert(id)
        }
        saveConfigs()
    }

    /// The default workspace path used to seed MCP filesystem/git servers.
    /// Resolution order (no hardcoded developer paths):
    ///   1. User-configured `apex.workspacePath` in UserDefaults (if it exists).
    ///   2. `APEX_WORKSPACE` environment variable (if set).
    ///   3. The current user's home directory.
    ///   4. The process current working directory.
    static func defaultWorkspacePath() -> String {
        if let configured = UserDefaults.standard.string(forKey: "apex.workspacePath"),
           !configured.isEmpty {
            return configured
        }
        if let envPath = ProcessInfo.processInfo.environment["APEX_WORKSPACE"],
           !envPath.isEmpty {
            return envPath
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if FileManager.default.fileExists(atPath: home) {
            return home
        }
        return FileManager.default.currentDirectoryPath
    }

    func addServer(_ config: MCPServerConfig) {
        servers.append(config)
        saveConfigs()
    }
    
    func removeServer(id: UUID) {
        if let client = clients[id] {
            Task {
                await client.stop()
            }
        }
        clients.removeValue(forKey: id)
        servers.removeAll(where: { $0.id == id })
        saveConfigs()
    }
    
    enum ConnectionCheck: Equatable {
        case notRegistered
        case notRunning
        case responding
        case notResponding
    }

    /// Checks a configured process without creating a client or starting a command.
    func checkRunningConnection(id: UUID) async -> ConnectionCheck {
        guard servers.contains(where: { $0.id == id }) else { return .notRegistered }
        guard let client = clients[id], await client.isRunning() else { return .notRunning }
        guard servers.contains(where: { $0.id == id }) else { return .notRegistered }
        guard clients[id] === client else { return .notRunning }
        let responding = await client.ping()
        guard servers.contains(where: { $0.id == id }) else { return .notRegistered }
        guard clients[id] === client else { return .notRunning }
        return responding ? .responding : .notResponding
    }

    func resetClientCircuit(id: UUID) async {
        if let client = clients[id] {
            await client.resetCircuit()
        }
    }

    /// Restart a previously-started MCP server by stopping and re-starting its client.
    func restartServer(id: UUID) async throws {
        guard let server = servers.first(where: { $0.id == id }) else {
            throw MCPError.connectionFailed("No MCP server found for id \(id)")
        }
        if let client = clients[id] {
            await client.stop()
            await client.resetCircuit()
            clients.removeValue(forKey: id)
        }
        // Re-create and start via getClient so it picks up any config changes.
        let newClient = getClient(for: server)
        try await newClient.start()
    }
    
    func getClient(for config: MCPServerConfig) -> MCPClient {
        if let client = clients[config.id] {
            return client
        }
        let logger = eventLogger ?? self.orchestrator
        let client = MCPClient(serverName: config.name, command: config.command, arguments: config.arguments, logger: logger, orchestrator: self, config: .default)
        clients[config.id] = client
        return client
    }
    
    func stopAll() async {
        for client in clients.values {
            await client.stop()
        }
        clients.removeAll()
    }

    func sessionForAgent(
        agent: RegisteredAgent,
        preference: AgentModelPreference,
        instructions: String,
        allowedTools: [String],
        toolCallingMode: GenerationOptions.ToolCallingMode,
        reasoningLevel: ContextOptions.ReasoningLevel? = nil,
        maxResponseTokens: Int? = nil,
        history: Transcript? = nil
    ) -> LanguageModelSession? {
        return orchestrator.sessionForAgent(
            agent: agent,
            preference: preference,
            instructions: instructions,
            allowedTools: allowedTools,
            toolCallingMode: toolCallingMode,
            reasoningLevel: reasoningLevel,
            maxResponseTokens: maxResponseTokens,
            history: history
        )
    }

    // MARK: - Markdown MCP Registry Export

    func exportMCPServersTable() -> String {
        guard !servers.isEmpty else {
            return "No external MCP servers configured."
        }

        var md = "### 🔌 Configured MCP Servers (\(servers.count) servers)\n\n"
        md += "| Server Name | Transport | Command | Arguments | In-Memory Client |\n"
        md += "|---|---|---|---|---|\n"

        for s in servers {
            let active = clients[s.id] != nil ? "🟢 Connected" : "⚪️ Offline"
            let cmd = s.command.isEmpty ? "None" : s.command
            let args = s.arguments.joined(separator: " ").replacingOccurrences(of: "|", with: "\\|")
            let safeName = s.name.replacingOccurrences(of: "|", with: "\\|")
            md += "| **\(safeName)** | `\(s.transport)` | `\(cmd)` | `\(args)` | \(active) |\n"
        }
        return md
    }

}

extension MCPServerConfig {
    /// Validates a server config before persistence/use. Returns nil when valid.
    public func validationError() -> String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "Server name must not be empty." }
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCmd.isEmpty { return "Server command must not be empty." }
        if transport != "stdio" && transport != "http" && transport != "sse" {
            return "Unsupported transport '\(transport)'. Expected stdio, http, or sse."
        }
        if (transport == "http" || transport == "sse") {
            guard let url = endpointURL, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "Transport '\(transport)' requires a non-empty endpointURL."
            }
            guard url.hasPrefix("http://") || url.hasPrefix("https://") else {
                return "endpointURL must start with http:// or https://."
            }
        }
        return nil
    }

    public var isValid: Bool { validationError() == nil }
}
