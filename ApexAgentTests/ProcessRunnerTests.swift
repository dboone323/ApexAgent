import Testing
import Foundation
@testable import ApexAgentCore

@Suite("ProcessRunner tests")
struct ProcessRunnerTests {

    @Test func runProcessSafelyHandlesLargeOutputWithoutDeadlock() async {
        let script = "print('A' * 200000)"
        let res = await ProcessRunner.runProcessSafely(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", script],
            timeoutSeconds: 15
        )
        #expect(res.exitCode == 0)
        #expect(res.stdout.count >= 200000)
        #expect(res.stderr.isEmpty)
    }

    @Test func runProcessSafelyPropagatesExitCodeAndStderrOnFailure() async {
        let res = await ProcessRunner.runProcessSafely(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", "/nonexistent-path-for-apex-test", "status"],
            timeoutSeconds: 10
        )
        #expect(res.exitCode != 0)
        #expect(res.stdout.isEmpty)
        #expect(!res.stderr.isEmpty)
    }

    @Test func runProcessSafelyKillsSIGTERMIgnoringChild() async {
        let start = Date()
        let res = await ProcessRunner.runProcessSafely(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap \"\" TERM; sleep 120"],
            timeoutSeconds: 2
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 20)
        #expect(res.exitCode != 0)
    }

    @Test func runProcessSafelyReturnsWhenGrandchildHoldsPipes() async {
        let start = Date()
        let res = await ProcessRunner.runProcessSafely(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "(sleep 120 &) ; echo done"],
            timeoutSeconds: 2
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 20)
        #expect(res.stdout.contains("done"))
    }
}

private struct HookFixture {
    let dir: URL
    let configURL: URL
    let runner: LifecycleHookRunner

    @discardableResult
    func writeScript(_ name: String, contents: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func save(_ config: LifecycleHookConfig) throws {
        try config.save(to: configURL)
    }
}

private func makeFixture(hooks: [LifecycleHook]) throws -> HookFixture {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lifecycle-hook-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let configURL = dir.appendingPathComponent("hooks.json")
    return HookFixture(dir: dir, configURL: configURL, runner: LifecycleHookRunner(configURL: configURL))
}

@Test
func afterToolScriptReceivesOnlyEventAndToolName() async throws {
    let fixture = try makeFixture(hooks: [])
    let marker = fixture.dir.appendingPathComponent("marker.txt")
    let script = try fixture.writeScript("hook.sh", contents: """
    #!/bin/sh
    printf '%s|%s\\n' "$1" "$2" > "\(marker.path)"
    """)

    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterTool, scriptPath: script.path, timeoutSeconds: 2, failurePolicy: .warn)
    ]))

    let outcome = await fixture.runner.fire(event: .afterTool, toolName: "shell_exec")
    #expect(!outcome.isFailure)
    #expect(try String(contentsOf: marker, encoding: .utf8) == "after_tool|shell_exec\n")
}

@Test
func afterFileEditScriptReceivesOnlyEventAndToolName() async throws {
    let fixture = try makeFixture(hooks: [])
    let marker = fixture.dir.appendingPathComponent("marker.txt")
    let script = try fixture.writeScript("hook.sh", contents: """
    #!/bin/sh
    printf '%s|%s\\n' "$1" "$2" > "\(marker.path)"
    """)

    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterFileEdit, scriptPath: script.path, timeoutSeconds: 2, failurePolicy: .warn)
    ]))

    let outcome = await fixture.runner.fire(event: .afterFileEdit, toolName: "patch_file")
    #expect(!outcome.isFailure)
    #expect(try String(contentsOf: marker, encoding: .utf8) == "after_file_edit|patch_file\n")
}

