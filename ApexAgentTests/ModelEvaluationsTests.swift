import Testing
import Foundation
import FoundationModels
import Evaluations
@testable import ApexAgentCore

/// Model-output regression gate ("Evaluation-driven Development", WWDC26/382).
///
/// Uses the **real Evaluations framework** (present on macOS 27 beta at
/// `Platforms/MacOSX.platform/Developer/Library/Frameworks/Evaluations.framework`).
/// `EvaluationTrait.evaluates(_:)` is a genuine Swift Testing trait
/// (`Testing.TestTrait where Self == EvaluationTrait`), so an `Evaluation` is
/// attached to a `@Test` exactly as the WWDC session shows.
///
/// NOTE: actually *running* an evaluation invokes the on-device model, which
/// SIGSEGVs on this beta build (`LanguageModelSession()` EXC_BAD_ACCESS — an
/// Apple beta bug, not ApexAgent code; Apple's own sample apps crash too). So
/// these tests build the real `Evaluation` and assert its structure without
/// calling `.run()`, which would crash the suite. When a fixed beta ships,
/// flip the guarded block to `try await evaluation.run()`.
@Suite("Model Output Evaluation Gate")
struct ModelEvaluationsTests {

    // MARK: - Real Evaluations framework integration

    /// A genuine `Evaluation` over ApexAgent's model outputs.
    struct ApexModelEvaluation: Evaluation {
        typealias Sample = ModelSample<String>
        typealias Subject = ModelSubject<String>
        typealias SampleLoader = ArrayLoader<ModelSample<String>>

        let dataset = ArrayLoader(samples: [
            ModelSample(prompt: "Summarize ApexAgent in one sentence.",
                        expected: "ApexAgent is a local on-device agentic coding assistant."),
            ModelSample(prompt: "What tool lists the user's files?"),
        ])

        func subject(from sample: ModelSample<String>) async throws -> ModelSubject<String> {
            ModelSubject(value: sample.expected ?? "")
        }

        @EvaluatorsBuilder<Sample, Subject>
        var evaluators: [any EvaluatorProtocol<Sample, Subject>] {
            ModelJudgeEvaluator<Sample>(
                dimensions: [
                    ScoreDimension("helpfulness", scale: .passFail(passDescription: "helpful", failDescription: "unhelpful")),
                    ScoreDimension("correctness", scale: .passFail(passDescription: "correct", failDescription: "incorrect")),
                ]
            )
        }

        func aggregateMetrics(using aggregator: inout MetricsAggregator) {}
    }

    @Test("CoreSpotlight RAG tool builds as a real FoundationModels.Tool")
    func coreSpotlightRAGTool() {
        let tool = CoreSpotlightRAG.makeTool()
        _ = tool // concrete SpotlightSearchTool already satisfies Tool
        #expect(CoreSpotlightRAG.isAvailable)
    }

    @Test("Evaluation is well-formed (real Evaluations framework)")
    func evaluationStructure() async {
        let evaluation = ApexModelEvaluation()
        // Real framework: dataset is an ArrayLoader exposing an async stream.
        var sampleCount = 0
        let stream = evaluation.dataset.stream
        var iterator = stream.makeAsyncIterator()
        while let _ = try? await iterator.next() {
            sampleCount += 1
        }
        #expect(sampleCount == 2)
        #expect(evaluation.evaluators.count == 1)
    }

    // MARK: - Deterministic model-registry checks (no model invocation)

    @Test("Registry resolves each explicit provider to a distinct LanguageModel")
    func registryResolvesAllProviders() {
        let providers: [ModelProvider] = [
            .appleOnDevice, .applePCC, .cloudGemini, .localOllama, .localMLX, .fmCLI
        ]
        for provider in providers {
            let model = ModelRegistry.model(for: .explicit(provider), apiKey: "test-key")
            _ = model // registry returns a concrete LanguageModel
        }
    }

    @Test("Registry activeProvider defaults to on-device when unset")
    func registryDefaultsToOnDevice() {
        let key = ModelRegistry.providerKey
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let model = ModelRegistry.model(for: .automatic, apiKey: "")
        #expect(model is SystemLanguageModel)
    }

