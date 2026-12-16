import Foundation
import Testing
@testable import ApexAgentCore

@Suite("Batch 32 — Diff-Scoped Swift Syntax, Format & Lint Gate Tests", .serialized)
struct SwiftSyntaxLintGateTests {

    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test("Detects git merge conflict markers, duplicate imports, and tab indentation")
    func detectsConflictMarkersDuplicateImportsAndTabIndentation() {
        let markerStart = String(repeating: "<", count: 7) + " HEAD"
        let markerMid = String(repeating: "=", count: 7)
        let markerEnd = String(repeating: ">", count: 7) + " feature"
        let tabIndented = "\tlet x = 1"

        let source = """
        import Foundation
        import Foundation
        struct Sample {
        \(markerStart)
        \(tabIndented)
        \(markerMid)
            let x = 2
        \(markerEnd)
        }
        """

        let issues = SwiftSyntaxLintGate.analyzeSwiftSource(source, filePath: "ApexAgent/Broken.swift")
        let kinds = issues.map(\.kind)
        #expect(kinds.contains(.duplicateImport))
        #expect(kinds.contains(.tabIndentation))
        #expect(issues.filter { $0.kind == .mergeConflictMarker }.count == 3)
    }

    @Test("Balanced delimiter analyzer catches unclosed or mismatched braces while ignoring strings and comments")
    func balancedDelimiterAnalyzerRespectsStringsAndComments() {
        let validComplexSource = """
        import Foundation
        // Comment with unmatched { ( [
        /* Block comment with } ] ) */
        struct Valid {
            let text = "unbalanced { in string \\"still in string {\\""
            let multi = \"\"\"
            multiline with { [ (
            \"\"\"
            func compute() -> [Int] {
                return [1, 2, 3]
            }
        }
        """
        let cleanIssues = SwiftSyntaxLintGate.analyzeSwiftSource(validComplexSource, filePath: "ApexAgent/Valid.swift")
        #expect(cleanIssues.isEmpty)

        let unclosedSource = """
        struct Unclosed {
            func test() {
                let a = [1, 2, 3]
        }
        """
        let unclosedIssues = SwiftSyntaxLintGate.analyzeSwiftSource(unclosedSource, filePath: "ApexAgent/Unclosed.swift")
        #expect(unclosedIssues.count == 1)
        #expect(unclosedIssues.first?.kind == .unbalancedDelimiter)

        let mismatchedSource = """
        struct Mismatched {
            let arr = [1, 2, 3)
        }
        """
        let mismatchedIssues = SwiftSyntaxLintGate.analyzeSwiftSource(mismatchedSource, filePath: "ApexAgent/Mismatched.swift")
        #expect(mismatchedIssues.count == 1)
        #expect(mismatchedIssues.first?.kind == .unbalancedDelimiter)
    }