@Test
func timeoutIsReportedEvenWhenFailurePolicyIsWarn() async throws {
    let fixture = try makeFixture(hooks: [])
    let script = try fixture.writeScript("slow.sh", contents: """
    #!/bin/sh
    sleep 5
    """)

    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterTool, scriptPath: script.path, timeoutSeconds: 0.2, failurePolicy: .warn)
    ]))

    let outcome = await fixture.runner.fire(event: .afterTool, toolName: "shell_exec")
    #expect(outcome.isFailure)
    #expect(outcome.failurePolicy == .warn)
}

@Test
func nonZeroExitHonoursFailRunPolicy() async throws {
    let fixture = try makeFixture(hooks: [])
    let script = try fixture.writeScript("fail.sh", contents: """
    #!/bin/sh
    exit 7
    """)

    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterTool, scriptPath: script.path, timeoutSeconds: 2, failurePolicy: .failRun)
    ]))

    let outcome = await fixture.runner.fire(event: .afterTool, toolName: "shell_exec")
    #expect(outcome.isFailure)
    #expect(outcome.failurePolicy == .failRun)
}

@Test
func disabledHookIsNotInvoked() async throws {
    let fixture = try makeFixture(hooks: [])
    let marker = fixture.dir.appendingPathComponent("marker.txt")
    let script = try fixture.writeScript("hook.sh", contents: """
    #!/bin/sh
    printf '%s|%s\\n' "$1" "$2" > "\(marker.path)"
    """)

    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterTool, scriptPath: script.path, timeoutSeconds: 2, failurePolicy: .warn, enabled: false)
    ]))

    let outcome = await fixture.runner.fire(event: .afterTool, toolName: "shell_exec")
    #expect(!outcome.isFailure)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test
func missingScriptIsAFailure() async throws {
    let fixture = try makeFixture(hooks: [])
    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterTool, scriptPath: fixture.dir.appendingPathComponent("missing.sh").path, timeoutSeconds: 1, failurePolicy: .warn)
    ]))

    let outcome = await fixture.runner.fire(event: .afterTool, toolName: "shell_exec")
    #expect(outcome.isFailure)
}

@Test
@MainActor
func writeFileFiresAfterFileEditHookWithToolName() async throws {
    let fixture = try makeFixture(hooks: [])
    let marker = fixture.dir.appendingPathComponent("marker.txt")
    let script = try fixture.writeScript("hook.sh", contents: """
    #!/bin/sh
    printf '%s|%s\\n' "$1" "$2" > "\(marker.path)"
    """)
    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterFileEdit, scriptPath: script.path, timeoutSeconds: 2, failurePolicy: .warn)
    ]))

    let orch = AgentOrchestrator()
    let tool = FileWriteTool(orchestrator: orch)
    let path = fixture.dir.appendingPathComponent("out.txt").path
    try await LifecycleHookRunnerOverride.$runner.withValue(fixture.runner) {
        let result = try await tool.call(arguments: .init(path: path, content: "hello", append: nil))
        #expect(result.hasPrefix("✅"))
        #expect(try String(contentsOf: marker, encoding: .utf8) == "after_file_edit|write_file\n")
    }
}

@Test
func docsLifecycleHookExampleHasValidUUIDAndDecodes() throws {
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let docs = try String(contentsOf: repoRoot.appendingPathComponent("docs/local-lifecycle-hooks.md"), encoding: .utf8)
    let uuidString = "8F3A1C2E-4B5D-4E6F-8A9B-0C1D2E3F4A5B"
    #expect(docs.contains("\"id\": \"\(uuidString)\""))
    let uuid = try #require(UUID(uuidString: uuidString))
    let json = #"{"version":1,"hooks":[{"id":"\#(uuid.uuidString)","event":"after_file_edit","scriptPath":"/bin/true","timeoutSeconds":1,"failurePolicy":"warn","enabled":true}]}"#
    let config = try JSONDecoder().decode(LifecycleHookConfig.self, from: Data(json.utf8))
    #expect(config.hooks.first?.id == uuid)
}