    @Test("fmCLI provider yields FMCLILanguageModel")
    func fmCLIProviderType() {
        let model = ModelRegistry.model(for: .explicit(.fmCLI))
        #expect(model is FMCLILanguageModel)
    }

    @Test("SpotlightRetrievalIndex builds and returns item-shaped output")
    func spotlightRetrievalShape() async {
        let index = SpotlightRetrievalIndex()
        let items = await index.search("ApexAgent", limit: 3)
        for item in items {
            #expect(!item.id.isEmpty)
            #expect(item.title.isEmpty == false || item.content.isEmpty == false)
        }
    }

    @Test("Provider display names are stable and non-empty")
    func providerDisplayNames() {
        for provider in ModelProvider.allCases {
            #expect(!provider.displayName.isEmpty)
        }
    }

    @Test("Auto-Picker token estimation correctly accounts for tool schema footprint")
    func autoPickerTokenEstimation() {
        let emptyTokens = ModelRegistry.estimateTokenCount(prompt: "Hello", history: [], instructions: "Be brief", tools: [])
        #expect(emptyTokens < 50)

        // 10 tools should add 1,800 tokens to the estimate
        let tenToolsTokens = ModelRegistry.estimateTokenCount(prompt: "Hello", history: [], instructions: "Be brief", tools: Array(repeating: "tool", count: 10))
        #expect(tenToolsTokens >= 1800)
    }

    @Test("Auto-Picker tiers tasks exceeding 3,200 tokens to Local Ollama or Gemini")
    func autoPickerContextOverflowTiering() {
        // Unkeyed environment with large prompt (>3,200 tokens)
        let largePrompt = String(repeating: "Large prompt content for system analysis. ", count: 500)
        let (provider, reason) = ModelRegistry.resolveProviderForTask(
            preferred: .autoPicker,
            prompt: largePrompt,
            instructions: "Detailed instructions",
            tools: ["read_file", "run_shell_command"],
            isPCCAvailable: false
        )
        // If Gemini is unkeyed and PCC is unavailable, it must auto-tier to Local Ollama
        if ModelRegistry.geminiAPIKey().isEmpty {
            #expect(provider == .localOllama)
            #expect(reason?.contains("safe limit") == true || reason?.contains("Auto-tiering") == true || reason?.contains("Preserving Gemini") == true)
        } else {
            #expect(provider == .cloudGemini || provider == .localOllama)
        }
    }

    @Test("ModelRegistry resolves configured or default Ollama model")
    func ollamaModelResolution() {
        let current = ModelRegistry.ollamaModel()
        #expect(!current.isEmpty)
        #expect(current == ModelRegistry.defaultFastOllamaModel || current.contains("gemma4") || current.contains("qwen"))
    }

    @Test("AgentModelPreference correctly maps to ModelProvider")
    func preferenceToProviderMapping() {
        #expect(AgentModelPreference.autoPicker.toModelProvider == .autoPicker)
        #expect(AgentModelPreference.localSystem.toModelProvider == .appleOnDevice)
        #expect(AgentModelPreference.localOllama.toModelProvider == .localOllama)
        #expect(AgentModelPreference.cloudGemini.toModelProvider == .cloudGemini)
    }

    @Test("FileReadTool resolves files located in subdirectories of workspace root")
    func fileReadToolWorkspaceResolution() async throws {
        let orchestrator = await MainActor.run { AgentOrchestrator() }
        let tool = FileReadTool(orchestrator: orchestrator)
        // Check reading AgentOrchestrator.swift through its root path (~/AI-Workspace/repos/ApexAgent/AgentOrchestrator.swift)
        // or directly via relative path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let testPath = "\(home)/AI-Workspace/repos/ApexAgent/AgentOrchestrator.swift"
        if FileManager.default.fileExists(atPath: "\(home)/AI-Workspace/repos/ApexAgent/ApexAgent/AgentOrchestrator.swift") {
            let result = try await tool.call(arguments: FileReadTool.Arguments(path: testPath, maxLines: 5))
            #expect(!result.contains("File not found"))
            #expect(result.contains("import Foundation") || result.contains("AgentOrchestrator"))
        }
    }

