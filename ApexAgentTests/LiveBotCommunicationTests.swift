import Testing
import Foundation
import FoundationModels
@testable import ApexAgentCore

// MARK: - LIVE bot-to-bot communication (real-world verification)
//
// These tests exercise the PRODUCTION paths — BotManager routing,
// peer-approval gating, BotMessageSender, AgentEngine streaming against the
// real on-device Foundation Model — not mocks. They are skipped unless
// native macOS runner with downloaded model assets and an enabled live lane.
//
// Run for real-world verification:
//   APEX_LIVE_BOTS=1 swift test --filter LiveBotCommunicationTests
@MainActor
@Suite("LiveBotCommunicationTests", .serialized)
struct LiveBotCommunicationTests {

    /// Poll until the bot produced a finished assistant reply, or time out.
    private func waitForReply(
        _ session: BotSession,
        afterMessageCount baseline: Int,
        timeout: TimeInterval = 120
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let last = session.messages.last(where: { $0.role == .assistant }),
               session.messages.count > baseline,
               !last.isStreaming,
               !last.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return last.content
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        struct ReplyTimeout: Error {}
        throw ReplyTimeout()
    }

    @Test("specialist bot answers a direct hand-off through the live model",
          .enabled("Requires a dedicated live lane (APEX_LIVE_BOTS=1) with on-device Apple Intelligence assets") {
              ProcessInfo.processInfo.environment["APEX_LIVE_BOTS"] == "1"
          })
    func specialistAnswersDirectHandoff() async throws {
        try #require(SystemLanguageModel.default.availability == .available,
                     "The enabled live lane needs a working on-device Apple Intelligence model.")
        let manager = BotManager(orchestrator: AgentOrchestrator(), computer: Computer())
        let writer = manager.createBot(
            name: "Writer",
            title: "Copywriter",
            descriptionText: "You are terse. Always answer with exactly one short sentence.")
        let session = manager.session(for: writer)

        let baseline = session.messages.count
        manager.sendMessageTo(writer, text: "Confirm you received this hand-off by saying READY.")

