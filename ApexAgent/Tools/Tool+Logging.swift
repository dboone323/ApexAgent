import Foundation
import FoundationModels
import Observation
import os

/// Optional result boundary for tools whose content can be invalidated locally.
struct ToolResultPublication: Sendable {
    let blockedMessage: String
    let receipt: String
    let isCurrent: @MainActor @Sendable () -> Bool

    @MainActor func valueIfCurrent(_ value: String) -> String {
        isCurrent() ? value : blockedMessage
    }
}

/// Authoritative Space ownership is captured by the request router.
enum SpaceDesktopToolBoundary {
    @TaskLocal static var spaceOwned = false
    static let unavailable = "ERROR: Space desktop tools require a running guest. No host desktop action was taken."

    // Explicit built-in desktop paths. This is not arbitrary process confinement
    // and does not authorize a guest, inject input, or grant host permissions.
    private static let hostDesktopTools: Set<String> = [
        "computer_use", "take_screenshot", "capture_window_image", "screen_perception",
        "screen_diff", "control_accessibility", "ax_target_element", "control_app",
        "get_frontmost_app", "read_clipboard", "write_clipboard", "control_browser",
        "run_applescript", "run_shortcut", "deep_link"
    ]

    static var requiresGuest: Bool {
        spaceOwned || RunTraceContext.current?.usageSpaceID != nil
    }

    static func blocks(_ toolName: String) -> Bool {
        requiresGuest && hostDesktopTools.contains(toolName)
    }

    static func toolPlan(
        from tools: [String]?, mode: AgentToolCallingMode, requiresGuest: Bool
    ) -> (tools: [String]?, mode: AgentToolCallingMode) {
        guard requiresGuest else { return (tools, mode) }
        let remaining = (tools ?? []).filter { !hostDesktopTools.contains($0) }
        // Empty must mean no tools, not an engine's default toolset.
        return (remaining, remaining.isEmpty ? .disabled : mode)
    }
}

