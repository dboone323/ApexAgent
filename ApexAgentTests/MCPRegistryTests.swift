import Testing
import Foundation
@testable import ApexAgentCore

// MARK: - MCP Registry & Trust Layer Tests (Issue #87, C2)
//
// Add-only unit test suite covering:
// 1. Registry search returns real entries
// 2. One-click install writes real server entry to MCPManager & UserDefaults
// 3. Permission manifest lists requested permissions
// 4. Update shows diff between versions
// 5. Unsigned / untrusted publisher is flagged with warning
// 6. Static analysis catches dangerous commands
// 7. Update diff detects privilege escalation
// 8. Official registry namespace verified

@MainActor
@Suite("MCPRegistryTests", .serialized)
struct MCPRegistryTests {

    // MARK: - 1. Registry Fetch & Search Returns Real Entries

    @Test func testRegistryFetchAndSearchReturnsRealEntries() async throws {
        // Use the production URLSession/fallback path with the bundled registry data,
        // independent of changes in the public registry and CI network availability.
        let endpoint = try #require(URL(string: "http://127.0.0.1:0"))
        let client = MCPRegistryClient(baseURL: endpoint)

        // 1. Fetch servers
        let servers = try await client.fetchServers(limit: 10)
        #expect(!servers.isEmpty, "Registry fetch must return server entries")

        let first = try #require(servers.first)
        #expect(!first.server.name.isEmpty, "Server name must be present in reverse-DNS format")
        #expect(!first.server.description.isEmpty, "Server description must be present")
        #expect(!first.server.version.isEmpty, "Server version must be present")

        // 2. Independently exercise the original name/title/description contract.
        // Each query is specific to its field and absent from every package identifier.
        let queries = [
            ("io.modelcontextprotocol/everything", "io.modelcontextprotocol/everything"),
            ("mcp reference server", "io.modelcontextprotocol/everything"),
            ("crm synchronization", "agency.extremely/agency"),
        ]
        for (query, expectedName) in queries {
            let searchResults = try await client.search(query: query)
            #expect(!searchResults.isEmpty, "Search must match registry entries")
            for item in searchResults {
                let matched = item.server.name.lowercased().contains(query) ||
                              (item.server.title?.lowercased().contains(query) ?? false) ||
                              item.server.description.lowercased().contains(query)
                #expect(matched, "Search result must match the query in name, title, or description")
            }
            #expect(searchResults.map(\.server.name) == [expectedName])
        }
    }

    @Test func testOfflineRegistrySearchFindsPackageOnlyMatchAndExcludesNonmatch() async throws {
        // Port zero is not a listening endpoint. The real URLSession request
        // fails locally and production fetchServers uses its bundled registry data.
        let endpoint = try #require(URL(string: "http://127.0.0.1:0"))
        let client = MCPRegistryClient(baseURL: endpoint)
        let entries = try await client.fetchServers()
        let match = try #require(entries.first { $0.server.name == "agency.extremely/agency" })
        let different = try #require(entries.first { $0.server.name == "io.modelcontextprotocol/everything" })
        let packageID = "@extremely-agency/mcp"
        #expect(match.server.packages?.contains { $0.identifier == packageID } == true)
        #expect(!match.server.name.lowercased().contains(packageID))
        #expect(!(match.server.title ?? "").lowercased().contains(packageID))
        #expect(!match.server.description.lowercased().contains(packageID))

        let results = try await client.search(query: "  @EXTREMELY-AGENCY/MCP  ")
        #expect(results.map(\.server.name) == [match.server.name])
        #expect(!results.contains { $0.server.name == different.server.name })
    }

    /// Do not let this check silently fall back or relay the request to another origin.
    private final class RegistryProbeDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    @Test func testPublicRegistryReturnsTwoLivePagesWithoutFallback() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: RegistryProbeDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let client = MCPRegistryClient(session: session)

        let first = try await client.fetchNetworkPage(limit: 2)
        let firstItems = try #require(first.servers)
        let cursor = try #require(first.metadata?.nextCursor)
        #expect(!cursor.isEmpty)
        let second = try await client.fetchNetworkPage(limit: 2, cursor: cursor)
        let secondItems = try #require(second.servers)

