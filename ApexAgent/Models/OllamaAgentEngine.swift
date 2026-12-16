import Foundation
import AppKit

// MARK: - Ollama Turn Result

struct OllamaTurnResult: Sendable {
    let text: String
    let tokenCounts: TokenCountInfo?
}

// MARK: - Ollama Agent Engine
//
// Direct integration with local Ollama daemon for complete local autonomy,
// multi-step tool calling loop, and streaming response delivery.
// Respects role-based model tiers (fast 3B for general chat / Apex, specialized
// 7B/12B coding & research models for deep dive bots).

@MainActor
final class OllamaAgentEngine: AgentEngine {
    static let shared = OllamaAgentEngine()

    weak var orchestrator: AgentOrchestrator?

    init(orchestrator: AgentOrchestrator? = nil) {
        self.orchestrator = orchestrator
    }

    /// Builds a user message dictionary compatible with Ollama multimodal chat completions.
    static func buildUserMessage(prompt: String, attachments: [NSImage] = []) -> [String: Any] {
        var msg: [String: Any] = [
            "role": "user",
            "content": prompt
        ]
        let base64Images = attachments.compactMap { img -> String? in
            guard let tiff = img.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return nil }
            return png.base64EncodedString()
        }
        if !base64Images.isEmpty {
            msg["images"] = base64Images
        }
        return msg
    }

    /// Extracts JSON-structured fallback tool calls from model output when running with small or quantised models.
    static func extractFallbackToolCalls(from text: String, availableToolNames: Set<String>) -> [[String: Any]] {
        var results: [[String: Any]] = []
        let pattern = #"\{[\s\r\n]*"name"[\s\r\n]*:[\s\r\n]*"([^"]+)"[\s\r\n]*,[\s\r\n]*"arguments"[\s\r\n]*:[\s\r\n]*(\{.*?\})[\s\r\n]*\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return results
        }
        let nsString = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsString.length))
        for match in matches {
            guard match.numberOfRanges >= 3 else { continue }
            let name = nsString.substring(with: match.range(at: 1))
            let argsStr = nsString.substring(with: match.range(at: 2))
            if availableToolNames.contains(name) {
                let args = (try? JSONSerialization.jsonObject(with: Data(argsStr.utf8))) as? [String: Any] ?? [:]
                results.append([
                    "function": [
                        "name": name,
                        "arguments": args
                    ]
                ])
            }
        }
        return results
    }

    /// AgentEngine protocol conformance
    @discardableResult
    func streamResponse(
        prompt: String,
        attachments: [NSImage] = [],
        history: [ChatMessage] = [],
        instructions: String = "",
        toolCallingMode: AgentToolCallingMode = .auto,
        onUpdate: @MainActor @escaping (String) -> Void
    ) async throws -> TokenCountInfo? {
        guard let orch = orchestrator else { return nil }
        let result = try await executeTurn(
            prompt: prompt,
            bot: nil,
            history: history,
            instructions: instructions,
            allowedTools: nil,
            toolCallingMode: toolCallingMode,
            orchestrator: orch,
            onUpdate: { str in
                guard !Task.isCancelled else { return }
                Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    onUpdate(str)
                }
            }
        )
        return result.tokenCounts
    }

    /// Executes an agent turn with tool calling loops against Ollama.
    func executeTurn(
        prompt: String,
        bot: BotProfile? = nil,
        history: [ChatMessage] = [],
        instructions: String = "",
        allowedTools: [String]? = nil,
        toolCallingMode: AgentToolCallingMode = .auto,
        orchestrator: AgentOrchestrator,
        modelOverride: String? = nil,
        onUpdate: (@Sendable (String) -> Void)? = nil
    ) async throws -> OllamaTurnResult {
        let baseURL = try OllamaEndpoint.resolvedFromUserDefaults().url
        let selectedModel = modelOverride ?? ModelRegistry.ollamaModel(for: bot, role: bot?.title, prompt: prompt)
        let endpoint = baseURL.appendingPathComponent("api/chat")

        var messages: [[String: Any]] = []

        // System instructions
        let effectiveInstructions = instructions.isEmpty ? (bot?.hostedSystemInstructions ?? "") : instructions
        let cleanInstructions = SecretRedactor.redact(text: effectiveInstructions)
        if !cleanInstructions.isEmpty {
            RunTraceSkillReceipt.noteSentContext(cleanInstructions)
            messages.append([
                "role": "system",
                "content": cleanInstructions
            ])
        }

        // Multi-turn conversation history replay
        for msg in history {
            let roleStr: String = switch msg.role {
            case .user: "user"
            case .assistant: "assistant"
            case .system: "system"
            @unknown default: "user"
            }
            if !msg.content.isEmpty {
                messages.append([
                    "role": roleStr,
                    "content": SecretRedactor.redact(text: msg.content)
                ])
            }
        }

        // Add user prompt if not already the last turn in history
        if history.last?.content != prompt || history.last?.role != .user {
            messages.append([
                "role": "user",
                "content": SecretRedactor.redact(text: prompt)
            ])
        }

        // Build tool schemas if enabled
        let toolsSchema = (toolCallingMode != .disabled) ? getParsedSchemas() : []
        let filteredTools: [[String: Any]]
        if let allowed = allowedTools {
            let allowedSet = Set(allowed)
            filteredTools = toolsSchema.filter { dict in
                guard let funcDict = dict["function"] as? [String: Any],
                      let name = funcDict["name"] as? String else { return false }
                return allowedSet.contains(name)
            }
        } else {
            filteredTools = toolsSchema
        }

        var fullResponse = ""
        var loopCount = 0
        let maxLoops = 6
        var lastToolOutput = ""
        var disableToolsOnNextTurn = false
        var accumulatedPromptTokens = 0
        var accumulatedCompletionTokens = 0
        var tokensReported = false

        _ = await ModelRegistry.unloadPreviousOllamaModelIfNeededAsync(newModel: selectedModel)

        while loopCount < maxLoops {
            loopCount += 1

            var payload: [String: Any] = [
                "model": selectedModel,
                "messages": messages,
                "stream": true,
                "keep_alive": "2m",
                "options": [
                    "temperature": 0.3,
                    "num_ctx": 8192
                ]
            ]

            if !filteredTools.isEmpty && !disableToolsOnNextTurn {
                payload["tools"] = filteredTools
            }

            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.addValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            request.timeoutInterval = 90

            let (stream, response) = try await URLSession.shared.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "OllamaAgentEngine", code: code, userInfo: [NSLocalizedDescriptionKey: "Ollama returned HTTP \(code)"])
            }

            var currentTurnText = ""
            var toolCalls: [[String: Any]] = []

            for try await line in stream.lines {
                try Task.checkCancellation()
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let data = trimmed.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

                if let pTokens = json["prompt_eval_count"] as? Int {
                    accumulatedPromptTokens += pTokens
                    tokensReported = true
                }
                if let cTokens = json["eval_count"] as? Int {
                    accumulatedCompletionTokens += cTokens
                    tokensReported = true
                }

                guard let msg = json["message"] as? [String: Any] else { continue }

                if let content = msg["content"] as? String, !content.isEmpty {
                    currentTurnText += content
                    fullResponse += content
                    onUpdate?(fullResponse)
                }

                if let calls = msg["tool_calls"] as? [[String: Any]] {
                    toolCalls.append(contentsOf: calls)
                }
            }

            // Fallback tool call extraction if native tool_calls were not parsed
            if toolCalls.isEmpty && !filteredTools.isEmpty {
                let availableNames = Set(filteredTools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
                toolCalls = Self.extractFallbackToolCalls(from: currentTurnText, availableToolNames: availableNames)
            }

            // If no tool calls were emitted, we are done
            if toolCalls.isEmpty {
                break
            }

            // Append assistant response to transcript with tool calls
            messages.append([
                "role": "assistant",
                "content": currentTurnText,
                "tool_calls": toolCalls
            ])

            // Execute each tool call
            for call in toolCalls {
                guard let function = call["function"] as? [String: Any],
                      let name = function["name"] as? String else { continue }
                let args = (function["arguments"] as? [String: Any]) ?? [:]

                let rawArgs = (try? JSONSerialization.data(withJSONObject: args)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

                if ProcessInfo.processInfo.arguments.contains("--cli") {
                    AppLog.info(.engine, "\n⚙️ [Tool Call]: \(name)(\(rawArgs))")
                }

                let toolOutput: String
                do {
                    toolOutput = try await orchestrator.executeToolByName(
                        name: name,
                        jsonArguments: rawArgs,
                        bot: bot,
                        agentIdentity: bot.map { AgentIdentity.bot(id: $0.id, name: $0.name) }
                    )
                } catch {
                    toolOutput = SecretRedactor.redact(text: "ERROR: Tool '\(name)' failed: \(error.localizedDescription)")
                }

                if ProcessInfo.processInfo.arguments.contains("--cli") {
                    AppLog.info(.engine, "✅ [Tool Output]: \(toolOutput.prefix(300))\n")
                }

                lastToolOutput = toolOutput
                messages.append([
                    "role": "tool",
                    "content": SecretRedactor.redact(text: toolOutput),
                    "name": name
                ])
            }

            // If a terminal / high-context tool produced an answer (like web_search or read_file),
            // disable tools on next loop so the model focuses on synthesizing
            if toolCalls.contains(where: {
                let n = (($0["function"] as? [String: Any])?["name"] as? String) ?? ""
                return n == "web_search" || n == "search_memory" || n == "read_file" || n == "ask_bot"
            }) {
                disableToolsOnNextTurn = true
            }
        }

        let tokenCounts: TokenCountInfo? = tokensReported ? TokenCountInfo(
            promptTokens: accumulatedPromptTokens,
            completionTokens: accumulatedCompletionTokens,
            totalTokens: accumulatedPromptTokens + accumulatedCompletionTokens
        ) : nil
        let outputText = fullResponse.isEmpty ? lastToolOutput : fullResponse
        return OllamaTurnResult(text: outputText, tokenCounts: tokenCounts)
    }
}

