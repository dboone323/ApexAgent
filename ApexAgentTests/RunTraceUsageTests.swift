import Foundation
import FoundationModels
import os
import Testing
@testable import ApexAgentCore

struct RunTraceUsageTests {
    private func confirmedCall(
        sequence: Int,
        model: String,
        prompt: String,
        tokenCounts: TokenCountInfo? = nil,
        durationMs: Double? = nil
    ) -> RunTraceEvent {
        .modelCall(sequence: sequence, model: model, prompt: prompt, tokenCounts: tokenCounts,
                   durationMs: durationMs, origin: .confirmedExecution)
    }

    @Test func projectsOnlyModelCallsWithoutCombiningTheirMetrics() {
        let first = confirmedCall(
            sequence: 1, model: "Apple on-device", prompt: "First call",
            tokenCounts: TokenCountInfo(promptTokens: 6, completionTokens: 2), durationMs: 18.25
        )
        let tool = RunTraceEvent.toolCall(
            sequence: 2, toolName: "read_file", arguments: "{}", result: "Read a file", durationMs: 600
        )
        let second = confirmedCall(
            sequence: 3, model: "Apple on-device", prompt: "Second call",
            tokenCounts: TokenCountInfo(promptTokens: 4, completionTokens: 1), durationMs: 30
        )

        let rows = RunTraceUsage(trace: RunTrace(events: [first, tool, second])).calls

        #expect(rows.map(\.id) == [first.id, second.id])
        #expect(rows.map(\.sequence) == [1, 3])
        #expect(rows.map(\.model) == ["Apple on-device", "Apple on-device"])
        #expect(rows.map(\.latencyMilliseconds) == [18.25, 30])
        #expect(rows.map { $0.reportedTokens?.totalTokens } == [8, 5])
        #expect(rows.map { $0.reportedTokens?.promptTokens } == [6, 4])
        #expect(rows.map { $0.reportedTokens?.completionTokens } == [2, 1])
    }