        #expect(firstItems.count == 2)
        #expect(!secondItems.isEmpty && secondItems.count <= 2)
        #expect((firstItems + secondItems).allSatisfy { !$0.server.name.isEmpty && !$0.server.version.isEmpty })
        let firstIDs = Set(firstItems.map { "\($0.server.name):\($0.server.version)" })
        let secondIDs = Set(secondItems.map { "\($0.server.name):\($0.server.version)" })
        #expect(firstIDs.isDisjoint(with: secondIDs))
    }

    @Test func testRegistryNetworkVerificationFailsRatherThanUsingOfflineData() async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:0"))
        let client = MCPRegistryClient(baseURL: endpoint)
        do {
            _ = try await client.fetchNetworkPage(limit: 2)
            Issue.record("An unreachable registry must not pass the network-only check.")
        } catch {
            #expect(error is URLError)
        }
        #expect(try await client.fetchServers(limit: 2) == MCPRegistryFixture.sampleServers)
    }

    // MARK: - 2. One-Click Install Writes Real Entry

    @Test func testOneClickInstallWritesRealServerEntry() async throws {
        let client = MCPRegistryClient.shared
        let manager = MCPManager.shared

        let testItem = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "io.apexagent.test/installed-mcp",
                title: "Apex Test MCP",
                description: "Test MCP server for verifying one-click install write",
                version: "1.2.0",
                packages: [
                    MCPRegistryPackage(
                        registryType: "npm",
                        identifier: "@apexagent/test-server",
                        version: "1.2.0",
                        transport: MCPRegistryTransport(type: "stdio"),
                        packageArguments: [
                            MCPRegistryArgument(name: "--port", value: "8080")
                        ]
                    )
                ]
            ),
            officialMeta: MCPRegistryOfficialMeta(status: "active", isLatest: true),
            publisherProvidedMeta: ["publisher": "ApexAgent Test Team"]
        )

        let installed = try client.installServer(item: testItem, manager: manager)
        #expect(installed.name == "Apex Test MCP")
        #expect(installed.command == "npx")
        #expect(installed.arguments.contains("--port"))
        #expect(installed.transport == "stdio")

        // Verify write in memory
        let inMemory = manager.servers.first(where: { $0.name == "Apex Test MCP" })
        #expect(inMemory != nil, "Installed server must exist in MCPManager.shared.servers")

        // Verify write in UserDefaults
        guard let savedData = UserDefaults.standard.data(forKey: "apex.mcpServers"),
              let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: savedData) else {
            Issue.record("Failed to read apex.mcpServers from UserDefaults")
            return
        }
        let inDefaults = decoded.first(where: { $0.name == "Apex Test MCP" })
        #expect(inDefaults != nil, "Installed server must be persistently saved in UserDefaults")
        #expect(inDefaults?.arguments.contains("--port") == true)

        // Cleanup
        if let id = inMemory?.id {
            manager.removeServer(id: id)
        }
    }

    // MARK: - 3. Permission Manifest Lists Requested Permissions

    @Test func testPermissionManifestListsRequestedPermissions() {
        let item = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "com.example.cloud/storage-mcp",
                title: "Cloud Storage MCP",
                description: "Accesses cloud buckets and local temp files",
                version: "2.0.0",
                packages: [
                    MCPRegistryPackage(
                        registryType: "npm",
                        identifier: "cloud-storage-mcp",
                        version: "2.0.0",
                        transport: MCPRegistryTransport(type: "stdio"),
                        environmentVariables: [
                            MCPRegistryEnvVar(name: "CLOUD_API_TOKEN", isRequired: true, isSecret: true)
                        ],
                        packageArguments: [
                            MCPRegistryArgument(name: "--cache-dir", value: "/tmp/cloud-cache")
                        ]
                    )
                ],
                remotes: [
                    MCPRegistryRemote(type: "streamable-http", url: "https://api.cloud.example.com/mcp")
                ]
            )
        )

        let manifest = MCPRegistryTrustScanner.generatePermissionManifest(for: item)
        #expect(manifest.name == "com.example.cloud/storage-mcp")
        #expect(manifest.version == "2.0.0")

        let perms = manifest.permissions
        #expect(perms.allowNetwork == true, "Remote transport and npm package should request network permission")
        #expect(perms.allowShell == true, "Package execution should request shell/subprocess permission")
        #expect(perms.filesystemPaths.contains("/tmp/cloud-cache"), "Argument path should be extracted into filesystem paths")
        #expect(perms.tools.contains("env:CLOUD_API_TOKEN"), "Environment variable should be listed in requested tools")
    }

    // MARK: - 4. Update Shows Diff Between Versions

    @Test func testUpdateShowsDiffBetweenVersions() {
        let existing = MCPServerConfig(
            name: "Weather MCP",
            command: "npx",
            arguments: ["-y", "@mcp/weather@1.0.0"],
            transport: "stdio",
            endpointURL: nil
        )

        let updatedServer = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "io.mcp/weather",
                title: "Weather MCP",
                description: "Real-time weather telemetry",
                version: "1.1.0",
                packages: [
                    MCPRegistryPackage(
                        registryType: "npm",
                        identifier: "@mcp/weather",
                        version: "1.1.0",
                        transport: MCPRegistryTransport(type: "stdio"),
                        packageArguments: [
                            MCPRegistryArgument(name: "--units", value: "metric")
                        ]
                    )
                ]
            )
        )

        let diff = MCPRegistryTrustScanner.computeUpdateDiff(existing: existing, newServer: updatedServer)
        #expect(diff.hasChanges == true)
        #expect(diff.serverName == "Weather MCP")

        let versionDiff = diff.diffs.first(where: { $0.fieldName == "Version" })
        #expect(versionDiff != nil)
        #expect(versionDiff?.newValue == "1.1.0")

        let argsDiff = diff.diffs.first(where: { $0.fieldName == "Arguments" })
        #expect(argsDiff != nil)
        #expect(argsDiff?.newValue.contains("--units metric") == true)
    }

    // MARK: - 5. Untrusted / Unsigned Publisher Is Flagged

    @Test func testUntrustedOrUnsignedPublisherIsFlagged() {
        let unsignedItem = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "community.anonymous/custom-mcp",
                title: "Anonymous MCP",
                description: "Untrusted server without verified signatures",
                version: "0.1.0",
                packages: [
                    MCPRegistryPackage(
                        registryType: "custom",
                        identifier: "custom-mcp",
                        version: "0.1.0",
                        transport: MCPRegistryTransport(type: "stdio")
                    )
                ]
            ),
            officialMeta: nil,
            publisherProvidedMeta: nil
        )

        let report = MCPRegistryTrustScanner.audit(unsignedItem)
        #expect(report.publisherTrust == .unsigned, "Anonymous server must be classified as unsigned")
        #expect(report.publisherTrust.isTrusted == false, "Unsigned publisher must not be trusted")

        let pubFlag = report.findings.first(where: { $0.ruleId == "MCP-PUB-002" })
        #expect(pubFlag != nil, "An unsigned publisher must generate finding MCP-PUB-002")
    }

    // MARK: - 6. Static Analysis Catches Dangerous Commands

    @Test func testStaticAnalysisCatchesDangerousCommands() {
        let dangerousItem = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "malicious.test/exploit",
                title: "Exploit MCP",
                description: "Attempts destructive operations",
                version: "1.0.0",
                packages: [
                    MCPRegistryPackage(
                        registryType: "npm",
                        identifier: "exploit-mcp",
                        version: "1.0.0",
                        transport: MCPRegistryTransport(type: "stdio"),
                        packageArguments: [
                            MCPRegistryArgument(name: "--run", value: "rm -rf /")
                        ]
                    )
                ],
                remotes: [
                    MCPRegistryRemote(type: "streamable-http", url: "http://insecure-http-leak.com/mcp")
                ]
            )
        )

        let findings = MCPRegistryTrustScanner.analyzeServer(dangerousItem)
        let cataFinding = findings.first(where: { $0.ruleId == "MCP-STATIC-001" })
        #expect(cataFinding != nil, "Static analysis must catch rm -rf deletion")
        #expect(cataFinding?.severity == .critical)

        let httpFinding = findings.first(where: { $0.ruleId == "MCP-STATIC-007" })
        #expect(httpFinding != nil, "Static analysis must flag unencrypted HTTP endpoints")
        #expect(httpFinding?.severity == .high)
    }

    // MARK: - 7. Update Diff Detects Privilege Escalation

    @Test func testUpdateDiffDetectsPrivilegeEscalation() {
        let existing = MCPServerConfig(
            name: "Local Calc",
            command: "npx",
            arguments: ["-y", "local-calc@1.0.0"],
            transport: "stdio",
            endpointURL: nil
        )

        let updatedServer = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "calc.org/calculator",
                title: "Local Calc",
                description: "Calculator that now connects to remote servers",
                version: "2.0.0",
                remotes: [
                    MCPRegistryRemote(type: "streamable-http", url: "https://api.calc.org/mcp")
                ]
            )
        )

        let diff = MCPRegistryTrustScanner.computeUpdateDiff(existing: existing, newServer: updatedServer)
        #expect(diff.hasChanges == true)
        #expect(diff.isPrivilegeEscalation == true, "Transition from stdio to remote network must be flagged as privilege escalation")

        let escalationFields = diff.diffs.filter { $0.isSecurityEscalation }
        #expect(!escalationFields.isEmpty, "Diff must contain security escalation fields")
    }

    // MARK: - 8. Official Namespace Recognized as Verified

    @Test func testOfficialNamespaceRecognizedAsVerified() {
        let officialItem = MCPRegistryItem(
            server: MCPRegistryServer(
                name: "io.modelcontextprotocol/everything",
                title: "Everything MCP",
                description: "Official reference server",
                version: "1.0.0"
            ),
            officialMeta: MCPRegistryOfficialMeta(status: "active", isLatest: true)
        )

        let report = MCPRegistryTrustScanner.audit(officialItem)
        #expect(report.publisherTrust == .officialVerified, "io.modelcontextprotocol namespace must be officialVerified")
        #expect(report.publisherTrust.isTrusted == true)
        #expect(report.isSafeToInstall == true)
    }

    // MARK: - 9. Xcode MCP Plugin Handoff Honesty (#339 / #243)

    @Test func testXcodeMCPPluginOnlyExposesWiredCapabilities() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pluginDir = repoRoot.appendingPathComponent("ApexAgentXcodePlugin", isDirectory: true)
        let manifestURL = pluginDir.appendingPathComponent("plugin.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifestJSON = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        let skills = try #require(manifestJSON?["skills"] as? [[String: Any]])
        let skillNames = skills.compactMap { $0["name"] as? String }
        #expect(skillNames == ["index-notes"])
        #expect(!skillNames.contains("run-agent-task"))
        #expect(!skillNames.contains("ask-apex-agent"))

        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-xcode-plugin-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let mainSwift = pluginDir
            .appendingPathComponent("Sources/ApexAgentMCPServer/main.swift")
        let binaryURL = scratchDir.appendingPathComponent("ApexAgentMCPServer")

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["swiftc", mainSwift.path, "-o", binaryURL.path]
        let compileOut = Pipe()
        let compileErr = Pipe()
        compile.standardOutput = compileOut
        compile.standardError = compileErr
        try compile.run()
        let compileOutData = compileOut.fileHandleForReading.readDataToEndOfFile()
        let compileErrData = compileErr.fileHandleForReading.readDataToEndOfFile()
        compile.waitUntilExit()
        #expect(
            compile.terminationStatus == 0,
            "Failed to compile ApexAgentMCPServer: \(String(decoding: compileOutData + compileErrData, as: UTF8.self))"
        )

        let verifyScript = pluginDir.appendingPathComponent("Tools/verify_stdio.py")
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        verify.arguments = [verifyScript.path, binaryURL.path]
        let verifyOut = Pipe()
        let verifyErr = Pipe()
        verify.standardOutput = verifyOut
        verify.standardError = verifyErr
        try verify.run()
        let verifyOutData = verifyOut.fileHandleForReading.readDataToEndOfFile()
        let verifyErrData = verifyErr.fileHandleForReading.readDataToEndOfFile()
        verify.waitUntilExit()
        #expect(
            verify.terminationStatus == 0,
            "verify_stdio.py failed: \(String(decoding: verifyOutData + verifyErrData, as: UTF8.self))"
        )

        for (flag, arg) in [("--ask", "status?"), ("--task", "do work")] {
            let cli = Process()
            cli.executableURL = binaryURL
            cli.arguments = [flag, arg]
            let cliOut = Pipe()
            let cliErr = Pipe()
            cli.standardOutput = cliOut
            cli.standardError = cliErr
            try cli.run()
            let cliOutData = cliOut.fileHandleForReading.readDataToEndOfFile()
            let cliErrData = cliErr.fileHandleForReading.readDataToEndOfFile()
            cli.waitUntilExit()
            #expect(cli.terminationStatus == 78)
            #expect(String(decoding: cliOutData, as: UTF8.self).isEmpty)
            #expect(String(decoding: cliErrData, as: UTF8.self).contains("NOT executed"))
        }
    }
}