        let reply = try await waitForReply(session, afterMessageCount: baseline)
        #expect(!reply.isEmpty)
        #expect(!reply.contains("⚠️"))          // engine errors surface as ⚠️
        #expect(reply.lowercased().contains("ready"))
    }

    @Test("peer-gated chief hand-off unblocks after approval and gets a reply",
          .enabled("Requires a dedicated live lane (APEX_LIVE_BOTS=1) with on-device Apple Intelligence assets") {
              ProcessInfo.processInfo.environment["APEX_LIVE_BOTS"] == "1"
          })
    func peerGatedHandoffUnblocksAfterApproval() async throws {
        try #require(SystemLanguageModel.default.availability == .available,
                     "The enabled live lane needs a working on-device Apple Intelligence model.")
        let manager = BotManager(orchestrator: AgentOrchestrator(), computer: Computer())
        let chief = manager.createBot(name: "Chief", title: "Coordinator", descriptionText: "Coordinates work.")
        let researcher = manager.createBot(
            name: "Researcher",
            title: "Analyst",
            descriptionText: "You are terse. Always answer with exactly one short sentence.")

        // Chief (bot-initiated) contacts Researcher without a grant → held.
        guard case .blockedPendingCard(let requestId) =
            manager.peerDeliveryDecision(from: chief, to: researcher, message: "Are you online? Say ONLINE.") else {
            Issue.record("expected the first peer contact to be gated"); return
        }
        #expect(manager.session(for: chief).needsAttention)
        #expect(manager.session(for: researcher).messages.isEmpty)

        // Human approves (remembering the grant).
        #expect(manager.resolvePeerRequest(requestId: requestId, allow: true, remember: true))

        // Now deliver the held message through the real sender.
        let session = manager.session(for: researcher)
        let baseline = session.messages.count
        manager.sendMessageTo(researcher, text: "Are you online? Say ONLINE.")

        let reply = try await waitForReply(session, afterMessageCount: baseline)
        #expect(!reply.contains("⚠️"))
        #expect(reply.lowercased().contains("online"))

        // The grant must now cover future asks silently.
        #expect(manager.peerDeliveryDecision(from: chief, to: researcher, message: "again") == .deliver)
    }

    @Test("bot check: specialist agents verify readiness and report status through the live model",
          .enabled("Requires a dedicated live lane (APEX_LIVE_BOTS=1) with on-device Apple Intelligence assets") {
              ProcessInfo.processInfo.environment["APEX_LIVE_BOTS"] == "1"
          })
    func liveSpecialistBotReadinessCheck() async throws {
        try #require(SystemLanguageModel.default.availability == .available,
                     "The enabled live lane needs a working on-device Apple Intelligence model.")
        let orchestrator = AgentOrchestrator()
        let manager = BotManager(orchestrator: orchestrator, computer: Computer())
        let codex = manager.createBot(
            name: "Codex",
            title: "Developer Agent",
            descriptionText: "You are terse. Always answer with exactly one short sentence.")
        
        let codexSession = manager.session(for: codex)
        let codexBaseline = codexSession.messages.count
        manager.sendMessageTo(codex, text: "Confirm bot check readiness by saying READY.")
        let codexReply = try await waitForReply(codexSession, afterMessageCount: codexBaseline)
        #expect(!codexReply.isEmpty)
        #expect(!codexReply.contains("⚠️"))
        #expect(codexReply.lowercased().contains("ready"))

        let nexus = manager.createBot(
            name: "Nexus",
            title: "Executor Agent",
            descriptionText: "You are terse. Always answer with exactly one short sentence.")
        let nexusSession = manager.session(for: nexus)
        let nexusBaseline = nexusSession.messages.count
        manager.sendMessageTo(nexus, text: "Confirm bot check readiness by saying READY.")
        let nexusReply = try await waitForReply(nexusSession, afterMessageCount: nexusBaseline)
        #expect(!nexusReply.isEmpty)
        #expect(!nexusReply.contains("⚠️"))
        #expect(nexusReply.lowercased().contains("ready"))
    }

    @Test("two live Space agent turns resolve explicit curated facts without crossing Spaces",
          .enabled("Requires the isolated live Space lookup lane (APEX_LIVE_CURATED_KNOWLEDGE=1)") {
              ProcessInfo.processInfo.environment["APEX_LIVE_CURATED_KNOWLEDGE"] == "1"
          })
    func liveCuratedKnowledgeIsSharedOnlyWithinItsSpace() async throws {
        try #require(KeychainManager.isTestProcess)
        #expect(CuratedSpaceKnowledge.Lookup.addressedCommand(in: "@planner /curated app") == .app)
        #expect(CuratedSpaceKnowledge.Lookup.addressedCommand(in: "@planner /curated space") == .space)
        #expect(CuratedSpaceKnowledge.Lookup.addressedCommand(in: "@planner what is our Space badge?") == nil)
        #expect(CuratedSpaceKnowledge.Lookup.addressedCommand(in: "@planner quote /curated both") == nil)

        let files = FileManager.default
        let workspace = files.temporaryDirectory.appendingPathComponent("apex-live-knowledge-\(UUID())")
        try files.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: workspace) }
        let directory = ApexAgentStoragePaths.directory("curated-knowledge")
        // Deliberately refuse to overwrite an existing store, even in the test process.
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let orchestrator = AgentOrchestrator()
        let bots = BotManager(orchestrator: orchestrator)
        let spaces = SpaceManager(orchestrator: orchestrator, botManager: bots)
        let first = spaces.createSpace(
            name: "Synthetic First", workspacePath: workspace.appendingPathComponent("first").path,
            seedDefaults: false
        )
        let second = spaces.createSpace(
            name: "Synthetic Second", workspacePath: workspace.appendingPathComponent("second").path,
            seedDefaults: false
        )
        let ids = [first.id, second.id]
        // The production router resolves the explicit Space ID against the shared registry.
        SpaceManager.shared.spaces.append(contentsOf: [first, second])
        defer { SpaceManager.shared.spaces.removeAll { ids.contains($0.id) } }

        let global = "cobalt lantern"
        let scoped = "juniper compass"
        try Data("The app-wide badge is \(global).\n".utf8)
            .write(to: directory.appendingPathComponent("app.txt"), options: .atomic)
        try Data("The current Space badge is \(scoped).\n".utf8)
            .write(to: directory.appendingPathComponent("space-\(first.id.uuidString.lowercased()).txt"),
                   options: .atomic)

        let planner = BotProfile(name: "Planner", title: "Planner")
        let reviewer = BotProfile(name: "Reviewer", title: "Reviewer")
        for bot in [planner, reviewer] {
            bot.modelProvider = .appleOnDevice
            bots.session(for: bot).toolCallingMode = .disabled
        }

        // Each question starts in an empty channel. Reviewer cannot copy Planner's
        // reply; Planner's second Space uses the same identity but fresh context.
        for (space, name, bot, expectsScopedFact) in [
            (first, "planner-check", planner, true),
            (first, "reviewer-check", reviewer, true),
            (second, "isolation-check", planner, false)
        ] {
            let participant = spaces.addBotParticipant(to: space, bot: bot)
            let channel = spaces.addChannel(to: space, name: name)
            let trigger = SpaceMessage(
                senderParticipantId: UUID(), senderName: "Verifier", senderHandle: "verifier", senderKind: .human,
                content: "@\(participant.handle) /curated both",
                mentionedHandles: [participant.handle]
            )
            trigger.channel = channel
            channel.messages.append(trigger)
            await spaces.dispatchBotTurns(
                bots: [bot], in: space, channel: channel, triggerMessage: trigger, parallel: false
            )

            let replies = channel.messages.filter { $0.senderKind == .bot }
            try #require(replies.count == 1, "Expected exactly one live response in \(name).")
            let reply = try #require(replies.first)
            #expect(reply.senderParticipantId == participant.id)
            #expect(!reply.isStreaming)
            #expect(reply.mentionedHandles.isEmpty)
            let exactSpaceValue = expectsScopedFact ? "The current Space badge is \(scoped)." : "UNAVAILABLE"
            #expect(reply.content == "App-wide fact: The app-wide badge is \(global).\nCurrent Space fact: \(exactSpaceValue)")
            let words = reply.content.lowercased().split { !$0.isLetter }.joined(separator: " ")
            #expect(words.contains(global), "Missing app-wide fact in \(name): \(reply.content)")
            #expect(words.contains(scoped) == expectsScopedFact, "Wrong Space fact in \(name): \(reply.content)")
            if !expectsScopedFact {
                #expect(words.split(separator: " ").contains("unavailable"))
            }
        }
    }

    @Test("system check: executor agent executes shell check through real PTYSession without stalls")
    func liveSystemToolCheck() async throws {
        let pty = try await PTYSession()
        defer { pty.cleanup() }
        
        let swVers = try await pty.runCommand("sw_vers")
        #expect(swVers.contains("macOS") || swVers.contains("ProductName"))
        
        let uptime = try await pty.runCommand("uptime")
        #expect(uptime.contains("up") || uptime.contains("load"))
    }
}
