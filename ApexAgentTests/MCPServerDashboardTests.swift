import Testing
import Foundation
import SwiftUI
import AppKit
import Darwin
@testable import ApexAgentCore

// MARK: - MCPServerDashboardTests Suite

@MainActor
@Suite("MCPServerDashboardTests", .serialized)
struct MCPServerDashboardTests {

    /// Zero-mock policy: resolve the REAL filesystem MCP server installed on
    /// this machine. Returns nil when the toolchain is unavailable — callers
    /// then report "no MCP found".
    private func liveServer() -> (workspace: URL, command: String, arguments: [String])? {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("live_mcp_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let server = LiveMCP.filesystemServer(root: root.path) else {
            return nil
        }
        return (root, server.command, server.arguments)
    }

    // MARK: - 1. Health Checks & Lifecycle Probing

    @Test func testMCPClientHealthInitialState() async {
        let orchestrator = AgentOrchestrator()
        let client = MCPClient(
            serverName: "TestServer",
            command: "/bin/echo",
            arguments: [],
            logger: orchestrator,
            orchestrator: orchestrator
        )

        let health = await client.health()
        #expect(health.serverName == "TestServer")
        #expect(health.isRunning == false)
        #expect(health.circuitOpen == false)
        #expect(health.failureCount == 0)
        #expect(health.restartCountInWindow == 0)
    }

    @Test func testMCPClientHealthWithActiveProcess() async throws {
        guard let live = liveServer() else {
            Issue.record("no MCP found: @modelcontextprotocol/server-filesystem unavailable via npx")
            return
        }
        defer { try? FileManager.default.removeItem(at: live.workspace) }
        let orchestrator = AgentOrchestrator()
        let config = MCPClientConfig(
            requestTimeout: 20,
            pingTimeout: 10,
            maxRetries: 2,
            circuitFailureThreshold: 3,
            restartRateLimitWindow: 60,
            maxRestartsInWindow: 3
        )

        let client = MCPClient(
            serverName: "LiveFilesystemServer",
            command: live.command,
            arguments: live.arguments,
            logger: orchestrator,
            orchestrator: orchestrator,
            config: config
        )

        try await client.start()
        let isHealthy = await client.ping()
        #expect(isHealthy, "Live MCP server should respond healthy to ping")

        let health = await client.health()
        #expect(health.serverName == "LiveFilesystemServer")
        #expect(health.isRunning == true)
        #expect(health.circuitOpen == false)
        #expect(health.failureCount == 0)

        await client.stop()
        let stoppedHealth = await client.health()
        #expect(stoppedHealth.isRunning == false)
    }

    // MARK: - Issue #36 Production MCP Cold-Cache TLS Regression Tests

    @Test func testMCPClientBuildSpawnEnvironmentGainsSystemCACertWhenAbsent() {
        let emptyBase: [String: String] = [:]
        let env = MCPClient.buildSpawnEnvironment(baseEnvironment: emptyBase)
        if FileManager.default.fileExists(atPath: "/etc/ssl/cert.pem") {
            #expect(env["NODE_EXTRA_CA_CERTS"] == "/etc/ssl/cert.pem")
        } else {
            #expect(env["NODE_EXTRA_CA_CERTS"] == nil)
        }
        #expect(env["PATH"] != nil)
    }

    @Test func testMCPClientBuildSpawnEnvironmentPreservesPreSetValue() {
        let customCA = "/custom/ca-certificates.crt"
        let baseWithCA = ["NODE_EXTRA_CA_CERTS": customCA]
        let env = MCPClient.buildSpawnEnvironment(baseEnvironment: baseWithCA)
        #expect(env["NODE_EXTRA_CA_CERTS"] == customCA)
    }