    @Test func persistedMissingValuesStayUnavailableAndDoNotRewriteTrace() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("trace.json")
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: " \n ", prompt: ""),
            confirmedCall(sequence: 2, model: "Apple", prompt: "Timed but not metered", durationMs: 80),
            confirmedCall(
                sequence: 3, model: "Reported without timer", prompt: "Metered but not timed",
                tokenCounts: TokenCountInfo(promptTokens: 3, completionTokens: 2)
            ),
            confirmedCall(
                sequence: 4, model: "Explicit measurement", prompt: "Measured zeros",
                tokenCounts: TokenCountInfo(), durationMs: 0
            )
        ])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try encoder.encode(trace)
        try original.write(to: file)

        let usage = RunTraceUsage(trace: try RunTraceStorage.loadTrace(from: file))
        try #require(usage.calls.count == 4)

        #expect(usage.calls[0].model == nil)
        #expect(usage.calls[0].latencyMilliseconds == nil)
        #expect(usage.calls[0].reportedTokens == nil)
        #expect(usage.calls[1].latencyMilliseconds == 80)
        #expect(usage.calls[1].reportedTokens == nil)
        #expect(usage.calls[2].latencyMilliseconds == nil)
        #expect(usage.calls[2].reportedTokens?.totalTokens == 5)
        #expect(usage.calls[3].latencyMilliseconds == 0)
        #expect(usage.calls[3].reportedTokens?.totalTokens == 0)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func summaryTotalsCompleteCallsAndAveragesLatencyWithoutUsingRunDuration() {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 9), durationMs: 100),
            .toolCall(sequence: 2, toolName: "read_file", arguments: "{}", result: "ok", durationMs: 1_000),
            confirmedCall(sequence: 3, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 3), durationMs: 200)
        ])

        let summary = RunTraceUsage(trace: trace).summary
        #expect(summary.callCount == 2)
        #expect(summary.totalReportedTokens == 12)
        #expect(summary.averageCallLatencyMilliseconds == 150)
        #expect(summary.tokenCallCount == 2)
        #expect(summary.latencyCallCount == 2)
        #expect(!summary.hasPartialTokenTotal)
    }

    @Test func summaryReportsPartialTotalsWithIndependentCoverageAndPreservesZeros() {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", tokenCounts: TokenCountInfo(), durationMs: 0),
            confirmedCall(sequence: 2, model: "Local", prompt: "", durationMs: 60),
            confirmedCall(sequence: 3, model: "Local", prompt: "", durationMs: 90)
        ])

        let summary = RunTraceUsage(trace: trace).summary
        #expect(summary.totalReportedTokens == 0)
        #expect(summary.averageCallLatencyMilliseconds == 50)
        #expect(summary.tokenCallCount == 1)
        #expect(summary.latencyCallCount == 3)
        #expect(summary.callCount == 3)
        #expect(summary.hasPartialTokenTotal)
    }

    @Test func summaryUsesOnlyMeasuredLatenciesAndPreservesAZeroAverage() {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", durationMs: 0),
            confirmedCall(sequence: 2, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 13)),
            confirmedCall(sequence: 3, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 7), durationMs: -.infinity)
        ])

        let summary = RunTraceUsage(trace: trace).summary
        #expect(summary.totalReportedTokens == 20)
        #expect(summary.averageCallLatencyMilliseconds == 0)
        #expect(summary.tokenCallCount == 2)
        #expect(summary.latencyCallCount == 1)
        #expect(summary.hasPartialTokenTotal)
    }

    @Test func summaryLeavesUnreportedMetricsUnavailableForMissingOrEmptyRuns() {
        let missing = RunTrace(events: [confirmedCall(sequence: 1, model: "Local", prompt: "")])
        for (trace, callCount) in [(missing, 1), (RunTrace(), 0)] {
            let summary = RunTraceUsage(trace: trace).summary
            #expect(summary.callCount == callCount)
            #expect(summary.totalReportedTokens == nil)
            #expect(summary.averageCallLatencyMilliseconds == nil)
            #expect(summary.tokenCallCount == 0)
            #expect(summary.latencyCallCount == 0)
            #expect(!summary.hasPartialTokenTotal)
        }
    }

    @Test func emptyTraceHasNoRowsAndInvalidLatencyIsNotAMeasurement() throws {
        #expect(RunTraceUsage(trace: RunTrace()).calls.isEmpty)
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Local", prompt: "", durationMs: -1),
            confirmedCall(sequence: 2, model: "Local", prompt: "", durationMs: .infinity)
        ])

        let rows = RunTraceUsage(trace: trace).calls
        try #require(rows.count == 2)
        #expect(rows.allSatisfy { $0.latencyMilliseconds == nil })
    }

    @Test func modelBreakdownUsesOnlyConfirmedCallsAndKeepsMissingLabelsSeparate() throws {
        let trace = RunTrace(events: [
            confirmedCall(sequence: 1, model: "Provider B", prompt: "", durationMs: 40),
            confirmedCall(sequence: 2, model: "Model A", prompt: "",
                          tokenCounts: TokenCountInfo(totalTokens: 8), durationMs: 10),
            .modelCall(sequence: 3, model: "Model A", prompt: "", durationMs: 900, origin: .routingDecision),
            confirmedCall(sequence: 4, model: "Model A", prompt: "", durationMs: 20),
            .modelCall(sequence: 5, model: "Legacy", prompt: "", durationMs: 700),
            confirmedCall(sequence: 6, model: "   ", prompt: "", tokenCounts: TokenCountInfo(), durationMs: 0)
        ])
        let groups = RunTraceUsage(trace: trace).modelBreakdown
        #expect(groups.map(\.recordedLabel) == ["Model A", "Provider B", nil])
        try #require(groups.count == 3)
        #expect(groups[0].summary.averageCallLatencyMilliseconds == 15)
        #expect(groups[0].summary.totalReportedTokens == 8)
        #expect(groups[0].summary.callCount == 2)
        #expect(groups[0].summary.hasPartialTokenTotal)
        #expect(groups[1].summary.averageCallLatencyMilliseconds == 40)
        #expect(groups[1].summary.totalReportedTokens == nil)
        #expect(groups[2].summary.totalReportedTokens == 0)
        #expect(groups[2].summary.averageCallLatencyMilliseconds == 0)
        #expect(RunTraceUsage(trace: RunTrace()).modelBreakdown.isEmpty)
    }

    @Test @MainActor func savedMixedTraceSeparatesExecutionAndHostsRunVerification() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let trace = RunTrace(id: "usage-origin-smoke", status: "completed", events: [
            .modelCall(sequence: 1, model: "Route A", prompt: "Selection", durationMs: 2, origin: .routingDecision),
            confirmedCall(sequence: 2, model: "Local", prompt: "Provider execution",
                          tokenCounts: TokenCountInfo(totalTokens: 19), durationMs: 100),
            .modelCall(sequence: 3, model: "Legacy", prompt: "Unclassified",
                       tokenCounts: TokenCountInfo(totalTokens: 90), durationMs: 700),
            confirmedCall(sequence: 4, model: "Local", prompt: "Provider execution", durationMs: 200)
        ])
        // Write only inside the temporary workspace; saveTrace would also mirror globally.
        let file = RunTraceStorage.traceFileURL(for: trace.id, workspacePath: directory.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let saved = try encoder.encode(trace)
        try saved.write(to: file)
        let raw = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let events = try #require(raw["events"] as? [[String: Any]])
        #expect(events[2]["modelCallOrigin"] == nil)

        let viewModel = RunVerificationViewModel(workspacePath: directory.path, initialRunId: trace.id)
        let loaded = try #require(viewModel.currentTrace)
        #expect(loaded.events.map(\.modelCallOrigin) == [.routingDecision, .confirmedExecution, nil, .confirmedExecution])
        let usage = RunTraceUsage(trace: loaded)
        #expect(usage.calls.map(\.sequence) == [2, 4])
        #expect(usage.unclassifiedModelEventCount == 1)
        #expect(usage.summary.callCount == 2)
        #expect(usage.summary.averageCallLatencyMilliseconds == 150)
        #expect(usage.summary.totalReportedTokens == 19)
        #expect(usage.summary.tokenCallCount == 1)
        #expect(usage.summary.latencyCallCount == 2)
        #expect(usage.summary.hasPartialTokenTotal)

        let hosted = ViewHost.hostWithHandle(RunVerificationView(workspacePath: directory.path, runId: trace.id))
        defer { hosted.window.close() }
        #expect(hosted.hosting.window === hosted.window)
        #expect(hosted.hosting.fittingSize.width >= 640)
        #expect(try Data(contentsOf: file) == saved)
        let historical = RunTraceUsage(trace: RunTrace(events: [loaded.events[2]]))
        #expect(historical.summary.averageCallLatencyMilliseconds == nil)
        #expect(historical.summary.callCount == 0)
        #expect(historical.unclassifiedModelEventCount == 1)
    }

    @Test func skillContextIDsComeFromActivatedDiskManifestsNotTheCatalogListing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nonce = UUID().uuidString.lowercased()
        let activated = "apex-activated-\(nonce)"
        let listed = "apex-listed-\(nonce)"
        for (id, trigger) in [(activated, "unique activate \(nonce)"), (listed, "unique list \(nonce)")] {
            let directory = root.appendingPathComponent(".agents/skills/\(id)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let manifest = SkillManifest(
                id: id, name: id, version: "1.0.0", description: "Local workflow",
                defaultEnabled: true, triggerTerms: [trigger], requiredCapabilities: []
            )
            try SkillCatalog.saveManifest(manifest, to: directory.appendingPathComponent("manifest.json"))
            try "Follow the localized workflow for \(id).".write(
                to: directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
            )
        }

        let approvals = SkillCatalog.workspaceSkillsForReview(workspacePath: root.path)
        #expect(approvals.count == 2)
        #expect(SkillCatalog.instructionContext(
            for: "unique activate \(nonce)", workspacePath: root.path
        ).activatedIDs.isEmpty)
        await MainActor.run { for entry in approvals { entry.setApproved(true) } }
        defer {
            let prior = Set(approvals.map(\.id))
            let keys = UserDefaults.standard.stringArray(forKey: WorkspaceSkillApproval.defaultsKey) ?? []
            UserDefaults.standard.set(keys.filter { !prior.contains($0) }, forKey: WorkspaceSkillApproval.defaultsKey)
        }

        let matched = SkillCatalog.instructionContext(for: "unique activate \(nonce)", workspacePath: root.path)
        #expect(matched.activatedIDs == [activated])
        #expect(matched.text.contains("Follow the localized workflow for \(activated)."))
        #expect(!matched.text.contains(listed))

        let noMatch = SkillCatalog.instructionContext(for: "No workflow requested \(nonce)", workspacePath: root.path)
        #expect(noMatch.activatedIDs.isEmpty)
        #expect(noMatch.text.contains(listed))
        #expect(!noMatch.text.contains("Follow the localized workflow"))

        let document = root.appendingPathComponent(".agents/skills/\(activated)/SKILL.md")
        try "Updated workspace instructions, not yet approved.".write(to: document, atomically: true, encoding: .utf8)
        #expect(SkillCatalog.instructionContext(
            for: "unique activate \(nonce)", workspacePath: root.path
        ).activatedIDs.isEmpty)
    }

    @Test func privateSpaceRecorderScopesMetricsAndDoesNotPersistContentOrEmptyRuns() async throws {
        let a = UUID()
        let b = UUID()
        let first = RunTraceRecorder.spaceUsage(spaceID: a)
        let second = RunTraceRecorder.spaceUsage(spaceID: b)
        let empty = RunTraceRecorder.spaceUsage(spaceID: a)
        let pathA = RunTraceStorage.spaceUsagePath(spaceID: a)
        let pathB = RunTraceStorage.spaceUsagePath(spaceID: b)
        defer {
            try? FileManager.default.removeItem(atPath: pathA)
            try? FileManager.default.removeItem(atPath: pathB)
        }
        let emptyURL = RunTraceStorage.traceFileURL(for: empty.runId, workspacePath: pathA)
        #expect(!FileManager.default.fileExists(atPath: emptyURL.path))
        empty.finish(status: "cancelled")
        #expect(!FileManager.default.fileExists(atPath: emptyURL.path))

        await withTaskGroup(of: Void.self) { group in
            for (recorder, id, other, skill, tokens) in [
                (first, a, b, "skill-a", 5), (second, b, a, "skill-b", 12)
            ] {
                group.addTask {
                    await RunTraceContext.$current.withValue(recorder) {
                        await Task.yield()
                        let manager = RunTraceManager.shared
                        manager.recordToolCall(
                            toolName: "test-local-tool", arguments: "private arguments", result: "private result"
                        )
                        manager.recordModelCall(model: "Local", prompt: "private routing", origin: .routingDecision)
                        manager.recordModelCall(
                            model: "Local", prompt: "private other Space", origin: .confirmedExecution,
                            attribution: .init(spaceID: other, activatedSkillIDs: ["other-skill"])
                        )
                        manager.recordModelCall(
                            model: "Local", prompt: "private Space prompt", tokenCounts: TokenCountInfo(totalTokens: tokens),
                            durationMs: 20, origin: .confirmedExecution,
                            attribution: .init(spaceID: id, activatedSkillIDs: [skill])
                        )
                        recorder.finish()
                    }
                }
            }
        }

        for (recorder, path, id, skill, tokens) in [
            (first, pathA, a, "skill-a", 5), (second, pathB, b, "skill-b", 12)
        ] {
            let local = RunTraceStorage.traceFileURL(for: recorder.runId, workspacePath: path)
            let global = RunTraceStorage.traceFileURL(for: recorder.runId)
            #expect(!FileManager.default.fileExists(atPath: global.path))
            let trace = try RunTraceStorage.loadTrace(from: local)
            #expect(trace.status == "completed")
            #expect(trace.events.count == 1)
            #expect(trace.events.first?.modelAttribution?.spaceID == id)
            #expect(trace.events.first?.modelAttribution?.activatedSkillIDs == [skill])
            #expect(trace.events.first?.tokenCounts?.totalTokens == tokens)
            #expect(!((try String(contentsOf: local, encoding: .utf8)).contains("private")))
        }
    }

    @Test @MainActor func privateContextDoesNotFollowHostedFallbackOrNetworkAliases() {
        let publicText = "Ordinary instructions"
        let privateText = publicText + "\nWorkspace skill and recalled Space context"
        for provider in ModelProvider.allCases {
            let selected = ProviderFallbackExecutor.instructionsForAttempt(
                provider: provider, local: privateText, hosted: publicText
            )
            let local = provider == .appleOnDevice || provider == .fmCLI
            #expect(selected == (local ? privateText : publicText))
            let candidates = AgentRequestRouter.privateSpaceCandidates(preferred: provider)
            #expect(candidates.map(\.provider) == [provider == .fmCLI ? .fmCLI : .appleOnDevice])
        }
    }

    @Test @MainActor func hostedBotPersonaDoesNotInheritDurableMemoryOrAnUnclassifiedBaseline() {
        let bot = BotProfile(name: "Reviewer", title: "Code review", descriptionText: "Check the diff.", memory: "Private remembered detail.")
        let publicPersona = bot.hostedSystemInstructions
        let hosted = AgentPrecedenceResolver.resolve(
            bot: bot, globalInstructions: publicPersona, globalProvider: .cloudGemini, includeBotMemory: false
        )
        #expect(hosted.effectiveInstructions.contains("Check the diff."))
        #expect(!hosted.effectiveInstructions.contains(bot.memory))
        #expect(bot.systemInstructions.contains(bot.memory))
        #expect(ProviderFallbackExecutor.instructionsForAttempt(provider: .cloudGemini, local: bot.systemInstructions, hosted: nil).isEmpty)
        let history = [
            ChatMessage(role: .system, content: "Local-only compacted context"),
            ChatMessage(role: .user, content: "Please review the diff.")
        ]
        #expect(ProviderFallbackExecutor.historyForAttempt(provider: .cloudGemini, history: history).map(\.role) == [.user])
        #expect(ProviderFallbackExecutor.historyForAttempt(provider: .appleOnDevice, history: history).map(\.role) == [.system, .user])
    }

    @Test @MainActor func nativeSkillReceiptRequiresTheSubmittedContext() {
        let base = "Apex local instructions"
        let skillBlock = "## Activated skill: Release Notes\nSummarize changes in release notes."
        let configured = base + "\n\n" + skillBlock

        for (instructions, toolsDisabled, forwarded) in [
            (configured, true, false), (configured, false, true), ("Different instructions " + skillBlock, false, false)
        ] {
            let receipt = RunTraceSkillReceipt(expectedBlock: skillBlock)
            RunTraceSkillReceipt.$current.withValue(receipt) {
                let actual = NativeAppleEngine.submittedSemanticContext(
                    instructions: instructions, baseInstructions: base, explicitlyNoTools: toolsDisabled
                )
                RunTraceSkillReceipt.noteSentContext(actual)
            }
            #expect(receipt.didForwardBlock == forwarded)
        }
    }

    @Test func delegatedRequestsInheritOnlyTheirTaskLocalOwningSpace() async throws {
        let id = UUID()
        let other = UUID()
        let recorder = RunTraceRecorder.spaceUsage(spaceID: id)
        let path = RunTraceStorage.spaceUsagePath(spaceID: id)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let delegated = DelegateTaskTool.delegatedRequest(agentType: .developer, prompt: "Local task")
        #expect(delegated.spaceID == nil)
        await RunTraceContext.$current.withValue(recorder) {
            await Task.yield()
            let request = DelegateTaskTool.delegatedRequest(agentType: .developer, prompt: "Local task")
            #expect(request.spaceID == id)
            #expect(request.prompt == "Local task")
            #expect(request.toolCallingMode == .auto)

            for spaceID in [Optional(other), request.spaceID] {
                RunTraceManager.shared.recordModelCall(
                    model: "Local", prompt: "Private text", tokenCounts: TokenCountInfo(totalTokens: 7),
                    origin: .confirmedExecution, attribution: .init(spaceID: spaceID, activatedSkillIDs: [])
                )
            }
            recorder.finish()
        }

        let receipt = RunTraceStorage.traceFileURL(for: recorder.runId, workspacePath: path)
        let trace = try RunTraceStorage.loadTrace(from: receipt)
        #expect(trace.events.count == 1)
        #expect(trace.events.first?.modelAttribution?.spaceID == id)
        #expect(trace.events.first?.tokenCounts?.totalTokens == 7)
        #expect(!(try String(contentsOf: receipt, encoding: .utf8)).contains("Private text"))
        #expect(!FileManager.default.fileExists(atPath: RunTraceStorage.traceFileURL(for: recorder.runId).path))
    }

    @Test func partitionsSkillsWithoutDoubleCountingAndStripsAttributionFromGlobalMirror() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let a = UUID()
        let b = UUID()
        let trace = RunTrace(events: [
            .modelCall(sequence: 1, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 23),
                       durationMs: 15, origin: .confirmedExecution,
                       attribution: .init(spaceID: a, activatedSkillIDs: ["skill-two", "skill-one", "skill-one"])),
            .modelCall(sequence: 2, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 2),
                       durationMs: 25, origin: .confirmedExecution,
                       attribution: .init(spaceID: b, activatedSkillIDs: ["skill-one", "skill-two"])),
            .modelCall(sequence: 3, model: "Local", prompt: "", tokenCounts: TokenCountInfo(totalTokens: 6),
                       origin: .confirmedExecution, attribution: .init(activatedSkillIDs: [])),
            .modelCall(sequence: 4, model: "Legacy", prompt: "", origin: .confirmedExecution)
        ])
        let global = RunTraceStorage.traceFileURL(for: trace.id)
        defer {
            try? FileManager.default.removeItem(at: workspace)
            try? FileManager.default.removeItem(at: global)
        }
        try RunTraceStorage.saveTrace(trace, workspacePath: workspace.path)
        let localURL = RunTraceStorage.traceFileURL(for: trace.id, workspacePath: workspace.path)
        let local = RunTraceUsage(trace: try RunTraceStorage.loadTrace(from: localURL))
        let mirror = try RunTraceStorage.loadTrace(from: global)

        #expect(local.skillContextBreakdown.map(\.activatedSkillIDs) == [[], ["skill-one", "skill-two"], nil])
        #expect(local.skillContextBreakdown.map { $0.summary.callCount } == [1, 2, 1])
        #expect(local.skillContextBreakdown.map { $0.summary.totalReportedTokens } == [6, 25, nil])
        #expect(local.spaceBreakdown.first(where: { $0.spaceID == a })?.summary.totalReportedTokens == 23)
        #expect(local.spaceBreakdown.first(where: { $0.spaceID == b })?.summary.totalReportedTokens == 2)
        #expect(local.spaceBreakdown.first(where: { $0.spaceID == nil })?.summary.callCount == 2)
        #expect(mirror.events.allSatisfy { $0.modelAttribution == nil })
        #expect(RunTraceUsage(trace: mirror).summary == local.summary)
    }

    @Test func recordedCostRollsUpWithoutCountingRoutingOrMissingValues() throws {
        let a = UUID()
        let b = UUID()
        let estimate = try #require(Decimal(string: "0.001875"))
        let trace = RunTrace(events: [
            .modelCall(sequence: 1, model: "Local", prompt: "", costEstimateUSD: .zero,
                       origin: .confirmedExecution, attribution: .init(spaceID: a, activatedSkillIDs: ["code", "review"])),
            .modelCall(sequence: 2, model: "Recorded model", prompt: "", costEstimateUSD: estimate,
                       origin: .confirmedExecution, attribution: .init(spaceID: a, activatedSkillIDs: ["review", "code"])),
            .modelCall(sequence: 3, model: "Recorded model", prompt: "",
                       origin: .confirmedExecution, attribution: .init(spaceID: b, activatedSkillIDs: ["review"])),
            .modelCall(sequence: 4, model: "Recorded model", prompt: "", costEstimateUSD: Decimal(100),
                       origin: .routingDecision),
            .modelCall(sequence: 5, model: "Historical", prompt: "", costEstimateUSD: Decimal(200))
        ])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let global = RunTraceStorage.traceFileURL(for: trace.id)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: global)
        }
        try RunTraceStorage.saveTrace(trace, workspacePath: folder.path)
        let persisted = try RunTraceStorage.loadTrace(for: trace.id, workspacePath: folder.path)
        let usage = RunTraceUsage(trace: try #require(persisted))

        #expect(usage.summary.callCount == 3)
        #expect(usage.summary.costEstimateCallCount == 2)
        #expect(usage.summary.totalCostEstimateUSD == estimate)
        #expect(usage.summary.hasPartialCostTotal)
        #expect(usage.unclassifiedModelEventCount == 1)
        #expect(usage.modelBreakdown.first { $0.recordedLabel == "Local" }?.summary.totalCostEstimateUSD == .zero)
        #expect(usage.modelBreakdown.first { $0.recordedLabel == "Recorded model" }?.summary.hasPartialCostTotal == true)
        #expect(usage.spaceBreakdown.first { $0.spaceID == a }?.summary.totalCostEstimateUSD == estimate)
        #expect(usage.spaceBreakdown.first { $0.spaceID == b }?.summary.totalCostEstimateUSD == nil)
        #expect(usage.skillContextBreakdown.first { $0.activatedSkillIDs == ["code", "review"] }?.summary.totalCostEstimateUSD == estimate)
        #expect(usage.skillContextBreakdown.first { $0.activatedSkillIDs == ["review"] }?.summary.costEstimateCallCount == 0)
    }

    @Test func legacyAndInvalidCostAreUnavailableButRecordedZeroIsNot() throws {
        let legacy = RunTraceEvent.modelCall(sequence: 1, model: "Local", prompt: "", origin: .confirmedExecution)
        let serialized = try JSONEncoder().encode(legacy)
        let json = try #require(JSONSerialization.jsonObject(with: serialized) as? [String: Any])
        #expect(json["modelCostEstimateUSD"] == nil)
        let decoded = try JSONDecoder().decode(RunTraceEvent.self, from: serialized)
        let invalid = RunTraceEvent.modelCall(sequence: 2, model: "Unknown", prompt: "",
                                              costEstimateUSD: Decimal(-1), origin: .confirmedExecution)
        let unavailable = RunTraceUsage(trace: RunTrace(events: [decoded, invalid]))
        #expect(unavailable.summary.costEstimateCallCount == 0)
        #expect(unavailable.summary.totalCostEstimateUSD == nil)
        #expect(!unavailable.summary.hasPartialCostTotal)

        let measured = RunTraceEvent.modelCall(sequence: 1, model: "Local", prompt: "",
                                               costEstimateUSD: .zero, origin: .confirmedExecution)
        let zero = RunTraceUsage(trace: RunTrace(events: [measured]))
        #expect(zero.summary.costEstimateCallCount == 1)
        #expect(zero.summary.totalCostEstimateUSD == .zero)
        #expect(!zero.summary.hasPartialCostTotal)
        #expect(zero.summary.tokenCallCount == 0)
    }

    @Test @MainActor
    func knownOnDeviceCostPersistsInPrivateSpaceWithoutPromptOrGlobalMirror() throws {
        let estimate = ProviderFallbackExecutor.recordableOnDeviceCost(
            provider: .appleOnDevice, usesDedicatedNativeSession: true
        )
        #expect(estimate == .zero)
        #expect(ProviderFallbackExecutor.recordableOnDeviceCost(
            provider: .fmCLI, usesDedicatedNativeSession: false) == .zero)
        #expect(ProviderFallbackExecutor.recordableOnDeviceCost(
            provider: .appleOnDevice, usesDedicatedNativeSession: false) == nil)
        for provider in ModelProvider.allCases where provider != .appleOnDevice && provider != .fmCLI {
            #expect(ProviderFallbackExecutor.recordableOnDeviceCost(
                provider: provider, usesDedicatedNativeSession: false) == nil)
        }

        let id = UUID()
        let recorder = RunTraceRecorder.spaceUsage(spaceID: id)
        let path = RunTraceStorage.spaceUsagePath(spaceID: id)
        defer { try? FileManager.default.removeItem(atPath: path) }

        RunTraceContext.$current.withValue(recorder) {
            RunTraceManager.shared.recordModelCall(
                model: "On device", prompt: "fixture-private-prompt",
                costEstimateUSD: estimate, origin: .confirmedExecution,
                attribution: .init(spaceID: id, activatedSkillIDs: ["review"])
            )
            recorder.finish()
        }
        let local = RunTraceStorage.traceFileURL(for: recorder.runId, workspacePath: path)
        let trace = try RunTraceStorage.loadTrace(from: local)
        #expect(trace.events.count == 1)
        #expect(RunTraceUsage(trace: trace).summary.totalCostEstimateUSD == .zero)
        #expect(RunTraceUsage(trace: trace).summary.tokenCallCount == 0)
        #expect(!(try String(contentsOf: local, encoding: .utf8)).contains("fixture-private-prompt"))
        #expect(!FileManager.default.fileExists(atPath: RunTraceStorage.traceFileURL(for: recorder.runId).path))
    }

}