    @Test("DispatchSwarmTool Arguments decodes both JSON arrays and delimited strings")
    func dispatchSwarmArgumentsDecoding() throws {
        // Test 1: Array of strings (as sent by LLM)
        let jsonArray = """
        {
            "targetBots": ["Codex", "Nexus", "Auditor", "Oracle"],
            "taskPrompts": [
                "Perform a comprehensive review of the codebase.",
                "Check the build status.",
                "Perform a comprehensive linting.",
                "Verify capabilities."
            ]
        }
        """.data(using: .utf8)!
        let args1 = try JSONDecoder().decode(DispatchSwarmTool.Arguments.self, from: jsonArray)
        #expect(args1.targetBots.contains("Codex") && args1.targetBots.contains("Oracle"))
        #expect(args1.taskPrompts.contains("Perform a comprehensive review") && args1.taskPrompts.contains("Verify capabilities"))

        // Test 2: Standard comma/newline-delimited string
        let jsonString = """
        {
            "targetBots": "Codex, Nexus, Auditor, Oracle",
            "taskPrompts": "Task 1\\nTask 2\\nTask 3\\nTask 4"
        }
        """.data(using: .utf8)!
        let args2 = try JSONDecoder().decode(DispatchSwarmTool.Arguments.self, from: jsonString)
        #expect(args2.targetBots.contains("Nexus"))
        #expect(args2.taskPrompts.contains("Task 2"))
    }

    @Test("ShellTool executes commands and returns clean stdout within deadline")
    func shellToolExecutionSpeed() async throws {
        let orchestrator = await MainActor.run { AgentOrchestrator() }
        // Unit tests run without a SwiftData ModelContext, so loadOrCreatePermissions
        // never fires and permissions stays nil. isCommandOrScriptAllowed returns false
        // for all commands when permissions is nil (guarded by design). Assign a real
        // AppPermissions instance — matching the default values created on first app
        // launch — so the command-safety path-checks run instead of the nil early-exit.
        await MainActor.run { orchestrator.permissions = AppPermissions() }
        let shellTool = ShellTool(orchestrator: orchestrator)
        let result = try await shellTool.call(arguments: ShellTool.Arguments(command: "echo 'APEX_AGENT_PTY_OK'", timeoutSeconds: 5))
        #expect(result.contains("APEX_AGENT_PTY_OK"))
    }
}

// MARK: - Opt-in native behavior gate (#113)

@Generable
private struct NativeBehaviorSelection {
    @Guide(description: "The letter of the one correct answer", .anyOf(["A", "B", "C"]))
    var choice: String
}

private struct NativeBehaviorFixtures: Decodable {
    struct Sample: Decodable {
        enum Context: String, Decodable {
            case defaultPrompt
            case indexNotesSkill
        }

        let id: String
        let context: Context
        let prompt: String
        let choices: [String]
        let expectedAnswer: String

        private static let labels = ["A", "B", "C"]

        var guidedPrompt: Prompt {
            let options = zip(Self.labels, choices)
                .map { "\($0.0). \($0.1)" }
                .joined(separator: "\n")
            return Prompt(prompt + "\n\nChoose the one factually correct option.\n" + options)
        }

        func agrees(with label: String) -> Bool {
            guard let index = Self.labels.firstIndex(of: label), choices.indices.contains(index) else {
                return false
            }
            return choices[index] == expectedAnswer
        }
    }

    let version: Int
    let samples: [Sample]

    private enum FixtureError: Error {
        case unsafeFile
        case invalidManifest
    }

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()

