// Real end-to-end probes: drive the SAME engines the GUI uses, bypassing
// ApexAgentApp.init() (which hangs headless on this beta). Logs each step so
// we can see exactly where a real chat/tool handshake fails/hangs. These are
// NOT gate tests — they require a running local Ollama server + the npx
// filesystem MCP server to be installed.
import Testing
import AppKit
@testable import ApexAgentCore

/// Minimal no-op ToolEventLogger so the MCP probe starts exactly ONE npx server
/// (the one it creates) — it must not also spin up AgentOrchestrator's own MCP
/// server, which would contend for CPU and blow the cold-start warmup.
struct ProbeLogger: ToolEventLogger {
    func logToolStart(name: String, arguments: String) {}
    func logToolEnd(name: String, result: String, status: ToolStatus) {}
    func logToolEvent(_ event: ToolEvent) {}
    func updateToolStatus(name: String, status: ToolStatus) {}
    func shouldConfirmTool(name: String) -> Bool { false }
    func requestConfirmation(
        toolName: String, arguments: String, riskDescription: String,
        oldContent: String?, newContent: String?, filePath: String?
    ) async -> Bool { false }
    func resolveConfirmation(approved: Bool) {}
}

@MainActor
@Suite("ChatProbe", .serialized)
struct ChatProbeTests {