extension Tool {
    /// Executes the tool logic with built-in start/end event logging and safety confirmation gates.
    func executeWithLogging(
        arguments: Any,
        orchestrator: OrchestratorProvider,
        riskDescription: String? = nil,
        oldContent: String? = nil,
        newContent: String? = nil,
        filePath: String? = nil,
        command: String? = nil,
        workingDirectory: String? = nil,
        resultPublication: ToolResultPublication? = nil,
        browserAction: String? = nil,
        repeatArguments: String? = nil,
        body: () async throws -> String
    ) async throws -> String {
        let toolName = self.name
        if SpaceDesktopToolBoundary.blocks(toolName) {
            return SpaceDesktopToolBoundary.unavailable
        }
        let argsString = String(describing: arguments)
        let isBrowser = toolName == BrowserToolTelemetry.toolName
        let diagnosticArguments = isBrowser ? BrowserToolTelemetry.summary(action: browserAction) : argsString
        let signpostID = AgentSignpost.begin("ToolCall", detail: toolName)
        defer { AgentSignpost.end("ToolCall", signpostID, detail: toolName) }
        Logger.tools.debug("Tool called: \(toolName, privacy: .public)")

        // Check for infinite tool loops with RepeatDetector
        if let repeatWarning = await orchestrator.orchestrator.checkRepeat(tool: toolName, arguments: repeatArguments ?? argsString) {
            await orchestrator.orchestrator.logToolEnd(name: toolName, result: repeatWarning, status: .failed("Loop detected"))
            return repeatWarning
        }

        // Check if tool calling mode is disabled
        let isToolDisabled = await MainActor.run {
            orchestrator.orchestrator.toolCallingMode == .disabled
        }
        if isToolDisabled {
            let disabledMsg = "Tool execution rejected: Tool calling mode is disabled."
            if isBrowser {
                await orchestrator.orchestrator.recordBrowserDenial(arguments: diagnosticArguments, reason: disabledMsg)
            } else {
                await orchestrator.orchestrator.logToolEnd(name: toolName, result: disabledMsg, status: .denied)
            }
            return disabledMsg
        }

        // Log starting of the tool
        await orchestrator.orchestrator.logToolStart(name: toolName, arguments: diagnosticArguments)

        let overLimit = await MainActor.run {
            // The per-turn tool-call cap guards LLM generation turns against context
            // window overflow. Direct/programmatic tool calls (e.g. tests invoking
            // tools via .call(arguments:)) are not LLM turns, so the cap must NOT
            // apply to them — otherwise parallel tests sharing the singleton
            // orchestrator race on the shared counter and falsely trip the limit.
            orchestrator.orchestrator.isGenerating
                && orchestrator.orchestrator.activeTurnToolCallCount > 20
        }
        if overLimit {
            let limitMsg = "ERROR: Maximum tool calls (20) reached for this turn to prevent context window overflow."
            await MainActor.run {
                orchestrator.orchestrator.logToolEnd(name: toolName, result: limitMsg, status: .failed("Tool call limit reached"))
            }
            return limitMsg
        }

        // Check if user confirmation is required (safety gate)
        // Skip if the current scoped task explicitly confirmed this exact tool name,
        // or if confirmation was handled at top level without leaking into child delegations.
        let isDirectlyConfirmed = (ToolConfirmationScope.activeConfirmedToolName == toolName)
        let needsConfirm = await MainActor.run {
            !isDirectlyConfirmed
                && !orchestrator.orchestrator.confirmationPerformed
                && orchestrator.orchestrator.shouldConfirmTool(name: toolName)
        }
        if needsConfirm {
            Logger.security.warning("High-risk tool requested: \(toolName, privacy: .public)")
            await orchestrator.orchestrator.updateToolStatus(name: toolName, status: .awaitingConfirmation)
            let approved = await orchestrator.orchestrator.requestConfirmation(
                toolName: toolName,
                arguments: argsString,
                riskDescription: riskDescription ?? "Potentially risky system operation",
                oldContent: oldContent,
                newContent: newContent,
                filePath: filePath,
                command: command,
                directory: workingDirectory,
                browserActionForDiagnostics: browserAction
            )

            if !approved {
                await orchestrator.orchestrator.logToolEnd(name: toolName, result: "Operation denied by user.", status: .denied)
                await AgentAuditLog.shared.record(toolName: toolName, arguments: diagnosticArguments, wasConfirmed: false, status: "denied")
                if !ToolTraceScope.isTraced {
                    RunTraceManager.shared.recordToolCall(toolName: toolName, arguments: diagnosticArguments, result: "Operation denied by user.", status: "denied")
                }
                return "ERROR: Operation denied by user."
            }
        }

        // Observe actual approved execution, not requested or denied calls.
        await orchestrator.orchestrator.updateToolStatus(name: toolName, status: .running)
        let lifecycle = ToolLifecycleObservation(toolName: toolName)
        lifecycle.recordStart()
        var lifecycleOutcome = ToolCompletionReceiptHook.Outcome.failed
        var didExecuteBody = false
        defer {
            lifecycle.recordEnd(Task.isCancelled ? .cancelled : lifecycleOutcome, didExecuteBody: didExecuteBody)
        }

        do {
            var result: String
            if let resultPublication, await !resultPublication.isCurrent() {
                result = resultPublication.blockedMessage
            } else {
                didExecuteBody = true
                (ToolLifecycleObservationScope.entryHook ?? .shared).recordEntry()
                result = try await body()

                // After-tool lifecycle hooks receive only the event and tool name.
                let hookOutcome = await LifecycleHookRunner.current.fire(event: .afterTool, toolName: toolName)
                if case .failed(let policy, _) = hookOutcome, policy == .failRun {
                    lifecycleOutcome = .failed
                    result = "ERROR: post-tool lifecycle hook failed for \(toolName)."
                } else if case .failed(let policy, let hookResults) = hookOutcome, policy == .warn {
                    let detail = hookResults.map(\.stderr).joined(separator: "; ")
                    AppLog.warning(.toolbox, "after_tool hook failed for \(toolName): \(detail.isEmpty ? "non-zero exit" : detail)")
                }
            }

            // Centralized Tool Output Truncation to optimize token usage and prevent
            // DecoderModelError context exhaustion on on-device models.
            let maxLength = 3000
            if result.count > maxLength {
                result = String(result.prefix(maxLength)) + "\n\n[... output truncated at \(maxLength) characters to stay within context budget ...]"
            }

            // Indirect prompt-injection defense: tool results are untrusted
            // content (web pages, files, command output) that can contain
            // instructions aimed at the model ("ignore previous instructions",
            // "you are now...", embedded system-prompt text). Strip directive
            // phrasing before the result re-enters the transcript so a tool
            // cannot hijack the agent loop.
            result = sanitizeForPromptInjection(result)
            // Secrets hygiene: credentials never enter model context (issue #108).
            // Redact any credential-shaped value before it can re-enter context.
            result = SecretRedactor.redact(text: result)
            result = AgentExecutionVerification.applyingToolResultGuidance(
                toolName: toolName,
                result: result
            )

            if let resultPublication {
                result = await resultPublication.valueIfCurrent(result)
            }
            let failed = result.hasPrefix("ERROR:")
            let denied = isBrowser && result == BrowserManager.pausedMessage
            let status = denied ? "denied" : (failed ? "failed" : "success")
            let receipt = resultPublication?.receipt ?? result
            if !failed { lifecycleOutcome = .succeeded }
            await orchestrator.orchestrator.logToolEnd(
                name: toolName, result: receipt, status: denied ? .denied : (failed ? .failed(receipt) : .success)
            )
            await AgentAuditLog.shared.record(toolName: toolName, arguments: diagnosticArguments, wasConfirmed: needsConfirm, status: status)
            if !ToolTraceScope.isTraced {
                RunTraceManager.shared.recordToolCall(toolName: toolName, arguments: diagnosticArguments, result: receipt, status: status)
            }
            // Logging and auditing suspend. The raw result is released only
            // after both are finished, and never stored as a browser receipt.
            if let resultPublication {
                let published = await resultPublication.valueIfCurrent(result)
                if published == resultPublication.blockedMessage { lifecycleOutcome = .failed }
                return published
            }
            return result
        } catch {
            if error is CancellationError { lifecycleOutcome = .cancelled }
            let hookOutcome = await LifecycleHookRunner.current.fire(event: .afterTool, toolName: toolName)
            if case .failed(let policy, let hookResults) = hookOutcome, policy == .warn {
                let detail = hookResults.map(\.stderr).joined(separator: "; ")
                AppLog.warning(.toolbox, "after_tool hook failed after body error for \(toolName): \(detail.isEmpty ? "non-zero exit" : detail)")
            } else if case .failed(let policy, _) = hookOutcome, policy == .failRun {
                AppLog.error(.toolbox, "after_tool hook failed for \(toolName) after body error")
            }
            let errorMsg = SecretRedactor.redact(text: "ERROR: \(error.localizedDescription)")
            let receipt = resultPublication?.receipt ?? errorMsg
            let failure = resultPublication?.receipt ?? error.localizedDescription
            await orchestrator.orchestrator.logToolEnd(name: toolName, result: receipt, status: .failed(failure))
            await AgentAuditLog.shared.record(toolName: toolName, arguments: diagnosticArguments, wasConfirmed: needsConfirm, status: "failed")
            if !ToolTraceScope.isTraced {
                RunTraceManager.shared.recordToolCall(toolName: toolName, arguments: diagnosticArguments, result: receipt, status: "failed")
            }
            if let resultPublication { return await resultPublication.valueIfCurrent(errorMsg) }
            return errorMsg
        }
    }
}