/// Exercises the on-disk store and the executor's real provider instruction boundary.
struct CuratedSpaceKnowledgeTests {
    private func testDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func factURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("space-\(id.uuidString.lowercased()).txt")
    }

    @Test @MainActor func localAgentsShareFactsOnlyInTheirOwningSpace() throws {
        let directory = try testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let alpha = SpaceModel(name: "Alpha")
        let beta = SpaceModel(name: "Beta")
        let planner = BotProfile(name: "Planner", title: "Planning", descriptionText: "Plan the rollout.")
        let reviewer = BotProfile(name: "Reviewer", title: "Review", descriptionText: "Review the release.")
        let global = "Our desk clock uses Central time."
        let alphaOnly = "The Alpha codename is Juniper."
        try Data((global + "\n").utf8).write(to: directory.appendingPathComponent("app.txt"), options: .atomic)
        try Data(alphaOnly.utf8).write(to: factURL(alpha.id, in: directory), options: .atomic)

        let turns: [(BotProfile, SpaceModel, ModelProvider, Bool)] = [
            (planner, alpha, .appleOnDevice, true),
            (reviewer, alpha, .appleOnDevice, true),
            (planner, beta, .appleOnDevice, false),
            (reviewer, beta, .fmCLI, false)
        ]
        for (bot, space, provider, sharesAlpha) in turns {
            let facts = CuratedSpaceKnowledge.load(for: space.id, from: directory)
            let instructions = ProviderFallbackExecutor.instructionsForAttempt(
                provider: provider, local: bot.systemInstructions, hosted: bot.hostedSystemInstructions,
                curatedKnowledge: facts
            )
            #expect(instructions.hasPrefix(bot.systemInstructions))
            #expect(instructions.contains("App-wide fact: " + global))
            #expect(instructions.contains("Current Space fact: " + (sharesAlpha ? alphaOnly : "UNAVAILABLE")))
            #expect(instructions.contains(alphaOnly) == sharesAlpha)
        }
        #expect(ProviderFallbackExecutor.instructionsForAttempt(
            provider: .appleOnDevice, local: "Unscoped turn", hosted: nil
        ) == "Unscoped turn")
    }

    @Test @MainActor func curatedFactsAreExcludedFromEveryOtherProvider() throws {
        let directory = try testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try Data("Global fact".utf8).write(to: directory.appendingPathComponent("app.txt"))
        try Data("Space fact".utf8).write(to: factURL(id, in: directory))
        let facts = CuratedSpaceKnowledge.load(for: id, from: directory)
        let reference = try #require(facts.referenceBlock)
        #expect(reference.contains("Global fact"))
        #expect(reference.contains("Space fact"))
        for provider in ModelProvider.allCases where provider != .appleOnDevice && provider != .fmCLI {
            #expect(ProviderFallbackExecutor.instructionsForAttempt(
                provider: provider, local: "Local instructions", hosted: "Hosted persona", curatedKnowledge: facts
            ) == "Hosted persona")
            #expect(ProviderFallbackExecutor.instructionsForAttempt(
                provider: provider, local: "Local instructions", hosted: nil, curatedKnowledge: facts
            ).isEmpty)
        }
    }

    @Test @MainActor func nativeToolFreeSessionCarriesOnlyScopedFactsWithoutTools() throws {
        let directory = try testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let alpha = UUID()
        try Data("App timezone is Central.".utf8).write(to: directory.appendingPathComponent("app.txt"))
        try Data("Alpha release codename is Juniper.".utf8).write(to: factURL(alpha, in: directory))
        let orchestrator = AgentOrchestrator()
        for (id, inAlpha) in [(alpha, true), (UUID(), false)] {
            let knowledge = CuratedSpaceKnowledge.load(for: id, from: directory)
            let engine = try #require(ModelRegistry.engine(
                for: .appleOnDevice, customSessionCarriesInstructions: true,
                curatedKnowledge: knowledge, orchestrator: orchestrator
            ) as? NativeAppleEngine)
            let session = engine.makeToolFreeSession()
            let entries = Array(session.transcript)
            #expect(entries.count == 1)
            guard case .instructions(let instructions) = try #require(entries.first) else {
                Issue.record("Tool-free session must contain a real Foundation Models instruction entry")
                return
            }
            #expect(instructions.toolDefinitions.isEmpty)
            let text = instructions.segments.compactMap { segment in
                if case .text(let text) = segment { return text.content }
                return nil
            }.joined()
            #expect(text.contains("App-wide fact: App timezone is Central."))
            #expect(text.contains("Current Space fact: Alpha release codename is Juniper.") == inAlpha)
            #expect(text.contains("Current Space fact: UNAVAILABLE") == !inAlpha)
            #expect(text.contains("Do not infer it from a Space display name"))
        }
        let hosted = try #require(ModelRegistry.engine(
            for: .applePCC, curatedKnowledge: .load(for: alpha, from: directory), orchestrator: orchestrator
        ) as? NativeAppleEngine)
        #expect(hosted.curatedKnowledge.referenceBlock == nil)
    }

    @Test @MainActor func fmToolFreeProcessCarriesFactsAndDropsOrdinaryInstructions() throws {
        let directory = try testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let alpha = UUID()
        try Data("App timezone is Central.".utf8).write(to: directory.appendingPathComponent("app.txt"))
        try Data("Alpha release codename is Juniper.".utf8).write(to: factURL(alpha, in: directory))
        let orchestrator = AgentOrchestrator()
        let scope = CuratedSpaceKnowledge.load(for: alpha, from: directory)
        let engine = try #require(ModelRegistry.engine(
            for: .fmCLI, curatedKnowledge: scope, orchestrator: orchestrator
        ) as? FMCLIAgentEngine)
        let ordinary = "Ordinary system instructions must not survive the tool-free branch."
        let reference = try #require(scope.referenceBlock)
        for (prompt, mode) in [
            ("Without tools, what is our codename?", AgentToolCallingMode.auto),
            ("Read the README and report the release codename.", AgentToolCallingMode.disabled)
        ] {
            let process = engine.makeProcess(
                prompt: prompt, hasAttachments: false, instructions: ordinary, toolCallingMode: mode
            )
            #expect(process.executableURL?.path == "/usr/bin/fm")
            #expect(process.arguments == ["respond", "--model", "system", "--no-stream", "--instructions", reference, prompt])
        }
        let unscoped = try #require(ModelRegistry.engine(for: .fmCLI, orchestrator: orchestrator) as? FMCLIAgentEngine)
        let process = unscoped.makeProcess(
            prompt: "Without tools, answer the question.", hasAttachments: false, instructions: ordinary, toolCallingMode: .auto
        )
        #expect(process.arguments == ["respond", "--model", "system", "--no-stream", "Without tools, answer the question."])
    }

    @Test func malformedOversizedAndLinkedFilesCannotBecomeFacts() throws {
        let directory = try testDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let app = directory.appendingPathComponent("app.txt")
        let space = factURL(id, in: directory)
        try Data("Other Space fact".utf8).write(to: app)
        try FileManager.default.createSymbolicLink(at: space, withDestinationURL: app)
        #expect(CuratedSpaceKnowledge.load(for: id, from: directory).referenceBlock?.contains("Current Space fact: UNAVAILABLE") == true)
        try FileManager.default.removeItem(at: space)
        try FileManager.default.linkItem(at: app, to: space)
        #expect(CuratedSpaceKnowledge.load(for: id, from: directory).referenceBlock?.contains("App-wide fact: UNAVAILABLE") == true)
        try FileManager.default.removeItem(at: space)

        for rejected in [
            Data(repeating: 0x41, count: CuratedSpaceKnowledge.maximumFactBytes + 1),
            Data([0xc0, 0xaf]), Data(" ".utf8), Data("two\nlines".utf8), Data("ab\u{2028}cd".utf8)
        ] {
            try rejected.write(to: space, options: .atomic)
            let block = try #require(CuratedSpaceKnowledge.load(for: id, from: directory).referenceBlock)
            #expect(block.contains("Current Space fact: UNAVAILABLE"))
        }
        try Data("New single-line fact".utf8).write(to: space, options: .atomic)
        #expect(CuratedSpaceKnowledge.load(for: id, from: directory).referenceBlock?.contains("New single-line fact") == true)
        try FileManager.default.removeItem(at: space)
        #expect(CuratedSpaceKnowledge.load(for: id, from: directory).referenceBlock?.contains("Current Space fact: UNAVAILABLE") == true)
    }
}