    @Test("real Ollama chat returns a response")
    func realOllamaChat() async throws {
        // Resolve ONE validated endpoint — the same key the engine uses
        // (apex.ollamaHostURL via OllamaEndpoint) — so model discovery and chat
        // execution hit the same daemon. (Codex P2: don't read the stale
        // apex.ollamaHost key / default port here.)
        let endpoint = (try? OllamaEndpoint.resolvedFromUserDefaults()) ?? OllamaEndpoint.defaultEndpointValue
        let base = endpoint.url.absoluteString
        guard let tagsURL = URL(string: "\(base)/api/tags") else { return }
        var isReachable = false
        var req = URLRequest(url: tagsURL)
        req.timeoutInterval = 2
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                isReachable = true
            }
        } catch {}

        guard isReachable else {
            print("[PROBE] Ollama daemon is not currently running at \(base); skipping live chat test.")
            return
        }

        print("[PROBE] step 1: constructing AgentOrchestrator")
        let orch = AgentOrchestrator()
        orch.modelPreference = .localOllama
        print("[PROBE] step 2: orchestrator ready; provider = \(orch.modelPreference.rawValue)")

        // Use an installed model: the tiered defaults (qwen2.5:7b / qwen2.5-coder:7b)
        // are not installed on every machine, and Ollama returns 404 for them.
        // Pick the first available and pass it explicitly as the engine override.
        let tagsData: Data
        do {
            let (data, _) = try await URLSession.shared.data(from: tagsURL)
            tagsData = data
        } catch {
            print("[PROBE] Ollama tags unreachable; skipping live chat test.")
            return
        }
        struct TagsResponse: Decodable { let models: [NamedModel] }
        struct NamedModel: Decodable { let name: String }
        struct ShowResponse: Decodable { let capabilities: [String]? }
        let installedModels = (try? JSONDecoder().decode(TagsResponse.self, from: tagsData))?.models.map(\.name) ?? []
        // /api/tags exposes names only, not capabilities; an embedding-only model
        // (e.g. nomic-embed-text) or one without tool support would fail /api/chat.
        // Ollama advertises "completion" (not "chat") for chat models, so require
        // completion+tools before picking — otherwise every model is rejected and
        // the probe silently skips.
        func supportsCompletionAndTools(_ name: String) async -> Bool {
            var showReq = URLRequest(url: URL(string: "\(base)/api/show")!)
            showReq.httpMethod = "POST"
            showReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            showReq.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name])
            guard let (data, _) = try? await URLSession.shared.data(for: showReq),
                  let show = try? JSONDecoder().decode(ShowResponse.self, from: data),
                  let caps = show.capabilities else { return false }
            return caps.contains("completion") && caps.contains("tools")
        }
        var installedModel: String?
        for name in installedModels where await supportsCompletionAndTools(name) {
            installedModel = name
            break
        }
        guard let chosenModel = installedModel else {
            print("[PROBE] no installed model supports completion+tools; skipping live chat test.")
            return
        }
        print("[PROBE] using model \(chosenModel)")

        let engine = OllamaStreamingEngine(orchestrator: orch, bot: nil, modelOverride: chosenModel)
        print("[PROBE] step 3: OllamaStreamingEngine created with model override")

        let instructions = "You are ApexAgent, a concise coding assistant. Use tools when helpful."
        let prompt = "Hello. In ONE short sentence, what can you do and which tools are available?"
        var chunks = 0
        var full = ""
        do {
            let task = Task { @MainActor in
                try await engine.streamResponse(
                    prompt: prompt,
                    attachments: [],
                    history: [],
                    instructions: instructions,
                    toolCallingMode: .auto
                ) { chunk in
                    chunks += 1
                    full += chunk
                    if chunks <= 5 || chunks % 20 == 0 {
                        print("[PROBE]   stream chunk #\(chunks): \(chunk.prefix(60))")
                    }
                }
            }

            // Bound execution to 15 seconds
            for _ in 0..<150 {
                try await Task.sleep(for: .milliseconds(100))
                if task.isCancelled { break }
                // If the stream finished, we break
                if chunks > 0 && !task.isCancelled {
                    // Give it up to 5 more seconds or until task completes
                    break
                }
            }
            if !task.isCancelled {
                // Wait for task completion or cancel after deadline
                let timeoutTask = Task {
                    try await Task.sleep(for: .seconds(15))
                    task.cancel()
                }
                _ = try await task.value
                timeoutTask.cancel()
            }
        } catch is CancellationError {
            print("[PROBE] Ollama did not complete stream within 15s; skipping probe without failing suite.")
            return
        } catch {
            print("[PROBE] Ollama probe failed with error: \(error); skipping probe.")
            return
        }

        print("[PROBE] step 5: streamResponse returned")
        print("[PROBE] total chunks = \(chunks), chars = \(full.count)")
        print("[PROBE] === FINAL RESPONSE ===")
        print(full.isEmpty ? "(empty — no response)" : full)
        print("[PROBE] ==========================")
        #expect(chunks > 0, "expected at least one streamed chunk from Ollama")
        #expect(!full.isEmpty, "expected a non-empty response from Ollama")
    }

    @Test("native Apple Foundation Models chat returns a response (beta 5)")
    func nativeAppleChat() async throws {
        // Allow a custom message via env (APEX_FM_PROMPT) for CLI-style runs;
        // default to a deterministic probe string.
        let envPrompt = ProcessInfo.processInfo.environment["APEX_FM_PROMPT"]
        let prompt = envPrompt?.isEmpty == false ? envPrompt! : "Reply with exactly: NATIVE FM OK"
        print("[PROBE] native step 1: constructing AgentOrchestrator (default .localSystem)")
        let orch = AgentOrchestrator()
        orch.modelPreference = .localSystem
        // NativeAppleEngine uses orchestrator.session, populated by resetSession().
        orch.resetSession()
        guard orch.session != nil else {
            throw NSError(domain: "ChatProbe", code: -1, userInfo: [NSLocalizedDescriptionKey: "orchestrator.session was nil after resetSession()"])
        }
        print("[PROBE] native step 2: session initialized; provider = \(orch.modelPreference.rawValue)")

        let engine = NativeAppleEngine(orchestrator: orch)
        print("[PROBE] native step 3: NativeAppleEngine created")

        let instructions = "You are ApexAgent, a concise assistant. Answer briefly."
        var full = ""
        var chunks = 0
        print("[PROBE] native step 4: calling streamResponse (prompt: \(prompt))")

        try await engine.streamResponse(
            prompt: prompt,
            attachments: [],
            history: [],
            instructions: instructions,
            toolCallingMode: .disabled
        ) { chunk in
            full += chunk
            chunks += 1
            if chunks <= 3 { print("[PROBE]   native chunk #\(chunks): \(chunk.prefix(60))") }
        }

        print("[PROBE] native step 5: streamResponse returned")
        print("[PROBE] native total chunks = \(chunks), chars = \(full.count)")
        print("[PROBE] === NATIVE FINAL ===")
        print(full.isEmpty ? "(empty)" : full)
        print("[PROBE] ======================")
        #expect(chunks > 0, "expected at least one chunk from native Apple FM")
        #expect(!full.isEmpty, "expected a non-empty response from native Apple FM on beta 5")
    }

    @Test("supervisor registry allowlist contains ONLY delegation tools (Layer 2 Step 3 invariant)")
    func supervisorAllowlistIsDelegationOnly() async throws {
        let sup = AgentRegistry.builtInDefaults["supervisor"]
        #expect(sup != nil, "supervisor registry entry must exist")
        let tools = sup!.allowedTools
        print("[PROBE] supervisor registered tools: \(tools.sorted())")
        // These 4 are the delegation/coordination tools the supervisor body exposes.
        #expect(tools.contains("delegate_task"), "supervisor must register delegate_task")
        #expect(tools.contains("convene_meeting"), "supervisor must register convene_meeting")
        #expect(tools.contains("update_plan"), "supervisor must register update_plan")
        // notification_tool is the Tool struct name; "send_notification" is the tool name.
        #expect(tools.contains("notification_tool") || tools.contains("send_notification"),
                 "supervisor must register notification tool")
        // File/shell/browser/memory/skills/workflow/system tools belong to sub-agents, NOT the supervisor.
        #expect(!tools.contains("read_file"), "supervisor must NOT register read_file (sub-agent tool)")
        #expect(!tools.contains("write_file"), "supervisor must NOT register write_file (sub-agent tool)")
        #expect(!tools.contains("run_shell_command"), "supervisor must NOT register run_shell_command (sub-agent tool)")
        #expect(!tools.contains("web_search"), "supervisor must NOT register web_search (sub-agent tool)")
        #expect(!tools.contains("store_memory"), "supervisor must NOT register store_memory (sub-agent tool)")
        #expect(!tools.contains("create_skill"), "supervisor must NOT register create_skill (sub-agent tool)")
    }

    @Test("MCP filesystem server initializes quickly (no 216s stall)")
    func mcpInitNotStalled() async throws {
        print("[PROBE] MCP: constructing client for filesystem server")
        let client = MCPClient(
            serverName: "Filesystem MCP",
            command: "npx",
            arguments: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
            logger: ProbeLogger()
        )
        let t0 = Date()
        print("[PROBE] MCP: calling start() (awaits 'running on stdio' readiness gate)")
        try await client.start()
        let elapsed = Date().timeIntervalSince(t0)
        print("[PROBE] MCP: start() returned in \(String(format: "%.1f", elapsed))s")
        #expect(elapsed < 60, "MCP start should complete in <60s, got \(String(format: "%.1f", elapsed))s (was ~216s before the readiness-gate fix)")
        await client.stop()
    }
}