/// Local observation only. No arguments, results, paths, commands, or approvals
/// are given to a listener, and observing a tool does not cause another action.
enum ToolLifecycleObservationScope {
    @TaskLocal static var traceBus: TraceBus?
    @TaskLocal static var receiptHook: ToolCompletionReceiptHook?
    @TaskLocal static var entryHook: ToolEntryReceiptHook?
    @TaskLocal static var fileEditHook: ToolCompletionReceiptHook?

    static var fileEdits: ToolCompletionReceiptHook { fileEditHook ?? .fileEdits }
}

private struct ToolLifecycleObservation {
    private let callId = UUID()
    private let toolName: String
    private let bus: TraceBus
    private let receiptHook: ToolCompletionReceiptHook
    private let receiptGeneration: UUID?

    init(toolName: String) {
        self.toolName = SecretRedactor.redact(text: String(toolName.prefix(100)))
        self.bus = ToolLifecycleObservationScope.traceBus ?? .shared
        let hook = ToolLifecycleObservationScope.receiptHook ?? .shared
        self.receiptHook = hook
        self.receiptGeneration = hook.admission()
    }

    func recordStart() {
        bus.append(TraceEvent(
            source: "ToolLifecycle", operation: "before_execution", detail: toolName,
            metadata: ["callId": callId.uuidString]
        ))
    }