struct SpaceDailyRunTraceUsageTests {
    private func traceDirectory(at root: URL, spaceID: UUID) -> URL {
        root.appendingPathComponent(spaceID.uuidString).appendingPathComponent(".apex/traces")
    }

    private func write(
        _ trace: RunTrace, spaceID: UUID, root: URL, modificationDate: Date = Date()
    ) throws -> URL {
        let directory = traceDirectory(at: root, spaceID: spaceID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(trace.id + ".json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(trace).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: file.path)
        return file
    }

    private func call(
        _ timestamp: Date, spaceID: UUID, model: String = "Apple on-device",
        skills: [String] = [], cost: Decimal? = nil, tokens: TokenCountInfo? = nil,
        latency: Double? = nil, origin: ModelCallOrigin? = .confirmedExecution
    ) -> RunTraceEvent {
        RunTraceEvent(
            sequence: 1, timestamp: timestamp, kind: .modelCall, model: model, tokenCounts: tokens,
            durationMs: latency, modelCostEstimateUSD: cost, modelCallOrigin: origin,
            modelAttribution: .init(spaceID: spaceID, activatedSkillIDs: skills)
        )
    }

    @Test func rollsUpConfirmedCallsAcrossRunsByLocalDayAndExactSkills() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = UUID()
        let other = UUID()
        let formatter = ISO8601DateFormatter()
        let now = try #require(formatter.date(from: "2026-12-08T19:00:00Z"))
        let midnight = try #require(formatter.date(from: "2026-12-08T06:00:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        let second = midnight.addingTimeInterval(60)

        _ = try write(RunTrace(id: "cross-midnight", events: [
            call(midnight.addingTimeInterval(-1), spaceID: first, cost: 99),
            call(midnight, spaceID: first, skills: ["zulu", "alpha", "alpha"], cost: 0,
                 tokens: .init(promptTokens: 0, completionTokens: 0), latency: 0),
            call(second, spaceID: first, cost: 99, origin: .routingDecision),
            call(second, spaceID: first, cost: 99, origin: nil),
            call(second, spaceID: other, cost: 99)
        ]), spaceID: first, root: folder)
        _ = try write(RunTrace(id: "second", events: [
            call(second, spaceID: first, skills: ["alpha", "zulu"], latency: 40),
            call(second, spaceID: first, model: "System fm", skills: ["alpha"],
                 tokens: .init(promptTokens: 3, completionTokens: 4)),
            call(now.addingTimeInterval(1), spaceID: first, cost: 99)
        ]), spaceID: first, root: folder)
        _ = try write(RunTrace(id: "another-space", events: [
            call(second, spaceID: other, cost: 99)
        ]), spaceID: other, root: folder)

        let daily = SpaceDailyRunTraceUsage.load(spaceID: first, now: now, calendar: calendar, root: folder)
        #expect(daily.sampledTraceCount == 2)
        #expect(daily.contributingRunCount == 2)
        #expect(daily.skippedTraceCount == 0)
        #expect(daily.usage.summary.callCount == 3)
        #expect(daily.usage.summary.totalCostEstimateUSD == 0)
        #expect(daily.usage.summary.costEstimateCallCount == 1)
        #expect(daily.usage.summary.hasPartialCostTotal)
        #expect(daily.usage.summary.totalReportedTokens == 7)
        #expect(daily.usage.summary.tokenCallCount == 2)
        #expect(daily.usage.summary.averageCallLatencyMilliseconds == 20)
        #expect(daily.usage.summary.latencyCallCount == 2)
        #expect(daily.usage.modelBreakdown.map(\.recordedLabel) == ["Apple on-device", "System fm"])
        #expect(daily.usage.skillContextBreakdown.map(\.activatedSkillIDs) == [["alpha"], ["alpha", "zulu"]])
        #expect(daily.usage.skillContextBreakdown.map { $0.summary.callCount } == [1, 2])
        #expect(daily.usage.skillContextBreakdown.first?.summary.totalCostEstimateUSD == nil)
    }

    @Test func neverReadsAnotherSpaceThroughLinkedFilesOrLinkedDirectories() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = UUID()
        let other = UUID()
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3_600)
        let foreign = try write(RunTrace(id: "foreign", events: [
            call(now.addingTimeInterval(-5), spaceID: first, cost: 99)
        ]), spaceID: other, root: folder)
        let own = try write(RunTrace(id: "own", events: [
            call(now.addingTimeInterval(-5), spaceID: first, cost: 0)
        ]), spaceID: first, root: folder)
        let manager = FileManager.default
        let directory = own.deletingLastPathComponent()
        try manager.createSymbolicLink(at: directory.appendingPathComponent(foreign.lastPathComponent), withDestinationURL: foreign)
        let hardLinkSource = try write(RunTrace(id: "hard", events: [
            call(now.addingTimeInterval(-5), spaceID: first, cost: 99)
        ]), spaceID: other, root: folder)
        try manager.linkItem(at: hardLinkSource, to: directory.appendingPathComponent("hard.json"))
        try Data(repeating: 65, count: SpaceDailyRunTraceUsage.traceByteLimit + 1)
            .write(to: directory.appendingPathComponent("oversized.json"))