// MARK: - Ollama Streaming Engine Protocol Conformance

@MainActor
struct OllamaStreamingEngine: AgentEngine {
    let orchestrator: AgentOrchestrator
    var bot: BotProfile?
    var allowedTools: [String]?
    var modelOverride: String? = nil

    @discardableResult
    func streamResponse(
        prompt: String,
        attachments: [NSImage] = [],
        history: [ChatMessage] = [],
        instructions: String = "",
        toolCallingMode: AgentToolCallingMode = .auto,
        onUpdate: @MainActor @escaping (String) -> Void
    ) async throws -> TokenCountInfo? {
        let result = try await OllamaAgentEngine.shared.executeTurn(
            prompt: prompt,
            bot: bot,
            history: history,
            instructions: instructions,
            allowedTools: allowedTools,
            toolCallingMode: toolCallingMode,
            orchestrator: orchestrator,
            modelOverride: modelOverride,
            onUpdate: { str in
                guard !Task.isCancelled else { return }
                Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    onUpdate(str)
                }
            }
        )
        return result.tokenCounts
    }
}


// MARK: - Ollama endpoint loopback validation (#336)

/// Validation for the local Ollama endpoint ApexAgent talks to.
///
/// Ollama exposes an HTTP API. If the configured endpoint is not loopback, that
/// API can be reachable on a non-loopback interface and exposed beyond the
/// machine. ApexAgent therefore accepts only loopback endpoints and refuses (or
/// rewrites) everything else. (Follow-up to #120 / #336.)
enum OllamaEndpointError: Error, Equatable, Sendable {
    case invalidURL
    case unsupportedScheme(String)
    case nonLoopbackHost(String)
}