    @Test("Live changed Swift files and configuration files pass diff-scoped lint gate")
    func liveChangedSwiftFilesPassGate() {
        let root = repoRootURL()
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".swift-format").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".swiftlint.yml").path))

        let changed = SwiftSyntaxLintGate.changedSwiftFiles(in: root, baseRef: "origin/main")
        let filesToAudit = changed.isEmpty ? [root.appendingPathComponent("ApexAgent/Models/SwiftSyntaxLintGate.swift")] : changed
        let report = SwiftSyntaxLintGate.auditFiles(filesToAudit, relativeTo: root)
        #expect(report.passed, "Diff-scoped syntax/lint issues: \(report.formatSummary())")
        #expect(report.issues.isEmpty)
        #expect(report.formatSummary().hasPrefix("PASS:"))
    }

    // MARK: - Zero-warning gate (#338)

    private func runZeroWarningGateScript(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let script = repoRootURL().appendingPathComponent("Tools/scripts/zero-warning-gate.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path] + arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, out + "\n" + err)
    }

    private func runZeroWarningGate(logText: String, exclusionsText: String) throws -> (status: Int32, output: String) {
        let root = repoRootURL()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zero-warning-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("gate.log")
        let exclusionsURL = dir.appendingPathComponent("exclusions.tsv")
        try logText.write(to: logURL, atomically: true, encoding: .utf8)
        try exclusionsText.write(to: exclusionsURL, atomically: true, encoding: .utf8)

        return try runZeroWarningGateScript(["--log", logURL.path, "--exclusions", exclusionsURL.path])
    }

    @Test("Zero-warning gate passes a clean log and rejects a new warning with no exclusion")
    func zeroWarningGatePassesCleanAndRejectsNewWarning() throws {
        let root = repoRootURL()
        let realExclusions = try String(contentsOf: root.appendingPathComponent("Tools/zero-warning-exclusions.tsv"), encoding: .utf8)

        let clean = """
        Build target ApexAgent
        CompileSwift normal arm64 /repo/ApexAgent/Foo.swift
        Build complete!
        """
        let cleanResult = try runZeroWarningGate(logText: clean, exclusionsText: realExclusions)
        #expect(cleanResult.status == 0, "clean log was rejected")
        #expect(cleanResult.output.contains("RESULT: PASS"))

        let newWarning = """
        /repo/ApexAgent/Foo.swift:42:9: warning: unconditionally forced unwrap 'value' [force_unwrap]
        """
        let newResult = try runZeroWarningGate(logText: newWarning, exclusionsText: realExclusions)
        let rejectedNewWarning = newResult.output.contains("UNEXCLUDED COMPILER DIAGNOSTIC")
            && newResult.output.contains("force_unwrap")
        #expect(newResult.status != 0, "a new warning was not rejected")
        #expect(rejectedNewWarning, "the new warning was not reported as unexcluded")
    }

    @Test("Zero-warning gate rejects an exclusion with an empty written reason")
    func zeroWarningGateRejectsEmptyReason() throws {
        let exclusions = """
        pattern|scope|reason|ref|required
        (unused variable)|build||#338|1
        """
        let log = "/repo/ApexAgent/Foo.swift:1:1: warning: unused variable 'x' [-Wunused-variable]\n"
        let result = try runZeroWarningGate(logText: log, exclusionsText: exclusions)
        let reportedEmptyReason = result.output.contains("EMPTY REASON")
        #expect(result.status != 0)
        #expect(reportedEmptyReason, "the gate did not report an empty reason")
    }

    @Test("Zero-warning gate rejects a required exclusion that no longer matches")
    func zeroWarningGateRejectsStaleRequiredExclusion() throws {
        let exclusions = """
        pattern|scope|reason|ref|required
        (never appears)|build|Reason.|#338|1
        """
        let log = "Build complete!\n"
        let result = try runZeroWarningGate(logText: log, exclusionsText: exclusions)
        let reportedStaleExclusion = result.output.contains("STALE REQUIRED EXCLUSION")
        #expect(result.status != 0)
        #expect(reportedStaleExclusion, "the gate did not report a stale required exclusion")
    }

    @Test("Zero-warning gate rejects a source-anchored warning that mentions the LinkD service")
    func zeroWarningGateRejectsSourceAnchoredServiceWarning() throws {
        let root = repoRootURL()
        let realExclusions = try String(contentsOf: root.appendingPathComponent("Tools/zero-warning-exclusions.tsv"), encoding: .utf8)
        let log = "/repo/ApexAgent/Foo.swift:1:1: warning: 'com.apple.linkd.autoShortcut' is deprecated\n"
        let result = try runZeroWarningGate(logText: log, exclusionsText: realExclusions)
        let rejectedServiceWarning = result.output.contains("UNEXCLUDED COMPILER DIAGNOSTIC")
            && result.output.contains("com.apple.linkd.autoShortcut")
        #expect(result.status != 0, "a source-anchored service warning was not rejected")
        #expect(rejectedServiceWarning, "the service warning was not reported as an unexcluded compiler diagnostic")
    }

    @Test("Zero-warning gate preserves regex backslashes in required-exclusion matching")
    func zeroWarningGatePreservesEscapedRequiredPattern() throws {
        let exclusions = """
        pattern|scope|reason|ref|required
        Foo\\.bar|build|Reason.|#338|1
        """
        let log = "/repo/ApexAgent/Foo.swift:1:1: warning: use Foo.bar instead [-Wunused-variable]\n"
        let result = try runZeroWarningGate(logText: log, exclusionsText: exclusions)
        let acceptedEscapedRequired = !result.output.contains("STALE REQUIRED EXCLUSION")
        #expect(result.status == 0, "a valid escaped required exclusion was rejected")
        #expect(acceptedEscapedRequired, "the gate falsely reported a stale required exclusion")
    }

    @Test("Zero-warning gate rejects a compiler error even when a build exclusion matches")
    func zeroWarningGateRejectsCompilerErrorDespiteBuildExclusion() throws {
        let exclusions = """
        pattern|scope|reason|ref|required
        Foo\\.bar|build|Reason.|#338|0
        """
        let log = "/repo/ApexAgent/Foo.swift:1:1: error: use Foo.bar instead [-Werror]\n"
        let result = try runZeroWarningGate(logText: log, exclusionsText: exclusions)
        let rejectedError = result.output.contains("UNEXCLUDED COMPILER ERROR")
            && result.output.contains("Foo.bar")
        #expect(result.status != 0, "a compiler error matching a build exclusion was not rejected")
        #expect(rejectedError, "the compiler error was not reported as an unexcluded compiler error")
    }

    @Test("Zero-warning gate rejects missing option values with exit 2 and usage")
    func zeroWarningGateRejectsMissingOptionValues() throws {
        let missingLog = try runZeroWarningGateScript(["--log"])
        #expect(missingLog.status == 2, "trailing --log did not exit 2")
        #expect(missingLog.output.contains("usage"), "missing --log did not print usage")

        let missingExclusions = try runZeroWarningGateScript(["--exclusions"])
        #expect(missingExclusions.status == 2, "trailing --exclusions did not exit 2")
        #expect(missingExclusions.output.contains("usage"), "missing --exclusions did not print usage")
    }

    @Test("Zero-warning gate classifies [PROBE] runtime stdout lines as runtime noise rather than compiler errors")
    func zeroWarningGateTreatsProbeStdoutAsRuntimeNoise() throws {
        let root = repoRootURL()
        let realExclusions = try String(contentsOf: root.appendingPathComponent("Tools/zero-warning-exclusions.tsv"), encoding: .utf8)

        let probeLog = """
        Build complete!
        [PROBE] Ollama probe failed with error: Error Domain=OllamaAgentEngine Code=404 "Ollama returned HTTP 404" UserInfo={NSLocalizedDescription=Ollama returned HTTP 404}; skipping probe.
        [PROBE] Ollama stream warning: retrying after transient timeout.
        """
        let probeResult = try runZeroWarningGate(logText: probeLog, exclusionsText: realExclusions)
        #expect(probeResult.status == 0, "[PROBE] runtime lines were falsely rejected: \(probeResult.output)")
        #expect(probeResult.output.contains("RESULT: PASS"))
        #expect(probeResult.output.contains("out-of-scope runtime log lines: 2"))
        #expect(!probeResult.output.contains("UNEXCLUDED COMPILER ERROR"))
    }

    @Test("Zero-warning gate still rejects source-anchored compiler diagnostics that mention [PROBE]")
    func zeroWarningGateRejectsCompilerDiagnosticMentioningProbe() throws {
        let root = repoRootURL()
        let realExclusions = try String(contentsOf: root.appendingPathComponent("Tools/zero-warning-exclusions.tsv"), encoding: .utf8)

        let compilerError = "/repo/ApexAgentTests/ChatProbeTests.swift:147:19: error: [PROBE] unexpected failure\n"
        let errorResult = try runZeroWarningGate(logText: compilerError, exclusionsText: realExclusions)
        #expect(errorResult.status != 0, "source-anchored compiler error mentioning [PROBE] was not rejected")
        #expect(errorResult.output.contains("UNEXCLUDED COMPILER ERROR"))

        let compilerWarning = "/repo/ApexAgentTests/ChatProbeTests.swift:147:19: warning: [PROBE] unused result\n"
        let warningResult = try runZeroWarningGate(logText: compilerWarning, exclusionsText: realExclusions)
        #expect(warningResult.status != 0, "source-anchored compiler warning mentioning [PROBE] was not rejected")
        #expect(warningResult.output.contains("UNEXCLUDED COMPILER DIAGNOSTIC"))
    }
}