    @Test func testMCPClientColdCacheSpawnSucceedsWithoutParentNodeCA() async throws {
        guard let live = liveServer() else {
            Issue.record("no MCP found: @modelcontextprotocol/server-filesystem unavailable via npx")
            return
        }
        defer { try? FileManager.default.removeItem(at: live.workspace) }

        let originalCA = getenv("NODE_EXTRA_CA_CERTS").map { String(cString: $0) }
        unsetenv("NODE_EXTRA_CA_CERTS")
        defer {
            if let originalCA {
                setenv("NODE_EXTRA_CA_CERTS", originalCA, 1)
            }
        }

        let orchestrator = AgentOrchestrator()
        let config = MCPClientConfig(
            requestTimeout: 20,
            pingTimeout: 10,
            maxRetries: 2,
            circuitFailureThreshold: 3,
            restartRateLimitWindow: 60,
            maxRestartsInWindow: 3
        )

        let client = MCPClient(
            serverName: "LiveColdCacheServer",
            command: live.command,
            arguments: live.arguments,
            logger: orchestrator,
            orchestrator: orchestrator,
            config: config
        )

        try await client.start()
        let isHealthy = await client.ping()
        #expect(isHealthy, "Live MCP server should respond healthy to ping on cold cache without parent NODE_EXTRA_CA_CERTS")

        let health = await client.health()
        #expect(health.serverName == "LiveColdCacheServer")
        #expect(health.isRunning == true)
        #expect(health.circuitOpen == false)
        #expect(health.failureCount == 0)

        await client.stop()
        let stoppedHealth = await client.health()
        #expect(stoppedHealth.isRunning == false)
    }

    @Test func testMCPClientCircuitBreakerTripAndReset() async {
        let orchestrator = AgentOrchestrator()
        let client = MCPClient(
            serverName: "CircuitTestServer",
            command: "/bin/echo",
            arguments: [],
            logger: orchestrator,
            orchestrator: orchestrator
        )

        #expect(!(await client.isCircuitOpen()))

        // Manually trip circuit breaker
        await client.openCircuit()
        #expect(await client.isCircuitOpen())
        let healthOpen = await client.health()
        #expect(healthOpen.circuitOpen == true)

        // Reset circuit breaker
        await client.resetCircuit()
        #expect(!(await client.isCircuitOpen()))
        let healthReset = await client.health()
        #expect(healthReset.circuitOpen == false)
        #expect(healthReset.failureCount == 0)
    }

    // MARK: - 2. Roundtrip Latency Probing

    @Test func testMCPClientMeasureLatencySuccess() async throws {
        guard let live = liveServer() else {
            Issue.record("no MCP found: @modelcontextprotocol/server-filesystem unavailable via npx")
            return
        }
        defer { try? FileManager.default.removeItem(at: live.workspace) }
        let orchestrator = AgentOrchestrator()
        let config = MCPClientConfig(
            requestTimeout: 5,
            pingTimeout: 3,
            maxRetries: 2,
            circuitFailureThreshold: 3,
            restartRateLimitWindow: 60,
            maxRestartsInWindow: 3
        )

        let client = MCPClient(
            serverName: "LatencyProbeServer",
            command: live.command,
            arguments: live.arguments,
            logger: orchestrator,
            orchestrator: orchestrator,
            config: config
        )

        // Probing latency on a live server
        let latencyMs = await client.measureLatency()
        #expect(latencyMs != nil, "Latency measurement should succeed for responsive MCP server")

        if let latency = latencyMs {
            #expect(latency > 0.0, "Latency in milliseconds must be strictly positive")
            #expect(latency < 5000.0, "Local MCP server latency should be under 5 seconds")
        }

        await client.stop()
    }

    @Test func testMCPClientMeasureLatencyFailsOnUnreachableServer() async {
        let orchestrator = AgentOrchestrator()
        let config = MCPClientConfig(
            requestTimeout: 1,
            pingTimeout: 1,
            maxRetries: 0,
            circuitFailureThreshold: 1,
            restartRateLimitWindow: 60,
            maxRestartsInWindow: 1
        )

        // Point to non-responsive / non-existent command
        let client = MCPClient(
            serverName: "UnreachableServer",
            command: "/usr/bin/nonexistent_binary_apex_unreachable",
            arguments: [],
            logger: orchestrator,
            orchestrator: orchestrator,
            config: config
        )

        let latency = await client.measureLatency()
        #expect(latency == nil, "Latency measurement must return nil when server is unreachable or fails to start")

        await client.stop()
    }

    // MARK: - 3. Tool Catalog Discovery & Calling

