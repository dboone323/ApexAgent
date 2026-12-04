// BenchmarkTests.swift — ApexAgentIntelligenceTests
//
// Performance regression checks for the native Foundation Models path. These
// run in CI without Instruments: they time real `LanguageModelSession`
// generation + profile construction and assert the numbers stay within sane
// bounds. The generation benchmarks skip gracefully when no on-device
// model can produce output (e.g. beta builds without downloaded weights), and report real failures when the runtime is available.
//
// To get the full trace (per-tool spans, token counts) open the app in
// Instruments with the "Foundation Models" template; the `AgentSignpost`
// spans emitted by `apexAuditHooks()` show up there.

import Testing
import Foundation
import FoundationModels
@testable import ApexAgentCore

@Suite("Foundation Models Benchmarks", .serialized)
struct BenchmarkTests {

    // MARK: - Formatting helper

    /// Human-readable seconds for a Duration without relying on the
    /// UnitsFormatStyle shorthand (which isn't available in this SDK).
    private func secs(_ d: Duration) -> String {
        let total = Double(d.components.seconds) + Double(d.components.attoseconds) / 1_000_000_000_000_000_000
        return String(format: "%.3f s", total)
    }

    /// Use only the Apple on-device runtime. PCC is not a substitute for this benchmark.
    private static func hasOnDeviceModel() -> Bool {
        SystemLanguageModel.default.availability == .available
    }

    // MARK: - Deterministic: profile construction + KV prewarm

    /// Builds each live profile and warms its KV cache. No generation required,
    /// so this always runs and guards against regressions in profile assembly
    /// (tool wiring, hook chaining, type-erasure) and prewarm latency.
    @MainActor
    @Test("Profile construction + prewarm latency")
    func testProfileConstructionAndPrewarm() async throws {
        let orchestrator = AgentOrchestrator()
        let prompts = [
            "Summarize the README.",
            "List the files in the current directory.",
            "Write a unit test for the parser."
        ]

        let clock = ContinuousClock()
        var total = Duration.zero
        for (i, prompt) in prompts.enumerated() {
            let profile = ApexAgentProfile(
                instructions: "You are a benchmark agent.",
                model: SystemLanguageModel.default,
                toolCallingMode: .allowed,
                orchestrator: orchestrator,
                reasoningLevel: i == 2 ? .moderate : nil,
                maxResponseTokens: 512
            )
            let start = clock.now
            let session = LanguageModelSession(profile: profile, history: Transcript(entries: []))
            session.prewarm(promptPrefix: Prompt(prompt))
            total += clock.now - start
        }

        let perProfile = total / Double(prompts.count)
        print("[Benchmark] profile construction + prewarm: \(secs(perProfile)) per profile (avg of \(prompts.count))")
        // Construction + prewarm must be cheap; flags heavy profile assembly.
        #expect(perProfile < .seconds(5), "Profile build + prewarm took \(secs(perProfile)); regression?")
    }

    // MARK: - Generation latency

    @MainActor
    private func makeBenchmarkSession() -> LanguageModelSession {
        let profile = ApexAgentProfile(
            instructions: "You are a concise benchmark agent. Answer in one sentence.",
            model: SystemLanguageModel.default,
            toolCallingMode: .disallowed,
            orchestrator: AgentOrchestrator(),
            maxResponseTokens: 256
        )
        return LanguageModelSession(profile: profile, history: Transcript(entries: []))
    }

    @MainActor
    @Test("Single-prompt generation latency (on-device)",
          .enabled("Requires downloaded and available Apple Intelligence on-device model assets") {
              BenchmarkTests.hasOnDeviceModel()
          })
    func testSinglePromptGenerationLatency() async throws {
        let session = makeBenchmarkSession()
        let prompt = "What is a Swift closure in one sentence?"
        let clock = ContinuousClock()
        let start = clock.now
        let response = try await withBound(seconds: 40) {
            try await session.respond(to: prompt)
        }
        let elapsed = clock.now - start
        let content = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!content.isEmpty, "The real on-device model must generate a response.")
        #expect(elapsed < .seconds(40), "Generation took \(secs(elapsed)); regression?")
    }

    @MainActor
    @Test("Multi-turn conversation latency (on-device)",
          .enabled("Requires downloaded and available Apple Intelligence on-device model assets") {
              BenchmarkTests.hasOnDeviceModel()
          })
    func testMultiTurnConversationLatency() async throws {
        let session = makeBenchmarkSession()
        let prompts = ["Name a color.", "Now name a fruit."]
        let clock = ContinuousClock()
        var total = Duration.zero
        for prompt in prompts {
            let start = clock.now
            let response = try await withBound(seconds: 25) {
                try await session.respond(to: prompt)
            }
            total += clock.now - start
            #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let per = total / Double(prompts.count)
        #expect(per < .seconds(25), "Multi-turn generation took \(secs(per)); regression?")
    }

    // MARK: - Tool-call profile overhead (no generation)

    /// Confirms the instrumented `SpecializedAgentProfile` (full tool set +
    /// `apexAuditHooks` + `historyTransform` + reasoning level) constructs and
    /// prewarms without generation, and that the reasoning-level modifier path
    /// is exercised. Deterministic; always runs.
    @MainActor
    @Test("Instrumented specialized profile builds with full tool set")
    func testInstrumentedSpecializedProfileBuild() async throws {
        let orchestrator = AgentOrchestrator()
        let clock = ContinuousClock()
        let start = clock.now
        let profile = SpecializedAgentProfile(
            agentType: .developer,
            instructions: "Benchmark the developer agent.",
            model: SystemLanguageModel.default,
            toolCallingMode: .allowed,
            orchestrator: orchestrator,
            reasoningLevel: .moderate,
            maxResponseTokens: 1024
        )
        let session = LanguageModelSession(profile: profile, history: Transcript(entries: []))
        session.prewarm(promptPrefix: Prompt("Review this pull request."))
        let elapsed = clock.now - start
        print("[Benchmark] specialized agent profile build + prewarm: \(secs(elapsed))")
        #expect(elapsed < .seconds(5), "Specialized profile build took \(secs(elapsed)); regression?")
    }
}