@Test @MainActor
func afterToolHookFiresWhenBodyThrows() async throws {
    let fixture = try makeFixture(hooks: [])
    let marker = fixture.dir.appendingPathComponent("marker.txt")
    let script = try fixture.writeScript("hook.sh", contents: """
    #!/bin/sh
    printf '%s|%s\\n' "$1" "$2" > "\(marker.path)"
    """)
    try fixture.save(LifecycleHookConfig(hooks: [
        LifecycleHook(event: .afterTool, scriptPath: script.path, timeoutSeconds: 2, failurePolicy: .warn)
    ]))

    let tool = FileWriteTool(orchestrator: AgentOrchestrator())
    let result = try await LifecycleHookRunnerOverride.$runner.withValue(fixture.runner) {
        try await tool.call(arguments: .init(path: fixture.dir.path, content: "x", append: true))
    }

    #expect(result.hasPrefix("ERROR:"))
    #expect(try String(contentsOf: marker, encoding: .utf8) == "after_tool|write_file\n")
}

@Suite("Gitleaks adapter (#329)")
struct GitleaksAdapterTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitleaks-adapter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func detectsSecretInWorkingTree() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("token = \"a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9T0u1V2\"\n".utf8)
            .write(to: dir.appendingPathComponent("app.json"))

        let adapter = GitleaksAdapter(timeoutSeconds: 60)
        let result = await adapter.scan(source: dir)
        guard case .findings(let findings) = result else {
            Issue.record("expected findings, got \(result)")
            return
        }
        #expect(!findings.isEmpty)
        #expect(findings.contains { $0.file.hasSuffix("app.json") && !$0.ruleID.isEmpty })
    }

    @Test func reportsCleanWhenNoSecrets() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("hello, this is a benign file\n".utf8)
            .write(to: dir.appendingPathComponent("readme.txt"))

        let adapter = GitleaksAdapter(timeoutSeconds: 60)
        let result = await adapter.scan(source: dir)
        let isClean: Bool
        if case .clean = result { isClean = true } else { isClean = false }
        #expect(isClean)
    }

    @Test func reportsIncompleteRatherThanCleanOnTimeout() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("slow-gitleaks")
        try! "#!/bin/sh\nsleep 5\n".write(to: script, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let adapter = GitleaksAdapter(executableURL: script, timeoutSeconds: 1)
        let result = await adapter.scan(source: dir)
        guard case .incomplete = result else {
            Issue.record("expected incomplete on timeout, got \(result)")
            return
        }
    }

    private func makeFakeGitleaks(_ body: String) throws -> URL {
        let dir = try makeTempDirectory()
        let script = dir.appendingPathComponent("fake-gitleaks")
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test func reportsIncompleteOnUnrecognizedReportShape() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try makeFakeGitleaks("""
        #!/bin/sh
        for last; do :; done
        printf '{"bogus":true}' > "$last"
        exit 0
        """)

        let adapter = GitleaksAdapter(executableURL: script, timeoutSeconds: 30)
        let result = await adapter.scan(source: dir)
        guard case .incomplete = result else {
            Issue.record("expected incomplete for unrecognized shape, got \(result)")
            return
        }
    }

    @Test func coversRevisionDetectPath() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let argsLog = dir.appendingPathComponent("args.log")
        let script = try makeFakeGitleaks("""
        #!/bin/sh
        printf '%s\\n' "$@" > "\(argsLog.path)"
        for last; do :; done
        printf '[]' > "$last"
        exit 0
        """)

        let adapter = GitleaksAdapter(executableURL: script, timeoutSeconds: 30)
        let result = await adapter.scan(source: dir, revision: "HEAD~1")
        let isClean: Bool
        if case .clean = result { isClean = true } else { isClean = false }
        #expect(isClean)

        let args = try String(contentsOf: argsLog, encoding: .utf8)
        #expect(args.contains("detect"))
        #expect(args.contains("--log-opts"))
        #expect(args.contains("HEAD~1"))
    }
}