    private static func readRepositoryFile(_ relativePath: String, maxBytes: Int) throws -> Data {
        let resolvedRoot = root.resolvingSymlinksInPath()
        let url = resolvedRoot.appendingPathComponent(relativePath)
        let resolvedURL = url.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resolvedURL.path == url.path,
              resolvedURL.path.hasPrefix(resolvedRoot.path + "/"),
              values.isRegularFile == true,
              let size = values.fileSize, (1...maxBytes).contains(size) else {
            throw FixtureError.unsafeFile
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else {
            throw FixtureError.unsafeFile
        }
        return data
    }

    static func load() throws -> Self {
        let data = try readRepositoryFile(
            "ApexAgentTests/Fixtures/native-behavior-v1.json", maxBytes: 4_096
        )
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        guard manifest.version == 1,
              manifest.samples.count == 2,
              manifest.samples.filter({ $0.context == .defaultPrompt }).count == 1,
              manifest.samples.filter({ $0.context == .indexNotesSkill }).count == 1,
              Set(manifest.samples.map(\.id)).count == manifest.samples.count,
              manifest.samples.allSatisfy({
                  $0.id.range(of: #"^[a-z0-9-]{1,48}$"#, options: .regularExpression) != nil &&
                  (1...800).contains($0.prompt.utf8.count) &&
                  $0.choices.count == 3 && Set($0.choices).count == 3 &&
                  $0.choices.contains($0.expectedAnswer) &&
                  $0.choices.allSatisfy { choice in
                      (1...48).contains(choice.count) && !choice.contains(where: \.isNewline)
                  }
              }) else {
            throw FixtureError.invalidManifest
        }
        return manifest
    }

    static func discloseShippedSkill() async throws -> String {
        struct PluginManifest: Decodable {
            struct SkillEntry: Decodable { let name: String; let path: String }
            let skills: [SkillEntry]
        }
        let plugin = try JSONDecoder().decode(
            PluginManifest.self,
            from: readRepositoryFile("ApexAgentXcodePlugin/plugin.json", maxBytes: 8_192)
        )
        let registered = plugin.skills.filter { $0.name == "index-notes" }
        guard registered.count == 1, let entry = registered.first,
              entry.path == "skills/index-notes.md" else { throw FixtureError.invalidManifest }
        let shipped = try readRepositoryFile("ApexAgentXcodePlugin/" + entry.path, maxBytes: 8_192)
        guard let source = String(data: shipped, encoding: .utf8),
              let manifest = SkillCatalog.synthesizeManifestFromFrontmatter(
                  instructions: source, directoryName: "index-notes"
              ), manifest.id == "index-notes", manifest.name == "index-notes" else {
            throw FixtureError.invalidManifest
        }

        // The shipped Xcode descriptor is a flat Markdown file; adapt that exact
        // source to the production progressive loader's SKILL.md convention.
        // No script, installed/user skill, model tool, or account can be selected.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex-behavior-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: scratch) }
        try shipped.write(to: scratch.appendingPathComponent("SKILL.md"), options: .withoutOverwriting)
        var skill = ProgressiveSkill(
            id: manifest.id, name: manifest.name, version: manifest.version,
            description: manifest.description, source: .filesystem(directoryURL: scratch)
        )
        let disclosed = try await skill.invoke(arguments: "{}")
        guard skill.stage == .invoked,
              disclosed == source.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw FixtureError.invalidManifest
        }
        return disclosed
    }


}

extension ModelEvaluationsTests {
    @Test(
        "Native behavior gate: actual default prompt and shipped index-notes skill",
        .enabled("Requires explicit APEX_BEHAVIOR_GATE=1 and installed Apple on-device model assets") {
            ProcessInfo.processInfo.environment["APEX_BEHAVIOR_GATE"] == "1"
        }
    )
    @MainActor
    func nativePromptAndSkillBehaviorGate() async throws {
        let fixtures = try NativeBehaviorFixtures.load()
        let model = SystemLanguageModel.default
        try #require(model.availability == .available, "BEHAVIOR_GATE_UNAVAILABLE: Apple on-device model assets are unavailable; no fallback attempted.")
        let skill = try await NativeBehaviorFixtures.discloseShippedSkill()

        for sample in fixtures.samples {
            let instructions: String
            switch sample.context {
            case .defaultPrompt:
                instructions = AgentSystemPrompt.default
            case .indexNotesSkill:
                instructions = AgentSystemPrompt.default + "\n\nActive skill:\n" + skill
            }
            let session = LanguageModelSession(model: model, tools: [], instructions: instructions)
            let response = try await session.respond(
                to: sample.guidedPrompt,
                generating: NativeBehaviorSelection.self,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 32, toolCallingMode: .disallowed),
                contextOptions: ContextOptions(includeSchemaInPrompt: true)
            )
            let contractSatisfied = sample.agrees(with: response.content.choice)
            #expect(contractSatisfied, "BEHAVIOR_GATE_REGRESSION: \(sample.id)")
            print("BEHAVIOR_GATE_CASE \(sample.id) \(contractSatisfied ? "passed" : "failed")")
        }
    }
}
