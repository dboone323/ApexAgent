import Foundation
import Testing
@testable import ApexAgentMCPServer

@Suite("Xcode MCP Server Honesty")
struct MCPServerHonestyTests {
    private static func serverExecutableURL() throws -> URL {
        // In SwiftPM `swift test`, the test bundle sits in the same build
        // products directory as the `ApexAgentMCPServer` executable.
        let bundleURL = Bundle(for: BundleToken.self).bundleURL
        let buildDir = bundleURL.deletingLastPathComponent()
        let direct = buildDir.appendingPathComponent("ApexAgentMCPServer")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        let parent = buildDir.deletingLastPathComponent().appendingPathComponent("ApexAgentMCPServer")
        if FileManager.default.isExecutableFile(atPath: parent.path) {
            return parent
        }
        throw TestError.missingExecutable(direct.path)
    }

    private enum TestError: Error {
        case missingExecutable(String)
        case invalidJSONResponse(String)
    }

    private final class BundleToken {}

    @Test("MCPRegistry only advertises wired Spotlight tool")
    func registryOnlyAdvertisesWiredTools() {
        let names = MCPRegistry.tools.map(\.name)
        #expect(names == ["search_spotlight"])
        #expect(!names.contains("run_agent_task"))
        #expect(!names.contains("ask_apex_agent"))
    }

    @Test("Stdio server rejects unwired handoff tools and does not claim execution")
    func stdioRejectsUnwiredHandoffTools() throws {
        let executable = try Self.serverExecutableURL()
        let requests: [[String: Any]] = [
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [String: Any](),
                    "clientInfo": ["name": "swift-test", "version": "1.0"]
                ]
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            [
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": ["name": "run_agent_task", "arguments": ["task": "Fix bug"]]
            ],
            [
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": ["name": "ask_apex_agent", "arguments": ["question": "Status?"]]
            ]
        ]

        let inputLines = try requests.map { obj -> String in
            let data = try JSONSerialization.data(withJSONObject: obj)
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n") + "\n"

        let process = Process()
        process.executableURL = executable
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        stdinPipe.fileHandleForWriting.write(Data(inputLines.utf8))
        try stdinPipe.fileHandleForWriting.close()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let rawOutput = String(decoding: outData, as: UTF8.self)
        let responseLines = rawOutput.split(whereSeparator: \.isNewline).map(String.init)
        try #require(responseLines.count == 4)

        let responses = try responseLines.map { line -> [String: Any] in
            guard let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                throw TestError.invalidJSONResponse(line)
            }
            return json
        }

        let catalogResult = try #require(responses[1]["result"] as? [String: Any])
        let tools = try #require(catalogResult["tools"] as? [[String: Any]])
        #expect(tools.compactMap { $0["name"] as? String } == ["search_spotlight"])

        for (response, toolName) in [(responses[2], "run_agent_task"), (responses[3], "ask_apex_agent")] {
            #expect(response["result"] == nil)
            let error = try #require(response["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32602)
            let message = try #require(error["message"] as? String)
            #expect(message.contains(toolName))
        }
    }

    @Test("CLI --ask and --task flags exit non-zero without claiming execution")
    func cliHandoffFlagsReportNotImplemented() throws {
        let executable = try Self.serverExecutableURL()
        for (flag, arg) in [("--ask", "status?"), ("--task", "do work")] {
            let process = Process()
            process.executableURL = executable
            process.arguments = [flag, arg]
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            try process.run()
            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            #expect(process.terminationStatus == 78)
            #expect(String(decoding: outData, as: UTF8.self).isEmpty)
            let stderr = String(decoding: errData, as: UTF8.self)
            #expect(stderr.contains("is not implemented"))
            #expect(stderr.contains("NOT executed"))
        }
    }
}
