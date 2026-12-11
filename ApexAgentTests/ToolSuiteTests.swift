import Testing
import Foundation
import SwiftUI
import SwiftData
@testable import ApexAgentCore
import SharedModels

@MainActor
@Suite("ToolSuiteTests") struct ToolSuiteTests {
    let orchestrator: AgentOrchestrator
    let container: ModelContainer
    
    init() async throws {
        
        orchestrator = AgentOrchestrator()
        let schema = Schema([Conversation.self, Message.self, AgentMemory.self, AppPermissions.self, ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self, ReviewSession.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: config)
        orchestrator.modelContext = ModelContext(container)
        
        let perms = AppPermissions()
        perms.musicFolderAllowed = true
        perms.desktopFolderAllowed = true
        perms.documentsFolderAllowed = true
        perms.downloadsFolderAllowed = true
        orchestrator.modelContext?.insert(perms)
        orchestrator.permissions = perms

        
        orchestrator.confirmationGateway = { _, _, _ in
            return true
        }
    }
    
    
    
    @MainActor
    @Test func testShellTool() async throws {
        let shellTool = ShellTool(orchestrator: orchestrator)
        let conv = Conversation(title: "Shell Test")
        orchestrator.currentConversation = conv
        orchestrator.modelContext?.insert(conv)
        
        let echoResult = try await shellTool.call(arguments: ShellTool.Arguments(command: "echo 'Apex Shell Output'"))
        #expect(echoResult.contains("Apex Shell Output"))
    }
    
    // testAppleScriptTool → moved to ApexAgentIntelligenceTests/SystemIntegrationTests.swift
    
    @MainActor
    @Test func testFileSearchAndFileSystemTools() async throws {
        let writeTool = FileWriteTool(orchestrator: orchestrator)
        let searchTool = FileSearchTool(orchestrator: orchestrator)
        let readTool = FileReadTool(orchestrator: orchestrator)
        
        let tempDir = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: tempDir)
        }
        
        let testFilePath = tempDir + "/test_file.txt"
        let testContent = "Searching for a specific needle in the haystack."
        
        _ = try await writeTool.call(arguments: FileWriteTool.Arguments(path: testFilePath, content: testContent))
        
        let searchResult = try await searchTool.call(arguments: FileSearchTool.Arguments(query: "needle", directory: tempDir))
        #expect(searchResult.contains("test_file.txt"))
        