        let daily = SpaceDailyRunTraceUsage.load(spaceID: first, now: now, root: folder)
        #expect(daily.sampledTraceCount == 4)
        #expect(daily.skippedTraceCount == 3)
        #expect(daily.usage.summary.callCount == 1)
        #expect(daily.usage.summary.totalCostEstimateUSD == 0)

        // Simulate replacing the selected Space's whole trace directory with a symlink.
        try manager.moveItem(at: directory, to: directory.deletingLastPathComponent().appendingPathComponent("archived"))
        try manager.createSymbolicLink(at: directory, withDestinationURL: foreign.deletingLastPathComponent())
        let rejected = SpaceDailyRunTraceUsage.load(spaceID: first, now: now, root: folder)
        #expect(rejected.sampledTraceCount == 0)
        #expect(rejected.usage.summary.callCount == 0)
        #expect(rejected.usage.summary.totalCostEstimateUSD == nil)
    }

    @Test func countsBothOccurrencesOfTheRepeatedHourOnTheLocalFallBackDay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = UUID()
        let format = ISO8601DateFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        let beforeDay = try #require(format.date(from: "2026-11-01T04:59:59Z"))
        let firstOneThirty = try #require(format.date(from: "2026-11-01T06:30:00Z"))
        let secondOneThirty = try #require(format.date(from: "2026-11-01T07:30:00Z"))
        let now = try #require(format.date(from: "2026-11-02T05:59:59Z"))
        _ = try write(RunTrace(id: "fall-back", events: [
            call(beforeDay, spaceID: space, cost: 99),
            call(firstOneThirty, spaceID: space, cost: 0),
            call(secondOneThirty, spaceID: space, cost: 0),
            call(now, spaceID: space, cost: 0)
        ]), spaceID: space, root: folder)
        let daily = SpaceDailyRunTraceUsage.load(spaceID: space, now: now, calendar: calendar, root: folder)
        #expect(daily.dayStart == beforeDay.addingTimeInterval(1))
        #expect(daily.usage.summary.callCount == 3)
        #expect(daily.usage.summary.totalCostEstimateUSD == 0)
    }

    @Test func makesTheLatest100TraceFileLimitVisible() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spaceID = UUID()
        let now = Date()
        let eventTime = now.addingTimeInterval(-10)
        let today = Calendar.current.startOfDay(for: now)
        // Use noon on the same day, independent of when the test runs.
        let measurement = today.addingTimeInterval(12 * 3_600)
        let readTime = measurement.addingTimeInterval(60)
        for i in 0...SpaceDailyRunTraceUsage.traceLimit {
            _ = try write(
                RunTrace(id: "file-\(i)", events: [call(measurement, spaceID: spaceID, cost: i == 0 ? 99 : 0)]),
                spaceID: spaceID, root: folder, modificationDate: eventTime.addingTimeInterval(Double(i))
            )
        }
        let daily = SpaceDailyRunTraceUsage.load(spaceID: spaceID, now: readTime, root: folder)
        #expect(daily.hitTraceLimit)
        #expect(daily.sampledTraceCount == 100)
        #expect(daily.contributingRunCount == 100)
        #expect(daily.usage.summary.callCount == 100)
        #expect(daily.usage.summary.totalCostEstimateUSD == 0)
    }
}