    @Test func testMCPClientToolCatalogDiscovery() async throws {
        guard let live = liveServer() else {
            Issue.record("no MCP found: @modelcontextprotocol/server-filesystem unavailable via npx")
            return
        }
        defer { try? FileManager.default.removeItem(at: live.workspace) }
        let orchestrator = AgentOrchestrator()
        let client = MCPClient(
            serverName: "ToolCatalogServer",
            command: live.command,
            arguments: live.arguments,
            logger: orchestrator,
            orchestrator: orchestrator
        )

        let tools = try await client.listRegisteredTools()
        #expect(!tools.isEmpty, "Tool catalog should discover registered tools")

        let readFile = try #require(tools.first { $0.name == "read_file" })
        #expect(!(readFile.description?.isEmpty ?? true))
        #expect(readFile.inputSchema.type == "object")

        await client.stop()
    }

    // MARK: - 4. Dynamic Script Editor Execution

    @Test func testDynamicScriptEditorTestRunSuccess() async throws {
        let tempDir = ApexAgentStoragePaths.tools.appendingPathComponent("mcp_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptFile = tempDir.appendingPathComponent("custom_calculator.sh")
        let scriptContent = """
        #!/bin/zsh
        # Dynamic tool script test
        input_args="$APEX_ARGS"
        echo "SCRIPT_OUTPUT: Successfully processed $input_args"
        exit 0
        """
        try scriptContent.write(to: scriptFile, atomically: true, encoding: .utf8)
        chmod(scriptFile.path, 0o755)

        let jsonPayload = "{\"operation\":\"add\",\"a\":10,\"b\":20}"
        let result = try await executeDynamicScript(
            scriptPath: scriptFile.path,
            jsonArguments: jsonPayload
        )

        #expect(result.exitCode == 0, "Script should exit with code 0 on success")
        #expect(result.stdout.contains("SCRIPT_OUTPUT: Successfully processed \(jsonPayload)"))
        #expect(result.stderr.isEmpty, "Stderr should be empty on successful run")
        #expect(result.duration >= 0.0, "Execution duration should be positive")
    }

    @Test func testDynamicScriptEditorTestRunErrorCapture() async throws {
        let tempDir = ApexAgentStoragePaths.tools.appendingPathComponent("mcp_test_err_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptFile = tempDir.appendingPathComponent("failing_tool.sh")
        let scriptContent = """
        #!/bin/zsh
        echo "Fatal: Invalid configuration parameters" >&2
        exit 42
        """
        try scriptContent.write(to: scriptFile, atomically: true, encoding: .utf8)
        chmod(scriptFile.path, 0o755)

        let result = try await executeDynamicScript(
            scriptPath: scriptFile.path,
            jsonArguments: "{}"
        )

        #expect(result.exitCode == 42, "Script should return exit code 42")
        #expect(result.stderr.contains("Fatal: Invalid configuration parameters"), "Stderr should capture error output")
    }

    @MainActor
    @Test func testDynamicToolboxToolRegistrationAndExecution() async throws {
        let tempDir = ApexAgentStoragePaths.tools.appendingPathComponent("toolbox_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptFile = tempDir.appendingPathComponent("echo_tool.sh")
        let scriptContent = """
        #!/bin/zsh
        echo "DYNAMIC_TOOL_EXEC_OK: $APEX_ARGS"
        exit 0
        """
        try scriptContent.write(to: scriptFile, atomically: true, encoding: .utf8)
        chmod(scriptFile.path, 0o755)

        let toolbox = DynamicToolbox.shared
        let toolEntry = DynamicToolbox.DynamicToolEntry(
            name: "unit_test_echo",
            description: "Echoes test input",
            scriptPath: scriptFile.path,
            schema: ["name": "unit_test_echo", "parameters": ["type": "object"]],
            mcpServerId: nil
        )

        toolbox.registerToolForTesting(name: "unit_test_echo", entry: toolEntry)
        defer { toolbox.removeToolForTesting(name: "unit_test_echo") }

        let testArgs = "{\"message\":\"hello_world\"}"
        let output = try await toolbox.executeTool(name: "unit_test_echo", jsonArguments: testArgs)
        #expect(output.contains("DYNAMIC_TOOL_EXEC_OK: {\"message\":\"hello_world\"}"))
    }

    // MARK: - 5. Transport Configuration & Server Management

    @Test func testMCPServerConfigTransportRepresentation() {
        let stdioConfig = MCPServerConfig(
            name: "StdioServer",
            command: "npx",
            arguments: ["-y", "@modelcontextprotocol/server-filesystem"],
            transport: "stdio",
            endpointURL: nil
        )
        #expect(stdioConfig.transport == "stdio")
        #expect(stdioConfig.command == "npx")
        #expect(stdioConfig.arguments.count == 2)

        let sseConfig = MCPServerConfig(
            name: "RemoteSSE",
            command: "http://localhost:8080/sse",
            arguments: [],
            transport: "sse",
            endpointURL: "http://localhost:8080/sse"
        )
        #expect(sseConfig.transport == "sse")
        #expect(sseConfig.endpointURL == "http://localhost:8080/sse")
    }

    @Test func testRegisteredConnectionHealthDoesNotStartTheRealFilesystemServer() async throws {
        let live = try #require(liveServer(), "Requires the real cached filesystem MCP server")
        defer { try? FileManager.default.removeItem(at: live.workspace) }
        let manager = MCPManager(persistsConfigs: false)
        let server = MCPServerConfig(name: "Plugins Health Filesystem", command: live.command, arguments: live.arguments)

        #expect(await manager.checkRunningConnection(id: server.id) == .notRegistered)
        manager.addServer(server)
        #expect(await manager.checkRunningConnection(id: server.id) == .notRunning)
        let client = manager.getClient(for: server)
        #expect(await manager.checkRunningConnection(id: server.id) == .notRunning)
        #expect(await !client.isRunning())

        do {
            try await client.start()
            #expect(await manager.checkRunningConnection(id: server.id) == .responding)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
        #expect(await manager.checkRunningConnection(id: server.id) == .notRunning)
        #expect(await !client.isRunning())
        manager.removeServer(id: server.id)
        #expect(await manager.checkRunningConnection(id: server.id) == .notRegistered)
    }

    @Test func testMCPManagerRestartServer() async throws {
        guard let live = liveServer() else {
            Issue.record("no MCP found: @modelcontextprotocol/server-filesystem unavailable via npx")
            return
        }
        defer { try? FileManager.default.removeItem(at: live.workspace) }
        let config = MCPServerConfig(
            name: "RestartableServer",
            command: live.command,
            arguments: live.arguments
        )
        let manager = MCPManager(persistsConfigs: false)
        manager.addServer(config)
        defer { manager.removeServer(id: config.id) }

        let client = manager.getClient(for: config)
        try await client.start()
        #expect(await client.isRunning())

        // Restart server
        try await manager.restartServer(id: config.id)
        let restartedClient = manager.getClient(for: config)
        #expect(await restartedClient.isRunning())
    }

    // MARK: - 6. SwiftUI View Hosting Tests

    @Test func testMCPServerDashboardViewHosting() {
        ViewHost.host(MCPServerDashboardView(), pump: 0.1)
    }

    @Test func testDynamicScriptEditorViewHosting() {
        ViewHost.host(DynamicScriptEditorView(), pump: 0.1)
    }

    @Test func testDynamicToolboxManagerSectionHosting() {
        ViewHost.host(DynamicToolboxManagerSection(), pump: 0.1)
    }

    // MARK: - 7. Process Tree Cleanup on stop() (audit H5)

    /// Reproduces audit H5: an MCP server that spawns a child worker subprocess
    /// (e.g. the node child that `npx @modelcontextprotocol/server-filesystem`
    /// launches). `stop()` must tear down the whole process group so the child
    /// is not orphaned after shutdown.
    ///
    /// We drive MCPClient against a hand-written JSON-RPC/stdio server
    /// (no network/npx dependency) that: prints a readiness banner, spawns a
    /// long-lived `sleep` child worker, completes the `initialize` handshake,
    /// then idles so the child outlives the handshake. Before stop() the child
    /// must be alive; after stop() it must be dead — proving killpg(2) reached
    /// the entire tree rather than just the main server pid.
    @Test func testMCPClientStopKillsChildWorkerProcessTree() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mcp_pgreep_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pidfilePath = tmp.appendingPathComponent("child.pid").path

        // Minimal JSON-RPC stdio server. `$child` and the id are literal shell;
        // only the pidfile path is interpolated (POSIX-safe temp path, no spaces).
        let serverScript = tmp.appendingPathComponent("server.sh")
        let scriptContent = """
#!/bin/zsh
# Readiness banner — MCPClient waits for this before sending `initialize`.
printf 'running on stdio\n' >&2
# Spawn a long-lived child worker that must be reaped by stop()'s process-group kill.
sleep 300 &
child=$!
printf '%s\n' "$child" > "\(pidfilePath)"
# (1) read initialize request
IFS= read -r line || exit 0
# (2) reply to initialize — id 1 is MCPClient's first request id
printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"TestMCP","version":"1.0"}}}\n'
# (3) consume notifications/initialized (best effort)
IFS= read -r line || true
# Idle until the process group is signalled by MCPClient.stop().
wait "$child" 2>/dev/null
"""
        try scriptContent.write(to: serverScript, atomically: true, encoding: .utf8)
        chmod(serverScript.path, 0o755)

        let orchestrator = AgentOrchestrator()
        let client = MCPClient(
            serverName: "ProcessTreeTest",
            command: serverScript.path,
            arguments: [],
            logger: orchestrator,
            orchestrator: orchestrator,
            config: MCPClientConfig(
                requestTimeout: 20, pingTimeout: 10, maxRetries: 2,
                circuitFailureThreshold: 3, restartRateLimitWindow: 60, maxRestartsInWindow: 3
            )
        )

        try await client.start()
        #expect(await client.isRunning(), "MCPClient should be running after start()")

        // Collect the spawned child worker's pid (written by the server script
        // during the handshake). Poll briefly for robustness.
        let pidFileURL = URL(fileURLWithPath: pidfilePath)
        var childPid: pid_t?
        let pidDeadline = Date().addingTimeInterval(5)
        while Date() < pidDeadline {
            if let data = try? String(contentsOf: pidFileURL, encoding: .utf8),
               let value = Int(data.trimmingCharacters(in: .whitespacesAndNewlines)),
               value > 0 {
                childPid = pid_t(value)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let pid = try #require(childPid)
        #expect(kill(pid, 0) == 0, "child worker must be alive immediately after start")

        // stop() must signal the whole process group — including the child.
        await client.stop()

        // Give the signalled processes a moment to exit, then assert the child
        // is gone. A child that survived would indicate stop() only signalled
        // the main pid (the pre-fix orphaning behaviour).
        var reaped = false
        let settleDeadline = Date().addingTimeInterval(2)
        while Date() < settleDeadline {
            if kill(pid, 0) != 0 { reaped = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(reaped, "child worker must be reaped by MCPClient.stop()'s process-group kill")
        #expect(!(await client.isRunning()), "client should report stopped")
    }
}

@Test @MainActor
func disabledMCPServerIsHiddenFromEnabledServers() {
    let manager = MCPManager(persistsConfigs: false)
    let server = MCPServerConfig(name: "Test MCP", command: "/bin/true")
    manager.addServer(server)

    #expect(manager.enabledServers.contains { $0.id == server.id })

    manager.setEnabled(false, id: server.id)
    #expect(!manager.enabledServers.contains { $0.id == server.id })

    manager.setEnabled(true, id: server.id)
    #expect(manager.enabledServers.contains { $0.id == server.id })
}

@Test @MainActor
func builtinMCPIDsAreStableAcrossReloads() {
    var servers = [
        MCPServerConfig(name: "Git MCP", command: "/usr/bin/env"),
        MCPServerConfig(name: "xcode-native", command: "/usr/bin/xcrun")
    ]
    MCPManager.normalizeBuiltinIDs(&servers)

    let expected = [
        UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    ]
    #expect(servers.map(\.id) == expected)

    var reloaded = servers
    MCPManager.normalizeBuiltinIDs(&reloaded)
    #expect(reloaded == servers)
}

private func makeTestMCPServer(delay: String, tool: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mcp-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let script = dir.appendingPathComponent("server.py")
    try """
    #!/usr/bin/env python3
    import json, sys, time
    delay = float(sys.argv[1])
    tool = sys.argv[2]
    def send(obj):
        sys.stdout.write(json.dumps(obj) + "\\n")
        sys.stdout.flush()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        method = msg.get("method")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": msg.get("id"), "result": {
                "protocolVersion": "2024-11-05", "capabilities": {},
                "serverInfo": {"name": "test", "version": "1"}}})
        elif method == "tools/list":
            time.sleep(delay)
            send({"jsonrpc": "2.0", "id": msg.get("id"), "result": {"tools": [
                {"name": tool, "description": "test", "inputSchema": {"type": "object", "properties": {}}}
            ]}})
        elif method and msg.get("id") is not None:
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
    """.write(to: script, atomically: true, encoding: .utf8)
    return script
}

@Test @MainActor
func duplicateMCPUIDsAreNormalized() {
    let id = UUID()
    var servers = [
        MCPServerConfig(id: id, name: "xcode-native", command: "/usr/bin/xcrun"),
        MCPServerConfig(id: id, name: "Filesystem MCP", command: "npx")
    ]
    MCPManager.normalizeDuplicateIDs(&servers)
    #expect(servers[0].id == UUID(uuidString: "33333333-3333-4333-8333-333333333333")!)
    #expect(servers[1].id == UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
    #expect(servers.map(\.id).count == 2)
}

@Test @MainActor
func restartIdentityMigrationPreservesDisabledBuiltin() {
    let oldID = UUID()
    let loaded = MCPManager.normalizeForLoad(
        [MCPServerConfig(id: oldID, name: "Filesystem MCP", command: "npx")],
        disabled: [oldID]
    )
    // A saved ID is authoritative: it must not be replaced by the stable ID.
    #expect(loaded.servers.first?.id == oldID)
    #expect(loaded.migratedDisabled.contains(oldID))
    #expect(!loaded.migratedDisabled.contains(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!))
}

@Test @MainActor
func duplicateBuiltInNamesPreserveSavedIDsAndDisabledState() {
    let disabledID = UUID()
    let enabledID = UUID()
    let loaded = MCPManager.normalizeForLoad(
        [
            MCPServerConfig(id: disabledID, name: "Filesystem MCP", command: "npx"),
            MCPServerConfig(id: enabledID, name: "Filesystem MCP", command: "npx")
        ],
        disabled: [disabledID]
    )

    #expect(loaded.servers.map(\.id).sorted() == [disabledID, enabledID].sorted())
    #expect(loaded.migratedDisabled.contains(disabledID))
    #expect(!loaded.migratedDisabled.contains(enabledID))

    let disabled = Set([disabledID]).union(loaded.migratedDisabled)
    #expect(disabled.contains(disabledID))
    #expect(!disabled.contains(enabledID))
}

@Test @MainActor
func disabledDynamicToolsSkipMCP() async throws {
    let manager = MCPManager.shared
    let tool = "guard_tool_\(UUID().uuidString.prefix(8))"
    let script = try makeTestMCPServer(delay: "0", tool: tool)
    let server = MCPServerConfig(name: "guard-\(UUID().uuidString.prefix(6))",
                                command: "/usr/bin/python3",
                                arguments: [script.path, "0", tool])
    manager.addServer(server)
    defer { manager.removeServer(id: server.id) }

    setenv("APEX_DISABLE_DYNAMIC_TOOLS", "1", 1)
    defer { unsetenv("APEX_DISABLE_DYNAMIC_TOOLS") }
    DynamicToolbox.shared.reloadMCPTools()
    try await Task.sleep(for: .seconds(1))
    #expect(!DynamicToolbox.shared.dynamicTools.keys.contains(tool))
}

@Test @MainActor
func staleDiscoveryDoesNotRegisterAfterDisable() async throws {
    let manager = MCPManager.shared
    let tool = "stale_tool_\(UUID().uuidString.prefix(8))"
    let script = try makeTestMCPServer(delay: "2", tool: tool)
    let server = MCPServerConfig(name: "stale-\(UUID().uuidString.prefix(6))",
                                command: "/usr/bin/python3",
                                arguments: [script.path, "2", tool])
    manager.addServer(server)
    defer { manager.removeServer(id: server.id) }

    DynamicToolbox.shared.reloadMCPTools()
    try await Task.sleep(for: .milliseconds(300))
    manager.setEnabled(false, id: server.id)
    DynamicToolbox.shared.reloadMCPTools()
    try await Task.sleep(for: .seconds(3))
    #expect(!DynamicToolbox.shared.dynamicTools.keys.contains(tool))
}