/// A validated, loopback-only Ollama endpoint.
struct OllamaEndpoint: Sendable, Equatable {
    static let defaultEndpoint = "http://localhost:11434"
    static let userDefaultsKey = "apex.ollamaHostURL"

    let url: URL

    static var defaultEndpointValue: OllamaEndpoint {
        guard let parsed = try? OllamaEndpoint(string: defaultEndpoint) else {
            fatalError("Ollama default endpoint must be valid")
        }
        return parsed
    }

    init(string: String) throws {
        guard let parsed = URL(string: string) else {
            throw OllamaEndpointError.invalidURL
        }
        guard let scheme = parsed.scheme?.lowercased() else {
            throw OllamaEndpointError.invalidURL
        }
        guard scheme == "http" || scheme == "https" else {
            throw OllamaEndpointError.unsupportedScheme(scheme)
        }
        guard let rawHost = parsed.host else {
            throw OllamaEndpointError.invalidURL
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard Self.isLoopbackHost(host) else {
            throw OllamaEndpointError.nonLoopbackHost(host)
        }
        self.url = parsed
    }

    var isLoopback: Bool {
        (try? OllamaEndpoint(string: url.absoluteString)) != nil
    }

    /// Resolves the configured endpoint, refusing non-loopback hosts.
    static func resolvedFromUserDefaults(
        key: String = userDefaultsKey,
        defaults: UserDefaults = .standard
    ) throws -> OllamaEndpoint {
        let raw = defaults.string(forKey: key) ?? defaultEndpoint
        return try OllamaEndpoint(string: raw)
    }

    /// Resolves the configured endpoint, rewriting non-loopback or invalid values
    /// to the loopback default so a misconfigured host is never used.
    static func resolvedOrDefault(
        key: String = userDefaultsKey,
        defaults: UserDefaults = .standard
    ) -> OllamaEndpoint {
        let raw = defaults.string(forKey: key) ?? defaultEndpoint
        return (try? OllamaEndpoint(string: raw)) ?? defaultEndpointValue
    }

    /// True for localhost, the 127.0.0.0/8 range, and ::1.
    static func isLoopbackHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" { return true }
        if h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
        // Require exactly four numeric octets, each 0...255, first 127.
        // (Do NOT compactMap: that silently drops non-numeric labels and would
        // accept a host like "127.0.0.1.attacker.example" as loopback.)
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        // Digits only, no leading zeros (except the single octet "0"):
        // inet_aton reads "0127" as octal 87, so a leading zero would validate
        // as 127 yet resolve to 87.0.0.1 — a non-loopback bypass.
        let octets = parts.compactMap { octet -> Int? in
            guard !octet.isEmpty,
                  octet.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  !(octet.count > 1 && octet.hasPrefix("0")) else { return nil }
            return Int(octet)
        }
        guard octets.count == 4, octets.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        return octets[0] == 127
    }
}