struct SpaceDailyCostAlertTests {
    private func isolatedStore() throws -> SpaceDailyCostAlertStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        return SpaceDailyCostAlertStore(root: root, calendar: calendar)
    }

    private func record(
        _ recorder: RunTraceRecorder, space: UUID, at date: Date, cost: Decimal?,
        origin: ModelCallOrigin? = .confirmedExecution
    ) {
        recorder.appendEvent { sequence in
            RunTraceEvent(
                sequence: sequence, timestamp: date, kind: .modelCall, model: "Local fixture",
                modelCostEstimateUSD: cost, modelCallOrigin: origin,
                modelAttribution: .init(spaceID: space, activatedSkillIDs: [])
            )
        }
    }

    private func alertDirectory(_ store: SpaceDailyCostAlertStore, _ spaceID: UUID) -> URL {
        store.root.appendingPathComponent(spaceID.uuidString).appendingPathComponent(".apex/daily-cost-alerts")
    }

    @Test func persistedPositiveIsClaimedOnceAcrossConcurrentRunsAndReopen() async throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let other = UUID()
        let now = Date(timeIntervalSince1970: 1_800_014_400)
        await withTaskGroup(of: Void.self) { group in
            for amount in [Decimal(1), Decimal(2), Decimal(3), Decimal(4)] {
                group.addTask {
                    let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
                    record(recorder, space: space, at: now, cost: amount)
                    recorder.finish()
                }
            }
        }
        let reopened = SpaceDailyCostAlertStore(root: store.root, calendar: store.calendar)
        let found = try #require(reopened.load(spaceID: space, now: now))
        #expect(found.spaceID == space)
        #expect(found.recordedAt == now)
        #expect([1, 2, 3, 4].map { Decimal($0) }.contains(found.estimateUSD))
        let markers = try FileManager.default.contentsOfDirectory(
            at: alertDirectory(store, space), includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        #expect(markers.count == 1)
        #expect(reopened.load(spaceID: other, now: now) == nil)

        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: reopened)
        record(recorder, space: space, at: now.addingTimeInterval(1), cost: 99)
        #expect(reopened.load(spaceID: space, now: now.addingTimeInterval(1)) == found)

        let otherRecorder = RunTraceRecorder.spaceUsage(spaceID: other, store: reopened)
        let execution = RunTraceContext.$current.withValue(otherRecorder) {
            RunTraceManager.shared.recordModelCall(
                model: "Local fixture", prompt: "Synthetic prompt, never stored in private usage",
                costEstimateUSD: 8, origin: .confirmedExecution,
                attribution: .init(spaceID: other, activatedSkillIDs: [])
            )
        }
        let written = try #require(execution)
        let otherAlert = try #require(reopened.load(spaceID: other, now: written.timestamp))
        #expect(otherAlert.estimateUSD == 8)
        #expect(otherAlert.recordedAt == written.timestamp)
        #expect(written.promptSummary == "")
        #expect(reopened.load(spaceID: space, now: now) == found)
    }

    @Test func zeroMissingNegativeInvalidRoutingAndWrongSpaceNeverAlert() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let now = Date()
        let data: [(Decimal?, ModelCallOrigin?, UUID)] = [
            (0, .confirmedExecution, space), (nil, .confirmedExecution, space), (-1, .confirmedExecution, space),
            (.nan, .confirmedExecution, space), (1, .routingDecision, space), (1, nil, space),
            (1, .confirmedExecution, UUID())
        ]
        for (cost, origin, eventSpace) in data {
            let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
            record(recorder, space: eventSpace, at: now, cost: cost, origin: origin)
            recorder.finish()
        }
        #expect(store.load(spaceID: space, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: alertDirectory(store, space).path))
    }

    @Test func localMidnightMakesIndependentClaimsAndPreservesOriginalTimestamp() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let midnight = try #require(store.calendar.date(from: .init(year: 2026, month: 12, day: 8)))
        let before = midnight.addingTimeInterval(-0.125)
        let after = midnight.addingTimeInterval(0.125)
        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
        record(recorder, space: space, at: before, cost: 1)
        #expect(store.load(spaceID: space, now: after) == nil)
        let first = try #require(store.load(spaceID: space, now: before))
        #expect(first.recordedAt == before)
        #expect(store.load(spaceID: space, now: before.addingTimeInterval(-1)) == nil)
        record(recorder, space: space, at: after, cost: 2)
        #expect(store.load(spaceID: space, now: after)?.recordedAt == after)
        #expect(store.load(spaceID: space, now: after)?.estimateUSD == 2)
        #expect(store.load(spaceID: space, now: before) == first)
    }

    @Test func failedTraceWriteNeverAlertsUntilTheEventIsActuallyPersisted() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
        let workspace = try #require(recorder.workspacePath)
        let traces = RunTraceStorage.traceDirectory(workspacePath: workspace)
        try FileManager.default.createDirectory(at: traces.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A regular file at the traces directory path forces a real filesystem write failure.
        try Data("block directory".utf8).write(to: traces)
        let now = Date()
        record(recorder, space: space, at: now, cost: 3)
        recorder.finish()
        #expect(store.load(spaceID: space, now: now) == nil)
        if FileManager.default.fileExists(atPath: alertDirectory(store, space).path) {
            let markers = try FileManager.default.contentsOfDirectory(
                at: alertDirectory(store, space), includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )
            #expect(markers.isEmpty)
        }

        try FileManager.default.removeItem(at: traces)
        recorder.finish()
        #expect(store.load(spaceID: space, now: now)?.estimateUSD == 3)
        let traceFile = RunTraceStorage.traceFileURL(for: recorder.runId, workspacePath: workspace)
        let trace = try RunTraceStorage.loadTrace(from: traceFile)
        #expect(trace.events.count == 1)

        // Even if a later trace fails, the first valid marker remains intact.
        let previous = try #require(store.load(spaceID: space, now: now))
        let blocked = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
        try FileManager.default.createDirectory(
            at: RunTraceStorage.traceFileURL(for: blocked.runId, workspacePath: workspace),
            withIntermediateDirectories: false
        )
        record(blocked, space: space, at: now, cost: 19)
        #expect(store.load(spaceID: space, now: now) == previous)
    }

    private enum Interrupted: Error, Equatable {
        case afterPrepare
        case afterTrace
    }

    @Test func preparedOnlyRecordIsNotAnAlertAndDoesNotBlockTheFirstLandedEvent() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let now = Date(timeIntervalSince1970: 1_800_014_400)
        let workspace = RunTraceStorage.spaceUsagePath(spaceID: space, root: store.root)
        let earlier = RunTrace(id: "prepared-only")
        // A previous snapshot of the same run must not satisfy the new event pointer.
        try RunTraceStorage.saveTrace(earlier, workspacePath: workspace, workspaceOnly: true)
        let event = RunTraceEvent(
            sequence: 1, timestamp: now, kind: .modelCall, modelCostEstimateUSD: 1,
            modelCallOrigin: .confirmedExecution, modelAttribution: .init(spaceID: space, activatedSkillIDs: [])
        )
        let intent = try #require(SpaceDailyCostAlertIntent(
            event: event, runID: earlier.id, spaceID: space, calendar: store.calendar
        ))
        #expect(throws: Interrupted.afterPrepare) {
            try store.persist([intent]) { throw Interrupted.afterPrepare }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: alertDirectory(store, space).path)
        #expect(names.contains("." + intent.alert.day + ".pending.json"))
        let reopened = SpaceDailyCostAlertStore(root: store.root, calendar: store.calendar)
        #expect(reopened.load(spaceID: space, now: now) == nil)

        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: reopened)
        record(recorder, space: space, at: now, cost: 2)
        #expect(reopened.load(spaceID: space, now: now)?.estimateUSD == 2)
    }

    @Test func landedTraceRecoversAFirstAlertBeforeLaterRunsCanClaimIt() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let other = UUID()
        let now = Date(timeIntervalSince1970: 1_800_014_400)
        let event = RunTraceEvent(
            sequence: 1, timestamp: now, kind: .modelCall, modelCostEstimateUSD: 3,
            modelCallOrigin: .confirmedExecution, modelAttribution: .init(spaceID: space, activatedSkillIDs: [])
        )
        let trace = RunTrace(id: "landed-before-claim", events: [event])
        let intent = try #require(SpaceDailyCostAlertIntent(
            event: event, runID: trace.id, spaceID: space, calendar: store.calendar
        ))
        #expect(throws: Interrupted.afterTrace) {
            try store.persist([intent]) {
                try RunTraceStorage.saveTrace(
                    trace, workspacePath: RunTraceStorage.spaceUsagePath(spaceID: space, root: store.root), workspaceOnly: true
                )
                throw Interrupted.afterTrace
            }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: alertDirectory(store, space).path)
        #expect(names.contains("." + intent.alert.day + ".pending.json"))
        #expect(!names.contains(intent.alert.day + ".json"))

        let reopened = SpaceDailyCostAlertStore(root: store.root, calendar: store.calendar)
        #expect(reopened.load(spaceID: other, now: now) == nil)
        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: reopened)
        record(recorder, space: space, at: now, cost: 5)
        #expect(reopened.load(spaceID: space, now: now)?.estimateUSD == 3)
        let markers = try FileManager.default.contentsOfDirectory(
            at: alertDirectory(store, space), includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        #expect(markers.count == 1)
    }

    @Test func timeZoneShiftPreservesDisplacedMarkerAndAdmitsTheNextLocalDayClaim() throws {
        let chicago = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: chicago.root) }
        var pacificCalendar = chicago.calendar
        pacificCalendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let pacific = SpaceDailyCostAlertStore(root: chicago.root, calendar: pacificCalendar)
        let space = UUID()
        let format = ISO8601DateFormatter()
        let firstTime = try #require(format.date(from: "2026-12-08T06:30:00Z"))
        let nextTime = try #require(format.date(from: "2026-12-08T09:00:00Z"))
        let first = RunTraceRecorder.spaceUsage(spaceID: space, store: chicago)
        record(first, space: space, at: firstTime, cost: 1)
        let firstMarker = try #require(chicago.load(spaceID: space, now: firstTime))
        #expect(pacific.load(spaceID: space, now: firstTime) == nil)
        #expect(pacific.load(spaceID: space, now: nextTime) == nil)
        let directory = alertDirectory(chicago, space)
        let marker = directory.appendingPathComponent(firstMarker.day + ".json")
        let original = try Data(contentsOf: marker)

        let next = RunTraceRecorder.spaceUsage(spaceID: space, store: pacific)
        record(next, space: space, at: nextTime, cost: 2)
        let visible = try #require(pacific.load(spaceID: space, now: nextTime))
        #expect(visible.recordedAt == nextTime)
        #expect(visible.estimateUSD == 2)
        let history = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".displaced-marker-") }
        #expect(history.count == 1)
        let archived = try #require(history.first)
        #expect(try Data(contentsOf: archived) == original)
    }

    @Test func sameRecorderReplacesOnlyItsDisplacedCachedIntentAfterATimeZoneShift() throws {
        let chicago = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: chicago.root) }
        let zone = OSAllocatedUnfairLock(initialState: chicago.calendar)
        let store = SpaceDailyCostAlertStore(root: chicago.root, currentCalendar: { zone.withLock { $0 } })
        let space = UUID()
        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
        let formatter = ISO8601DateFormatter()
        let firstTime = try #require(formatter.date(from: "2026-12-08T06:59:00Z"))
        let nextTime = firstTime.addingTimeInterval(120)

        record(recorder, space: space, at: firstTime, cost: 1)
        #expect(store.load(spaceID: space, now: firstTime)?.estimateUSD == 1)

        let denver = try #require(TimeZone(identifier: "America/Denver"))
        zone.withLock { $0.timeZone = denver }
        #expect(store.load(spaceID: space, now: nextTime) == nil)
        record(recorder, space: space, at: nextTime, cost: 2)
        let valid = try #require(store.load(spaceID: space, now: nextTime))
        #expect(valid.estimateUSD == 2)
        #expect(valid.recordedAt == nextTime)

        let later = nextTime.addingTimeInterval(60)
        record(recorder, space: space, at: later, cost: 3)
        #expect(store.load(spaceID: space, now: later) == valid)
        let trace = RunTraceStorage.traceFileURL(for: recorder.runId, workspacePath: recorder.workspacePath)
        #expect(try RunTraceStorage.loadTrace(from: trace).events.count == 3)
    }

    @Test func corruptMarkerDoesNotGetArchivedOrSafelyReplacedAfterTimeZoneChange() throws {
        let chicago = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: chicago.root) }
        var pacificCalendar = chicago.calendar
        pacificCalendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let pacific = SpaceDailyCostAlertStore(root: chicago.root, calendar: pacificCalendar)
        let space = UUID()
        let now = Date()
        let directory = alertDirectory(chicago, space)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let day = SpaceDailyCostAlert.dayKey(for: now, calendar: pacificCalendar)
        let marker = directory.appendingPathComponent(day + ".json")
        let corrupt = Data("{not an alert}".utf8)
        try corrupt.write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)

        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: pacific)
        record(recorder, space: space, at: now, cost: 3)
        #expect(pacific.load(spaceID: space, now: now) == nil)
        #expect(try Data(contentsOf: marker) == corrupt)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!names.contains(where: { $0.hasPrefix(".displaced-") }))
        let trace = RunTraceStorage.traceFileURL(for: recorder.runId, workspacePath: recorder.workspacePath)
        #expect(try RunTraceStorage.loadTrace(from: trace).events.count == 1)
    }

    @Test func linkedAlertDirectoryCannotRedirectReadsOrWrites() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let space = UUID()
        let target = store.root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let directory = alertDirectory(store, space)
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: target)
        let now = Date()
        let recorder = RunTraceRecorder.spaceUsage(spaceID: space, store: store)
        record(recorder, space: space, at: now, cost: 8)
        #expect(store.load(spaceID: space, now: now) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: RunTraceStorage.traceFileURL(
            for: recorder.runId, workspacePath: recorder.workspacePath
        ).path))
    }
}