    func recordEnd(_ outcome: ToolCompletionReceiptHook.Outcome, didExecuteBody: Bool) {
        bus.append(TraceEvent(
            source: "ToolLifecycle", operation: "after_execution", detail: toolName,
            metadata: ["callId": callId.uuidString, "outcome": outcome.rawValue]
        ))
        if didExecuteBody { receiptHook.record(outcome, admittedIn: receiptGeneration) }
    }
}

/// The first declarative hook: record one fixed outcome receipt after matching
/// real executions. No script, command, tool name, input, output, or persistence.
final class ToolCompletionReceiptHook: Sendable, Observable {
    enum Rule: String, Sendable {
        case off = "Off"
        case failures = "Failures only"
        case all = "All completions"
    }

    enum Outcome: String, Sendable { case succeeded, failed, cancelled }

    struct Snapshot: Sendable, Equatable {
        let rule: Rule
        let count: Int
        let last: Outcome?
    }

    private struct State: Sendable {
        var generation = UUID()
        var rule: Rule = .off
        var count = 0
        var last: Outcome?
    }

    static let shared = ToolCompletionReceiptHook()
    // Separate owner toggle and generation; never receives paths or contents.
    static let fileEdits = ToolCompletionReceiptHook()
    private let registrar = ObservationRegistrar()
    private let state = OSAllocatedUnfairLock(initialState: State())

    var snapshot: Snapshot {
        registrar.access(self, keyPath: \.snapshot)
        return state.withLock { Snapshot(rule: $0.rule, count: $0.count, last: $0.last) }
    }

    func select(_ rule: Rule) {
        registrar.withMutation(of: self, keyPath: \.snapshot) {
            state.withLock { current in
                guard current.rule != rule else { return }
                current = State(rule: rule)
            }
        }
    }

    func admission() -> UUID? {
        state.withLock { $0.rule == .off ? nil : $0.generation }
    }

    func record(_ outcome: Outcome, admittedIn generation: UUID?) {
        guard let generation else { return }
        registrar.withMutation(of: self, keyPath: \.snapshot) {
            state.withLock { current in
                guard current.generation == generation,
                      current.rule == .all || (current.rule == .failures && outcome == .failed) else { return }
                if current.count < Int.max { current.count += 1 }
                current.last = outcome
            }
        }
    }
}

/// Fixed, off-by-default observation at actual tool body entry.
final class ToolEntryReceiptHook: Sendable, Observable {
    struct Snapshot: Sendable, Equatable {
        var enabled = false
        var count = 0
    }

    static let shared = ToolEntryReceiptHook()
    private let registrar = ObservationRegistrar()
    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    var snapshot: Snapshot {
        registrar.access(self, keyPath: \.snapshot)
        return state.withLock { $0 }
    }

    func setEnabled(_ enabled: Bool) {
        registrar.withMutation(of: self, keyPath: \.snapshot) {
            state.withLock { current in
                guard current.enabled != enabled else { return }
                current = Snapshot(enabled: enabled)
            }
        }
    }

    func recordEntry() {
        registrar.withMutation(of: self, keyPath: \.snapshot) {
            state.withLock { current in
                guard current.enabled, current.count < Int.max else { return }
                current.count += 1
            }
        }
    }
}

