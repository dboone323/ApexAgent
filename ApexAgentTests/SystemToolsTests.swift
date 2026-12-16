import Testing
import Foundation
@testable import ApexAgentCore

@Suite("SystemToolsTests")
@MainActor
struct SystemToolsTests {

    @Test("AppleShortcutsTool list action executes or handles system shortcut environment cleanly")
    func testShortcutsToolList() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = AppleShortcutsTool(orchestrator: orchestrator)
        
        let args = AppleShortcutsTool.Arguments(action: "list", shortcutName: nil, input: nil)
        let result = try await tool.call(arguments: args)
        
        // Output should either be a list of shortcuts or an informational message if none are installed
        #expect(!result.isEmpty)
    }

    @Test func testShortcutsToolRejectsUnknownActionAndBlankRunName() async throws {
        let tool = AppleShortcutsTool(orchestrator: AgentOrchestrator())

        let unsupported = try await tool.call(arguments: .init(action: "about", shortcutName: nil, input: nil))
        #expect(unsupported == "ERROR: Unknown Shortcuts action. Use 'list' or 'run'.")

        let missing = try await tool.call(arguments: .init(action: "run", shortcutName: "  ", input: nil))
        #expect(missing == "ERROR: shortcutName is required for 'run' action.")
    }

    @Test func typedShortcutsInventoryDistinguishesEmptyFromFailedSystemRequests() throws {
        let filled = try AppleShortcutInventory.decode(exitCode: 0, stdout: "Example Shortcut\r\n\nCoffee Notes\n")
        #expect(filled.count == 2)
        #expect(filled.names == ["Example Shortcut", "Coffee Notes"])
        #expect(try AppleShortcutInventory.decode(exitCode: 0, stdout: "\n  \n").count == 0)
        #expect(throws: AppleShortcutInventory.InventoryError.unavailable) {
            try AppleShortcutInventory.decode(exitCode: 1, stdout: "Untrusted partial output")
        }
        #expect(throws: AppleShortcutInventory.InventoryError.invalidOutput) {
            try AppleShortcutInventory.decode(exitCode: 0, stdout: "Invalid\0name")
        }
        #expect(throws: AppleShortcutInventory.InventoryError.invalidOutput) {
            try AppleShortcutInventory.decode(exitCode: 0, stdout: String(repeating: "A", count: 256_001))
        }
    }

    @Test func shortcutProcessRejectsNonzeroExitDespiteOutput() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        await #expect(throws: AppleShortcutsTool.RunError.failed(7)) {
            try await AppleShortcutsTool.runCommand(
                executableURL: shell, arguments: ["-c", "printf 'looks successful'; printf 'private diagnostic' >&2; exit 7"]
            )
        }
    }

    @Test func shortcutProcessReturnsOnlyLegitimateStdout() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        let value = try await AppleShortcutsTool.runCommand(
            executableURL: shell, arguments: ["-c", "printf '  receipt\\n'; printf 'private diagnostic' >&2"]
        )
        #expect(value == "receipt")
        let empty = try await AppleShortcutsTool.runCommand(executableURL: shell, arguments: ["-c", "exit 0"])
        #expect(empty == "(No output)")
    }

    @Test func shortcutProcessReportsTimeoutEvenIfTerminationReturnsZero() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        await #expect(throws: AppleShortcutsTool.RunError.timedOut) {
            try await AppleShortcutsTool.runCommand(
                executableURL: shell,
                arguments: ["-c", "trap 'exit 0' TERM; printf 'partial success'; while :; do :; done"],
                timeoutSeconds: 0.25
            )
        }
    }

    @Test func shortcutTextInputUsesPrivateFileAndCleansUpAfterExit() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }

        let executable = root.appendingPathComponent("fixture")
        let script = """
        #!/bin/sh
        test "$1" = run || exit 91
        if test "$2" = 'No input'; then
          test "$#" = 2 || exit 92
          printf 'no input'
          exit
        fi
        test "$#" = 4 && test "$3" = --input-path || exit 93
        test "$(/usr/bin/stat -f %Lp "$4")" = 600 || exit 94
        test "$(/usr/bin/stat -f %Lp "${4%/*}")" = 700 || exit 95
        case "$2" in
          'Name with spaces') /bin/cat "$4" ;;
          Failure) test ! -s "$4" || exit 97; exit 7 ;;
          Timeout) trap 'exit 0' TERM; while :; do :; done ;;
          *) exit 96 ;;
        esac
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let input = "synthetic text; $literal\n雪"
        let result = try await AppleShortcutsTool.runShortcut(
            name: "Name with spaces", input: input, executableURL: executable, temporaryRoot: root
        )
        #expect(result == input)
        #expect(try manager.contentsOfDirectory(atPath: root.path) == ["fixture"])

        let noInput = try await AppleShortcutsTool.runShortcut(
            name: "No input", input: nil, executableURL: executable, temporaryRoot: root
        )
        #expect(noInput == "no input")

        await #expect(throws: AppleShortcutsTool.RunError.failed(7)) {
            try await AppleShortcutsTool.runShortcut(
                name: "Failure", input: "", executableURL: executable, temporaryRoot: root
            )
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path) == ["fixture"])

        await #expect(throws: AppleShortcutsTool.RunError.timedOut) {
            try await AppleShortcutsTool.runShortcut(
                name: "Timeout", input: input, executableURL: executable, temporaryRoot: root, timeoutSeconds: 0.5
            )
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path) == ["fixture"])

        await #expect(throws: AppleShortcutsTool.RunError.failed(-1)) {
            try await AppleShortcutsTool.runShortcut(
                name: "Missing", input: input, executableURL: root.appendingPathComponent("missing"), temporaryRoot: root
            )
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path) == ["fixture"])
    }

    @Test func shortcutRepeatIdentityDistinguishesRedactedInputs() throws {
        let detector = RepeatDetector()
        let inputs = (0..<5).map { "private fixture input \($0)" }
        let calls = inputs.map { AppleShortcutsTool.callMetadata(action: "run", shortcutName: "Fixture", input: $0) }
        #expect(Set(calls.map(\.diagnostics)).count == 1)
        for (input, call) in zip(inputs, calls) {
            #expect(!call.diagnostics.contains(input))
            #expect(!call.repeatArguments.contains(input))
            let key = try #require(RepeatCallKey.make(tool: "run_shortcut", arguments: call.repeatArguments))
            #expect(detector.record(thread: "fixture", key: key).count == 1)
        }
        let repeatCall = AppleShortcutsTool.callMetadata(action: "run", shortcutName: "Fixture", input: inputs[0])
        let key = try #require(RepeatCallKey.make(tool: "run_shortcut", arguments: repeatCall.repeatArguments))
        for count in 2...5 {
            #expect(detector.record(thread: "fixture", key: key).count == count)
        }
        let noInput = AppleShortcutsTool.callMetadata(action: "run", shortcutName: "Fixture", input: nil)
        let emptyInput = AppleShortcutsTool.callMetadata(action: "run", shortcutName: "Fixture", input: "")
        #expect(noInput.repeatArguments != emptyInput.repeatArguments)
    }

    @Test("OSLogQueryTool retrieves process log entries")
    func testOSLogQueryTool() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = OSLogQueryTool(orchestrator: orchestrator)
        
        let args = OSLogQueryTool.Arguments(
            subsystem: nil,
            category: nil,
            level: nil,
            lastSeconds: 60,
            searchText: nil,
            limit: 10
        )
        let result = try await tool.call(arguments: args)
        #expect(!result.isEmpty)
        
        let errorLevelArgs = OSLogQueryTool.Arguments(
            subsystem: nil,
            category: nil,
            level: "error",
            lastSeconds: 60,
            searchText: nil,
            limit: 5
        )
        let errorResult = try await tool.call(arguments: errorLevelArgs)
        #expect(!errorResult.isEmpty)
    }

    @Test("WatchPathsTool start, check, and stop lifecycle")
    func testWatchPathsToolLifecycle() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = WatchPathsTool(orchestrator: orchestrator)
        
        let tempDir = NSTemporaryDirectory() + "apex_watch_test_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        
        // 1. Start watching
        let startArgs = WatchPathsTool.Arguments(action: "start", path: tempDir, watchId: nil)
        let startResult = try await tool.call(arguments: startArgs)
        #expect(startResult.contains("Started watching") || startResult.contains("watch_"))
        
        // Extract watch ID
        var watchId: String?
        if let range = startResult.range(of: #"watch_[a-zA-Z0-9]+"#, options: .regularExpression) {
            watchId = String(startResult[range])
        }
        
        // 2. Check watcher
        if let wid = watchId {
            let checkArgs = WatchPathsTool.Arguments(action: "check", path: nil, watchId: wid)
            let checkResult = try await tool.call(arguments: checkArgs)
            #expect(!checkResult.isEmpty)
            
            // 3. Stop watcher
            let stopArgs = WatchPathsTool.Arguments(action: "stop", path: nil, watchId: wid)
            let stopResult = try await tool.call(arguments: stopArgs)
            #expect(stopResult.contains("Stopped watching") || stopResult.contains("success"))
        }
    }

    @Test("NetworkDiagnosticsTool status and DNS resolution")
    func testNetworkDiagnosticsTool() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = NetworkDiagnosticsTool(orchestrator: orchestrator)
        
        // 1. Status
        let statusArgs = NetworkDiagnosticsTool.Arguments(action: "status", host: nil, port: nil, timeoutSeconds: 5)
        let statusResult = try await tool.call(arguments: statusArgs)
        #expect(statusResult.contains("Network Status") || statusResult.contains("Interface") || statusResult.contains("Status"))
        
        // 2. DNS
        let dnsArgs = NetworkDiagnosticsTool.Arguments(action: "dns", host: "localhost", port: nil, timeoutSeconds: 5)
        let dnsResult = try await tool.call(arguments: dnsArgs)
        #expect(dnsResult.contains("127.0.0.1") || dnsResult.contains("::1") || dnsResult.contains("Resolved"))
    }

    @Test("SimctlTool list action parses or executes xcrun cleanly")
    func testSimctlToolList() async throws {
        let orchestrator = AgentOrchestrator()
        let tool = SimctlTool(orchestrator: orchestrator)
        
        let listArgs = SimctlTool.Arguments(
            action: "list",
            deviceId: nil,
            appPath: nil,
            bundleId: nil,
            url: nil,
            savePath: nil
        )
        let result = try await tool.call(arguments: listArgs)
        #expect(!result.isEmpty)
    }

    @Test("AppleScriptTool returns error message on timeout rather than hanging")
    func testAppleScriptToolTimeout() async throws {
        let orchestrator = AgentOrchestrator()
        orchestrator.permissions = AppPermissions()
        let tool = AppleScriptTool(orchestrator: orchestrator, timeoutNanoseconds: 50_000_000)
        let args = AppleScriptTool.Arguments(script: "delay 2")
        let result = try await tool.call(arguments: args)
        #expect(result == "ERROR: AppleScript execution timed out after 30 seconds.")
    }

    @Test("AppleScriptTool executes valid benign script cleanly")
    func testAppleScriptToolExecution() async throws {
        let orchestrator = AgentOrchestrator()
        orchestrator.permissions = AppPermissions()
        let tool = AppleScriptTool(orchestrator: orchestrator)
        let args = AppleScriptTool.Arguments(script: "return \"apex_applescript_ok\"")
        let result = try await tool.call(arguments: args)
        #expect(result == "apex_applescript_ok")
    }
}
