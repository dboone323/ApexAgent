import Testing
import Foundation
import SwiftData
@testable import ApexAgentCore

/// Small, deterministic workspace for the proactive-auditor tests.
///
/// The auditor's default path is the process working directory (the whole
/// checkout), which can exceed the 60s execution allowance under load. These
/// tests inject a tiny fixture root instead so they stay deterministic.
enum AuditorFixture {
    static let root: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("auditor-fixture-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: dir.appendingPathComponent("Tests"), withIntermediateDirectories: true)

        let source = """
        import Foundation

        struct SampleProcessor {
            func process(_ input: String) -> String {
                // TODO: retry transient failures before returning.
                // FIXME: reject empty input instead of returning it unchanged.
                input
            }
        }
        """
        try! source.write(to: dir.appendingPathComponent("Sources/SampleProcessor.swift"), atomically: true, encoding: .utf8)

        let untested = """
        import Foundation

        enum UntestedHelper {
            static func normalize(_ value: String) -> String {
                value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        """
        try! untested.write(to: dir.appendingPathComponent("Sources/UntestedHelper.swift"), atomically: true, encoding: .utf8)

        let test = """
        import XCTest

        final class SampleProcessorTests: XCTestCase {
            func testPassesThrough() {
                XCTAssertEqual(SampleProcessor().process("hello"), "hello")
            }
        }
        """
        try! test.write(to: dir.appendingPathComponent("Tests/SampleProcessorTests.swift"), atomically: true, encoding: .utf8)

        return dir
    }()
}

@MainActor
@Suite("WorkspaceProactiveAuditorTests") final class WorkspaceProactiveAuditorTests {
    
    @Test func testAuditorInitializationAndWorkspacePath() async throws {
        // Pin the fixture root; the default path is the process CWD (whole checkout).
        let auditor = WorkspaceProactiveAuditor(workspacePath: AuditorFixture.root.path)
        let report = await auditor.performAudit()
        #expect(report.contains("Workspace Proactive Audit Report"))
    }
    
    @Test func testAuditorDetectsTodosAndTestGaps() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }
        
        // Write mock swift file with TODO and FIXME
        let sourceFile = tempDir.appendingPathComponent("MockProcessor.swift")
        let content = """
        // Optimized calculations
        // Handled integer overflow on index
        class MockProcessor {}
        """
        try content.write(to: sourceFile, atomically: true, encoding: .utf8)
        
        let auditor = WorkspaceProactiveAuditor(workspacePath: tempDir.path)
        let report = await auditor.performAudit()
        
        #expect(report.contains("MockProcessor.swift"))
        #expect(report.contains("`MockProcessor.swift` needs unit tests"))
    }
}
