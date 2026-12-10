import CryptoKit
import Foundation
import Testing
@testable import ApexAgentCore

@Suite("Batch 33 — Unified ApexAgent CLI Subcommand Router & Doctor Tests", .serialized)
struct ApexCLIRouterTests {
    @Test func localMCPExposesOnlyPublicMetadataOverActualStdioFrames() throws {
        let invocation = try ApexCLIRouter.parse(arguments: ["ApexAgent", "--mcp-stdio"])
        #expect(invocation.command == .localMCPServer)
        #expect(throws: ApexCLIError.self) {
            try ApexCLIRouter.parse(arguments: ["ApexAgent", "--mcp-stdio", "--daemon"])
        }

        let input = Pipe()
        let output = Pipe()
        let request = """
        {"jsonrpc":"2.0","id":1,"method":"resources/list"}
        {"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
        {"jsonrpc":"2.0","id":3,"method":"resources/list"}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":"list","method":"resources/list","params":{"_meta":{}}}
        {"jsonrpc":"2.0","id":5,"method":"resources/read","params":{"uri":"apexagent://public/capabilities"}}
        {"jsonrpc":"2.0","id":6,"method":"resources/read","params":{"uri":"file:///not-a-resource"}}
        {"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"nonexistent"}}
        {"jsonrpc":"2.0","id":true,"method":"ping"}
        invalid-json
        """ + "\n"
        try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
        try input.fileHandleForWriting.close()
        try LocalMCPStdioServer.serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        let raw = output.fileHandleForReading.readDataToEndOfFile()
        let frames = try raw.split(separator: 10).map { bytes in
            try #require(JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
        }
        try #require(frames.count == 9)
        #expect(frames.allSatisfy { $0["jsonrpc"] as? String == "2.0" })
        let errorCodes = frames.compactMap { ($0["error"] as? [String: Any])?["code"] as? Int }
        #expect(errorCodes == [-32000, -32000, -32002, -32601, -32600, -32700])
        let initResult = try #require(frames[1]["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == "2024-11-05")
        let capabilities = try #require(initResult["capabilities"] as? [String: Any])
        #expect(Set(capabilities.keys) == ["resources"])
        #expect(frames[3]["id"] as? String == "list")
        let list = try #require(frames[3]["result"] as? [String: Any])
        let resources = try #require(list["resources"] as? [[String: Any]])
        #expect(resources.count == 1 && resources.first?["uri"] as? String == LocalMCPStdioServer.uri)
        let read = try #require(frames[4]["result"] as? [String: Any])
        let contents = try #require(read["contents"] as? [[String: Any]])
        let text = try #require(contents.first?["text"] as? String)
        let card = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(card.keys) == ["privateWorkspaceAccess", "protocol", "readOnly", "resource", "server", "tools", "transport"])
        #expect(card["readOnly"] as? Bool == true)
        #expect(card["privateWorkspaceAccess"] as? Bool == false)
        #expect(!String(decoding: raw, as: UTF8.self).contains("file:///"))
    }


    @Test func signedPublicAgentCardExportsAndVerifiesWithAnIndependentTrustedKey() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let wire = try exportPublicCard(input: signer.rawRepresentation)
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--export-signed-agent-card"]).command == .exportSignedPublicAgentCard)
        #expect(throws: ApexCLIError.self) {
            try ApexCLIRouter.parse(arguments: ["ApexAgent", "--export-signed-agent-card", "--mcp-stdio"])
        }
        let trustedKey = try Curve25519.Signing.PublicKey(rawRepresentation: signer.publicKey.rawRepresentation)
        let card = try SignedPublicAgentCard.verifiedPayload(from: wire, trustedKey: trustedKey)
        let payload = try #require(JSONSerialization.jsonObject(with: card) as? [String: Any])
        #expect(Set(payload.keys) == ["privateWorkspaceAccess", "protocol", "readOnly", "resource", "server", "tools", "transport"])
        #expect(payload["privateWorkspaceAccess"] as? Bool == false)
        #expect(payload["tools"] as? Bool == false)
        #expect(!String(decoding: wire, as: UTF8.self).contains(signer.rawRepresentation.base64EncodedString()))
        let other = Curve25519.Signing.PrivateKey()
        #expect(throws: SignedPublicAgentCard.Failure.invalidSignature) {
            try SignedPublicAgentCard.verifiedPayload(from: wire, trustedKey: other.publicKey)
        }
    }

    @Test func signedPublicAgentCardRejectsAlteredBytesAndImproperInput() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let wire = try exportPublicCard(input: signer.rawRepresentation)
        let envelope = try JSONDecoder().decode(SignedPublicAgentCard.Envelope.self, from: wire)
        let altered = try JSONEncoder().encode(SignedPublicAgentCard.Envelope(
            formatVersion: envelope.formatVersion, payload: envelope.payload + Data([32]), signature: envelope.signature
        ))
        #expect(throws: SignedPublicAgentCard.Failure.invalidSignature) {
            try SignedPublicAgentCard.verifiedPayload(from: altered, trustedKey: signer.publicKey)
        }
        #expect(throws: SignedPublicAgentCard.Failure.malformedEnvelope) {
            try SignedPublicAgentCard.verifiedPayload(from: Data(repeating: 0, count: 4097), trustedKey: signer.publicKey)
        }
        for count in [0, 31, 33] {
            #expect(throws: SignedPublicAgentCard.Failure.invalidKeyInput) {
                try exportPublicCard(input: Data(repeating: 0, count: count))
            }
        }
    }

    private func exportPublicCard(input bytes: Data) throws -> Data {
        let input = Pipe()
        let output = Pipe()
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        try SignedPublicAgentCard.export(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        return output.fileHandleForReading.readDataToEndOfFile()
    }

    @Test("Full CLI argument parsing matrix resolves commands, global flags, and structured errors")
    func cliArgumentParsingMatrix() throws {
        // Default GUI launch (including macOS launch arguments)
        let gui = try ApexCLIRouter.parse(arguments: ["/path/to/ApexAgent", "-NSDocumentRevisionsDebugMode", "YES"])
        #expect(gui.command == .launchGUI)
        #expect(gui.providerOverride == nil)
        #expect(!gui.jsonOutput)

        // Help & Version
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--help"]).command == .help)
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "-v"]).command == .version)

        // Doctor with global flags
        let doctor = try ApexCLIRouter.parse(arguments: ["ApexAgent", "--provider", "gemini", "--model", "gemini-2.5-pro", "--json", "doctor"])
        #expect(doctor.command == .doctor(jsonOutput: true))
        #expect(doctor.providerOverride == "gemini")
        #expect(doctor.modelOverride == "gemini-2.5-pro")
        #expect(doctor.jsonOutput)

        // Routines & Skills subcommands
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "routines", "list"]).command == .routinesList(jsonOutput: false))
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "routines", "run", "Morning", "Triage"]).command == .routinesRun(name: "Morning Triage", jsonOutput: false))
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--json", "skills", "validate"]).command == .skillsValidate(jsonOutput: true))
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "diagnostics"]).command == .diagnostics(jsonOutput: false))

        // Traces subcommand
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "traces"]).command == .traces(limit: 50, jsonOutput: false))
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--json", "traces", "--limit", "100"]).command == .traces(limit: 100, jsonOutput: true))

        // Policy subcommand
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "policy"]).command == .policy(jsonOutput: false))
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--json", "policy"]).command == .policy(jsonOutput: true))

        // Daemon, Space CLI, and Headless Prompt
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--daemon"]).command == .daemon)
        #expect(try ApexCLIRouter.parse(arguments: ["ApexAgent", "--space-cli", "list"]).command == .spaceCLI(subcommandArgs: ["list"]))
        let prompt = try ApexCLIRouter.parse(arguments: ["ApexAgent", "--cli", "--allow-tools", "Summarize", "repo"])
        #expect(prompt.command == .prompt(text: "Summarize repo", allowTools: true))

        // Error cases
        #expect(throws: ApexCLIError.emptyPrompt) {
            _ = try ApexCLIRouter.parse(arguments: ["ApexAgent", "--cli", "--allow-tools"])
        }
        #expect(throws: ApexCLIError.missingOptionValue(flag: "--provider")) {
            _ = try ApexCLIRouter.parse(arguments: ["ApexAgent", "--provider"])
        }
        #expect(throws: ApexCLIError.missingSubcommandArgument(subcommand: "routines run", expected: "<routine-name>")) {
            _ = try ApexCLIRouter.parse(arguments: ["ApexAgent", "routines", "run"])
        }
        #expect(throws: ApexCLIError.unknownSubcommand("nonexistent")) {
            _ = try ApexCLIRouter.parse(arguments: ["ApexAgent", "nonexistent"])
        }
    }

    @Test("Space link renders an existing URL route without app initialization")
    @MainActor
    func generateSpaceLink() throws {
        let id = try #require(UUID(uuidString: "8a4132da-c628-4135-b5f6-17cb89a95e2b"))
        let expected = "apexagent://space/\(id.uuidString)"

        for alias in ["space", "--space", "--space-cli"] {
            let invocation = try ApexCLIRouter.parse(arguments: ["ApexAgent", alias, "link", id.uuidString.lowercased()])
            #expect(invocation.command == .spaceLink(id: id, jsonOutput: false))
            let result = try #require(ApexCLIRouter.renderImmediateSubcommand(invocation.command))
            #expect(result.exitCode == 0)
            #expect(result.output == expected)
            let url = try #require(URL(string: result.output))
            #expect(try DeepLinkRouter.parse(url).get() == .space(id: id))
        }

        let jsonInvocation = try ApexCLIRouter.parse(arguments: ["ApexAgent", "space", "link", id.uuidString, "--json"])
        let result = try #require(ApexCLIRouter.renderImmediateSubcommand(jsonInvocation.command))
        #expect(result.exitCode == 0)
        let payload = try JSONDecoder().decode([String: String].self, from: Data(result.output.utf8))
        #expect(payload == ["spaceId": id.uuidString, "url": expected])
    }

    @Test("Space link rejects missing, noncanonical, or extra arguments before handing off to Space CLI")
    func rejectInvalidSpaceLink() {
        let id = "8A4132DA-C628-4135-B5F6-17CB89A95E2B"
        for args in [[], ["My Space"], [id + "/"], [id + "?x=y"], [id, "post"]] {
            #expect(throws: ApexCLIError.invalidSpaceLinkArguments) {
                try ApexCLIRouter.parse(arguments: ["ApexAgent", "space", "link"] + args)
            }
        }
    }

    @Test("ApexCLIRouter.runDoctor executes all 12 real subsystem checks and formats text and JSON reports")
    func doctorRunsSubsystemChecksAndFormatsOutput() throws {
        let report = ApexCLIRouter.runDoctor()
        #expect(report.version == ApexCLIRouter.appVersion)
        #expect(report.checks.count == 12)
        #expect(report.checks.map(\.id) == [
            "privacy_manifest",
            "persistence_store",
            "metric_diagnostics",
            "ticker_scheduler",
            "app_logger",
            "dependency_lock",
            "bundle_integrity",
            "privacy_manifest_drift",
            "test_plan_integrity",
            "trace_mesh_integrity",
            "tool_sandbox",
            "autonomous_hardening_matrix"
        ])
        #expect(report.overallPassed)

        let textOutput = report.formatText()
        #expect(textOutput.contains("ApexAgent Doctor"))
        #expect(textOutput.contains("[PASS] App Privacy Manifest"))
        #expect(textOutput.contains("12/12 checks passed — HEALTHY"))

        let jsonString = report.formatJSON()
        let decoded = try JSONDecoder().decode(DoctorReport.self, from: Data(jsonString.utf8))
        #expect(decoded == report)
    }

    @Test("renderImmediateSubcommand renders help, version, doctor, diagnostics, skills, routines, and traces")
    @MainActor
    func renderImmediateSubcommands() throws {
        RoutineManager.shared.reset()
        let help = try #require(ApexCLIRouter.renderImmediateSubcommand(.help))
        #expect(help.exitCode == 0)
        #expect(help.output.contains("SUBCOMMANDS:"))

        let version = try #require(ApexCLIRouter.renderImmediateSubcommand(.version))
        #expect(version.exitCode == 0)
        #expect(version.output == "ApexAgent \(ApexCLIRouter.appVersion)")

        let diagJSON = try #require(ApexCLIRouter.renderImmediateSubcommand(.diagnostics(jsonOutput: true)))
        #expect(diagJSON.exitCode == 0)
        let parsedDiag = try #require(try JSONSerialization.jsonObject(with: Data(diagJSON.output.utf8)) as? [String: Any])
        #expect(parsedDiag["version"] as? String == ApexCLIRouter.appVersion)

        let skillsVal = try #require(ApexCLIRouter.renderImmediateSubcommand(.skillsValidate(jsonOutput: false)))
        #expect(skillsVal.exitCode == 0)
        #expect(skillsVal.output.contains("Validated"))

        let routinesOut = try #require(ApexCLIRouter.renderImmediateSubcommand(.routinesList(jsonOutput: true)))
        #expect(routinesOut.exitCode == 0)
        #expect(routinesOut.output.hasPrefix("["))

        let tracesMD = try #require(ApexCLIRouter.renderImmediateSubcommand(.traces(limit: 10, jsonOutput: false)))
        #expect(tracesMD.exitCode == 0)
        #expect(tracesMD.output.contains("Distributed Trace & OTel Export"))

        let tracesJSON = try #require(ApexCLIRouter.renderImmediateSubcommand(.traces(limit: 10, jsonOutput: true)))
        #expect(tracesJSON.exitCode == 0)
        #expect(tracesJSON.output.contains("resourceSpans"))

        let policyMD = try #require(ApexCLIRouter.renderImmediateSubcommand(.policy(jsonOutput: false)))
        #expect(policyMD.exitCode == 0)
        #expect(policyMD.output.contains("Security & Sandboxing Policy Audit"))

        let policyJSON = try #require(ApexCLIRouter.renderImmediateSubcommand(.policy(jsonOutput: true)))
        #expect(policyJSON.exitCode == 0)
        #expect(policyJSON.output.contains("toolSandbox"))
    }
}
