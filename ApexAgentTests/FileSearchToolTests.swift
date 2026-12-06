import Testing
import Foundation
import SwiftData
import SharedKit
@testable import ApexAgentCore

@MainActor
@Suite("FileSearchToolTests") final class FileSearchToolTests {
    
    @Test func testFileSearchSuccess() async throws {
        let orchestrator = AgentOrchestrator()
        let schema = Schema([Conversation.self, Message.self, AgentMemory.self, AppPermissions.self, ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self, ReviewSession.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        orchestrator.modelContext = ModelContext(container)
        
        let tool = FileSearchTool(orchestrator: orchestrator)
        
        let fm = FileManager.default
        let resolvedTempPath = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        let tempDir = URL(fileURLWithPath: resolvedTempPath).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }
        
        // Write mock files with target search terms
        let mockFile1 = tempDir.appendingPathComponent("target1.txt")
        try "TargetKeyPhraseOne is here".write(to: mockFile1, atomically: true, encoding: .utf8)
        let mockFile2 = tempDir.appendingPathComponent("target2.txt")
        try "Standard context message".write(to: mockFile2, atomically: true, encoding: .utf8)
        
        let args = FileSearchTool.Arguments(
            query: "TargetKeyPhraseOne",
            directory: tempDir.path,
            filePattern: "*.txt"
        )
        
        let result = try await tool.call(arguments: args)
        print("DEBUG RESULT: '\(result)'")
        #expect(result.contains("target1.txt"))
        #expect(result.contains("TargetKeyPhraseOne"))
        #expect(!(result.contains("target2.txt")))
    }
    @Test(.timeLimit(.minutes(1)))
    func testConcurrentHostSearchDrainsLargeRealOutput() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let line = "fixture-marker " + String(repeating: "x", count: 200) + "\n"
        try String(repeating: line, count: 1_024).write(
            to: root.appendingPathComponent("fixture.txt"), atomically: true, encoding: .utf8
        )
        let jobs = 4
        let arguments = FileSearchTool.Arguments(query: "fixture-marker", directory: nil, filePattern: "*.txt", maxResults: 1)
        let responses = await withTaskGroup(of: String.self, returning: [String].self) { group in
            for _ in 0..<jobs {
                group.addTask {
                    await FileSearchTool.searchHost(arguments: arguments, allowedDirectory: root.path)
                }
            }
            var result: [String] = []
            for await response in group { result.append(response) }
            return result
        }

        #expect(responses.count == jobs)
        for response in responses {
            #expect(response.contains("(1024 matches)"))
            #expect(response.contains("fixture.txt"))
            #expect(response.contains("Showing 1 of 1024 matches"))
        }
    }

}