        let readResult = try await readTool.call(arguments: FileReadTool.Arguments(path: testFilePath))
        #expect(readResult.contains("Searching for a specific needle"))
    }
    
    @MainActor
    @Test func actualFileReadEmitsPairedLocalMetadataWithoutContents() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let body = "A plain local file for the lifecycle test."
        try Data(body.utf8).write(to: url)
        let bus = TraceBus()
        let tool = FileReadTool(orchestrator: orchestrator)
        let result = try await ToolLifecycleObservationScope.$traceBus.withValue(bus) {
            try await tool.call(arguments: FileReadTool.Arguments(path: url.path))
        }
        #expect(result.contains(body))
        let events = bus.recentEvents()
        #expect(events.map(\.operation) == ["before_execution", "after_execution"])
        let start = try #require(events.first)
        let finish = try #require(events.last)
        #expect(start.detail == "read_file")
        #expect(finish.detail == start.detail)
        let callId = try #require(start.metadata?["callId"])
        #expect(finish.metadata?["callId"] == callId)
        #expect(finish.metadata?["outcome"] == "succeeded")
        let encoded = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        #expect(!encoded.contains(body))
        #expect(!encoded.contains(url.lastPathComponent))
    }

    @MainActor
    @Test func completionHookReceivesOnlyMatchingRealToolExecutions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("fixture.txt")
        let content = "Local synthetic hook content"
        try Data(content.utf8).write(to: url)
        let hook = ToolCompletionReceiptHook()
        let tool = FileReadTool(orchestrator: orchestrator)
        try await ToolLifecycleObservationScope.$receiptHook.withValue(hook) {
            let result = try await tool.call(arguments: .init(path: url.path))
            #expect(result.contains(content))
            #expect(hook.snapshot == .init(rule: .off, count: 0, last: nil))

            hook.select(.failures)
            _ = try await tool.call(arguments: .init(path: url.path))
            #expect(hook.snapshot == .init(rule: .failures, count: 0, last: nil))
            let missing = try await tool.call(arguments: .init(path: folder.appendingPathComponent("missing.txt").path))
            #expect(missing.hasPrefix("ERROR:"))
            #expect(hook.snapshot == .init(rule: .failures, count: 1, last: .failed))

            let obsolete = hook.admission()
            hook.select(.off)
            hook.select(.all)
            hook.record(.failed, admittedIn: obsolete)
            #expect(hook.snapshot == .init(rule: .all, count: 0, last: nil))
            _ = try await tool.call(arguments: .init(path: url.path))
            #expect(hook.snapshot == .init(rule: .all, count: 1, last: .succeeded))

            orchestrator.toolCallingMode = .disabled
            let denied = try await tool.call(arguments: .init(path: url.path))
            #expect(denied.contains("Tool calling mode is disabled"))
            #expect(hook.snapshot == .init(rule: .all, count: 1, last: .succeeded))
        }
    }

    @MainActor
    @Test func entryHookCountsOnlyCallsThatReachTheRealToolBody() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Local entry receipt fixture".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let hook = ToolEntryReceiptHook()
        let tool = FileReadTool(orchestrator: orchestrator)
        try await ToolLifecycleObservationScope.$entryHook.withValue(hook) {
            let args = FileReadTool.Arguments(path: url.path)
            let initial = try await tool.call(arguments: args)
            #expect(initial.contains("Local entry receipt fixture"))
            #expect(hook.snapshot == .init())
            hook.setEnabled(true)
            let result = try await tool.call(arguments: args)
            #expect(result.contains("Local entry receipt fixture"))
            #expect(hook.snapshot == .init(enabled: true, count: 1))

            orchestrator.toolCallingMode = .disabled
            let denied = try await tool.call(arguments: args)
            #expect(denied.contains("Tool calling mode is disabled"))
            #expect(hook.snapshot == .init(enabled: true, count: 1))
            hook.setEnabled(false)
            #expect(hook.snapshot == .init())
        }
    }

    @Test func fileEditHookCountsOnlyVerifiedLocalAtomicWritesAndPatches() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.txt")
        let hook = ToolCompletionReceiptHook()
        let writer = FileWriteTool(orchestrator: orchestrator)
        let patcher = FilePatchTool(orchestrator: orchestrator)
        try await ToolLifecycleObservationScope.$fileEditHook.withValue(hook) {
            _ = try await writer.call(arguments: .init(path: file.path, content: "off"))
            #expect(try String(contentsOf: file, encoding: .utf8) == "off")
            #expect(hook.snapshot == .init(rule: .off, count: 0, last: nil))

            hook.select(.all)
            _ = try await writer.call(arguments: .init(path: file.path, content: "before"))
            #expect(try String(contentsOf: file, encoding: .utf8) == "before")
            #expect(hook.snapshot == .init(rule: .all, count: 1, last: .succeeded))
            _ = try await patcher.call(arguments: .init(path: file.path, targetContent: "before", replacementContent: "after"))
            #expect(try String(contentsOf: file, encoding: .utf8) == "after")
            #expect(hook.snapshot == .init(rule: .all, count: 2, last: .succeeded))

            _ = try await writer.call(arguments: .init(path: file.path, content: " + append", append: true))
            #expect(try String(contentsOf: file, encoding: .utf8) == "after + append")
            #expect(hook.snapshot == .init(rule: .all, count: 2, last: .succeeded))

            let missing = folder.appendingPathComponent("created-by-append.txt")
            #expect(!FileManager.default.fileExists(atPath: missing.path))
            _ = try await writer.call(arguments: .init(path: missing.path, content: "new append", append: true))
            #expect(try String(contentsOf: missing, encoding: .utf8) == "new append")
            #expect(hook.snapshot == .init(rule: .all, count: 2, last: .succeeded))

            let unmatched = try await patcher.call(arguments: .init(path: file.path, targetContent: "before", replacementContent: "unused"))
            #expect(unmatched.hasPrefix("ERROR:"))
            let failed = try await writer.call(arguments: .init(
                path: file.appendingPathComponent("invalid").path, content: "invalid"
            ))
            #expect(failed.hasPrefix("ERROR:"))
            orchestrator.toolCallingMode = .disabled
            let denied = try await writer.call(arguments: .init(path: file.path, content: "denied"))
            #expect(denied.contains("Tool calling mode is disabled"))
            #expect(try String(contentsOf: file, encoding: .utf8) == "after + append")
            #expect(hook.snapshot == .init(rule: .all, count: 2, last: .succeeded))

            hook.select(.off)
            #expect(hook.snapshot == .init(rule: .off, count: 0, last: nil))
        }
    }

    @MainActor
    @Test func disabledToolDoesNotEmitExecutionLifecycle() async throws {
        orchestrator.toolCallingMode = .disabled
        let bus = TraceBus()
        let tool = FileReadTool(orchestrator: orchestrator)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let result = try await ToolLifecycleObservationScope.$traceBus.withValue(bus) {
            try await tool.call(arguments: FileReadTool.Arguments(path: path))
        }
        #expect(result.contains("Tool calling mode is disabled"))
        #expect(bus.recentEvents().isEmpty)
    }

    @MainActor
    @Test func testMemoryTools() async throws {
        let storeTool = StoreMemoryTool(orchestrator: orchestrator)
        let searchTool = SearchMemoryTool(orchestrator: orchestrator)
        
        let memoryKey = "apex_test_memory_key"
        let memoryContent = "Important context about Apex project structure."
        
        _ = try await storeTool.call(arguments: StoreMemoryTool.Arguments(key: memoryKey, value: memoryContent, category: "general"))
        
        let searchResult = try await searchTool.call(arguments: SearchMemoryTool.Arguments(query: "Important context", category: "general"))
        #expect(searchResult.contains(memoryKey))
    }
}