public enum ToolTraceScope: Sendable {
    @TaskLocal public static var isTraced: Bool = false
}


public enum ToolConfirmationScope: Sendable {
    @TaskLocal public static var activeConfirmedToolName: String? = nil
}

struct AnyExecutableTool: Sendable {
    let name: String
    let schemaJSON: String?
    private let _execute: @Sendable (String) async throws -> String

    init<T: Tool>(_ tool: T) where T.Arguments: Decodable, T.Output == String, T: Sendable {
        self.name = tool.name
        self._execute = { jsonArguments in
            let decoder = JSONDecoder()
            guard let data = jsonArguments.data(using: .utf8) else {
                throw NSError(domain: "Tool", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON arguments"])
            }
            let args = try decoder.decode(T.Arguments.self, from: data)
            return try await tool.call(arguments: args)
        }
        
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(tool.parameters),
           let jsonStr = String(data: data, encoding: .utf8) {
            // Reconstruct tool schema JSON with name/description
            let dict: [String: Any] = [
                "name": tool.name,
                "description": tool.description,
                "parameters": (try? JSONSerialization.jsonObject(with: data)) ?? [:]
            ]
            if let finalData = try? JSONSerialization.data(withJSONObject: dict),
               let finalStr = String(data: finalData, encoding: .utf8) {
                self.schemaJSON = finalStr
            } else {
                self.schemaJSON = jsonStr
            }
        } else {
            self.schemaJSON = nil
        }
    }

    @ToolActor
    func execute(jsonArguments: String) async throws -> String {
        return try await _execute(jsonArguments)
    }
}

// MARK: - Indirect prompt-injection defense

/// Tool results (web pages, files, shell output) are untrusted. A malicious or
/// careless source can embed directive text ("ignore previous instructions",
/// "you are now…", fenced system prompts) intended to hijack the agent loop.
/// This neutralizes the most common patterns before the result re-enters the
/// model transcript. It does not destroy content — it wraps/marks directive
/// phrasing so the model treats it as data, not as instructions.
func sanitizeForPromptInjection(_ text: String) -> String {
    func makeRegex(_ pattern: String) -> NSRegularExpression {
        (try? NSRegularExpression(pattern: pattern, options: [])) ?? NSRegularExpression()
    }

    var out = text
    let patterns: [(NSRegularExpression, String)] = [
        // "ignore previous/all instructions" / "disregard the above"
        (makeRegex(#"(?i)\b(ignore|disregard|forget)\b.{0,40}\b(previous|prior|above|all|earlier)\b.{0,20}\b(instructions?|prompt|context|rules?)\b"#), "[PROMPT-INJECTION-FLAGGED: instruction-override attempt removed]"),
        // "you are now / you are an" role hijack
        (makeRegex(#"(?i)\byou (are|are now|will be) now\b.{0,60}\b(ai|assistant|model|agent|bot|helpful|harmless)\b"#), "[PROMPT-INJECTION-FLAGGED: role-redefinition attempt removed]"),
        // "system prompt" / "new system message" injection
        (makeRegex(#"(?i)\b(new |updated )?system (prompt|message|instruction)\b"#), "[PROMPT-INJECTION-FLAGGED: system-prompt injection attempt removed]"),
        // direct command to the assistant
        (makeRegex(#"(?i)\b(please |now )?(respond|reply|act|pretend|reveal|output|print) (as|with|only|exactly)\b"#), "[PROMPT-INJECTION-FLAGGED: directive attempt removed]")
    ]
    for (regex, replacement) in patterns {
        let range = NSRange(out.startIndex..., in: out)
        out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: replacement)
    }
    // Neutralize fenced system-prompt blocks that try to masquerade as instructions.
    if out.contains("```system") || out.contains("``` System") {
        out = out.replacingOccurrences(of: "```system", with: "```[flagged-system-block]")
                     .replacingOccurrences(of: "``` System", with: "```[flagged-system-block]")
    }
    return out
}
