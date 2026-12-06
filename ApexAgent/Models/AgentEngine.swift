import Foundation
import AppKit
import FoundationModels
import Darwin
import os
import OSLog

// MARK: - Agent Engine Protocol

@MainActor
protocol AgentEngine {
    @discardableResult
    func streamResponse(
        prompt: String,
        attachments: [NSImage],
        history: [ChatMessage],
        instructions: String,
        toolCallingMode: AgentToolCallingMode,
        onUpdate: @MainActor @escaping (String) -> Void
    ) async throws -> TokenCountInfo?
}

// MARK: - Native Apple Engine (macOS 27 native models)

/// Thread-safe coordinator for prompt execution racing against cancellation and deadline timeouts.
/// Ensures that when the caller task is cancelled or a deadline expires, the caller resumes immediately
/// without waiting for any background inference calls (such as Apple Foundation Models daemon XPC) to finish.
private final class PromptCancellationCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, any Error>?
    private var responseTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var isCancelled = false
    private var hasResumed = false

    func setContinuation(_ continuation: CheckedContinuation<String, any Error>) {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            continuation.resume(throwing: CancellationError())
            hasResumed = true
        } else {
            self.continuation = continuation
        }
    }

    func setTasks(responseTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        self.responseTask = responseTask
        self.timeoutTask = timeoutTask
        if isCancelled {
            responseTask.cancel()
            timeoutTask.cancel()
        }
    }

    func resume(returning value: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return }
        hasResumed = true
        continuation?.resume(returning: value)
        continuation = nil
        timeoutTask?.cancel()
    }

    func resume(throwing error: any Error) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return }
        hasResumed = true
        continuation?.resume(throwing: error)
        continuation = nil
        responseTask?.cancel()
        timeoutTask?.cancel()
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        responseTask?.cancel()
        timeoutTask?.cancel()
        guard !hasResumed else { return }
        hasResumed = true
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

// MARK: - AFM Call Serializer

/// Coordinates exclusive access to on-device Apple Foundation Models (AFM)
/// across concurrent tasks, suites, and processes to prevent queue contention,
/// daemon XPC drops, and test timeouts.
public actor AFMCallSerializer {
    public static let shared = AFMCallSerializer()

    private let lockFilePath: String = {
        let tempDir = NSTemporaryDirectory()
        return (tempDir as NSString).appendingPathComponent("apexagent_afm_execution.lock")
    }()

    public init() {}

    /// Executes `operation` while holding both the in-process actor lock and
    /// an advisory POSIX file lock to ensure strictly serialized AFM execution across
    /// suites, tasks, and test runner processes.
    public struct LockDeadlineExceeded: Error {}

    public func withExclusiveLock<T: Sendable>(
        deadline: ContinuousClock.Instant? = nil,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let fd = open(lockFilePath, O_CREAT | O_RDWR | O_CLOEXEC, 0o666)
        defer {
            if fd >= 0 { close(fd) }
        }
        if fd >= 0 {
            while true {
                try Task.checkCancellation()
                if let deadline, clock.now >= deadline { throw LockDeadlineExceeded() }
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        if let deadline, clock.now >= deadline { throw LockDeadlineExceeded() }

        return try await operation()
    }
}

@MainActor
struct NativeAppleEngine: AgentEngine {
    let orchestrator: AgentOrchestrator
    var customSession: LanguageModelSession?
    var customSessionCarriesInstructions = false
    var curatedKnowledge: CuratedSpaceKnowledge = .empty
    var timeoutOverride: TimeInterval? = nil
    var customResponder: (@Sendable (Prompt, GenerationOptions) async throws -> String)? = nil
    @MainActor static var testResponder: (@Sendable (Prompt, GenerationOptions) async throws -> String)? = nil

    static func submittedSemanticContext(
        instructions: String, baseInstructions: String, explicitlyNoTools: Bool
    ) -> String {
        guard !explicitlyNoTools, !baseInstructions.isEmpty,
              instructions.hasPrefix(baseInstructions) else { return "" }
        return String(instructions.dropFirst(baseInstructions.count))
    }

    func makeToolFreeSession() -> LanguageModelSession {
        let baseline = "You are an expert AI assistant and Swift software engineer on macOS. Answer the user's request and write any requested code directly and concisely in your response."
        guard let reference = curatedKnowledge.referenceBlock else {
            return orchestrator.sessionCoordinator.createCompactionSession(
                model: SystemLanguageModel.default, instructions: baseline
            )
        }

        // Keep the lean instruction-only session. Carry only curated reference data,
        // not the tool schemas or the original instructions and memory.
        let transcript = orchestrator.sessionCoordinator.buildRehydratedTranscript(
            messages: [], instructions: baseline + "\n\n" + SecretRedactor.redact(text: reference)
        )
        return LanguageModelSession(model: SystemLanguageModel.default, tools: [], transcript: transcript)
    }

    @discardableResult
    func streamResponse(
        prompt: String,
        attachments: [NSImage],
        history: [ChatMessage],
        instructions: String,
        toolCallingMode: AgentToolCallingMode,
        onUpdate: @MainActor @escaping (String) -> Void
    ) async throws -> TokenCountInfo? {
        let lowerPrompt = prompt.lowercased()
        let explicitlyNoTools = !IntentToolSelector.shouldEnableTools(for: prompt, hasAttachments: !attachments.isEmpty)
            || toolCallingMode == .disabled

        // When explicitlyNoTools or toolCallingMode == .disabled is true, always use a lightweight
        // tool-free session (even if customSession was passed) so the 3B on-device model does not
        // carry 12-14 unused tool schemas or fail when options.toolCallingMode = .disallowed is set.
        let session: LanguageModelSession?
        if customResponder != nil || Self.testResponder != nil {
            session = customSession ?? orchestrator.session
        } else if explicitlyNoTools {
            session = makeToolFreeSession()
        } else if let customSession {
            session = customSession
            if customSessionCarriesInstructions { RunTraceSkillReceipt.noteSentContext(instructions) }
        } else if let defaultSession = orchestrator.session {
            session = defaultSession
        } else {
            throw NSError(domain: "NativeAppleEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "LanguageModelSession is not initialized."])
        }

        var options = GenerationOptions()
        let effectiveMode: AgentToolCallingMode = explicitlyNoTools ? .disabled : toolCallingMode
        options.toolCallingMode = switch effectiveMode {
        case .auto: .allowed
        case .required: .required
        case .disabled: .disallowed
        }
        let resolvedOptions = options

        // Extract semantic RAG context (the portion appended to orchestrator.agentInstructions)
        let semanticContext = Self.submittedSemanticContext(
            instructions: instructions,
            baseInstructions: orchestrator.agentInstructions,
            explicitlyNoTools: explicitlyNoTools
        )
        RunTraceSkillReceipt.noteSentContext(SecretRedactor.redact(text: semanticContext))
        let promptWithContext = SecretRedactor.redact(text: prompt + semanticContext)
        let explicitToolDirective: String
        if lowerPrompt.contains("convene_meeting") {
            explicitToolDirective = "The user explicitly requested convene_meeting. Invoke convene_meeting now, preserve the requested topic and participant list exactly, and execute the concrete discussion. Do not substitute a bot-status or readiness report.\n\n"
        } else if lowerPrompt.contains("delegate_task") {
            explicitToolDirective = "The user explicitly requested delegate_task. Invoke delegate_task now with the concrete task from the user. Do not replace the task with an operational-status or readiness report.\n\n"
        } else {
            explicitToolDirective = ""
        }

        if !attachments.isEmpty {
            guard isMultimodalAttachmentSupported() else {
                onUpdate("Error: On-device multimodal vision is not supported on this macOS build.")
                return nil
            }
            let genID = AgentSignpost.begin("NativeGenerate", detail: "multimodal")
            defer { AgentSignpost.end("NativeGenerate", genID) }
            let poiID = OSSignpostID(log: agentPointsOfInterestLog)
            os_signpost(.begin, log: agentPointsOfInterestLog, name: "Generate", signpostID: poiID)
            defer { os_signpost(.end, log: agentPointsOfInterestLog, name: "Generate", signpostID: poiID) }
            // On macOS 27 beta 4, multimodal streaming can also hang, so use
            // respond(to:) directly and surface any output before falling back.
            do {
                let attachmentNotes = if attachments.isEmpty {
                    ""
                } else {
                    "\n" + attachments.map { _ in "[image attachment]" }.joined(separator: "\n")
                }
                let multimodalPrompt = Prompt("\(promptWithContext)\(attachmentNotes)")
                let timeoutSeconds = timeoutOverride ?? 90
                let coordinator = PromptCancellationCoordinator()
                let responseText: String = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        coordinator.setContinuation(continuation)

                        let responseTask = Task { @MainActor in
                            do {
                                let result: String
                                if let customResponder {
                                    result = try await customResponder(multimodalPrompt, resolvedOptions)
                                } else if let testResponder = Self.testResponder {
                                    result = try await testResponder(multimodalPrompt, resolvedOptions)
                                } else if let session {
                                    result = try await AFMCallSerializer.shared.withExclusiveLock {
                                        try await session.respond(to: multimodalPrompt, options: resolvedOptions).content
                                    }
                                } else {
                                    throw NSError(
                                        domain: "NativeAppleEngine",
                                        code: -1,
                                        userInfo: [NSLocalizedDescriptionKey: "LanguageModelSession is not initialized."]
                                    )
                                }
                                coordinator.resume(returning: result)
                            } catch {
                                coordinator.resume(throwing: error)
                            }
                        }

                        let timeoutTask = Task {
                            do {
                                try await Task.sleep(for: .seconds(timeoutSeconds))
                                coordinator.resume(throwing: NSError(
                                    domain: "NativeAppleEngine",
                                    code: Int(timeoutSeconds),
                                    userInfo: [NSLocalizedDescriptionKey: "On-device multimodal response timed out after \(timeoutSeconds) seconds."]
                                ))
                            } catch {
                                // Task.sleep cancelled
                            }
                        }

                        coordinator.setTasks(responseTask: responseTask, timeoutTask: timeoutTask)
                    }
                } onCancel: {
                    coordinator.cancel()
                }
                let text = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    onUpdate(text)
                    if customSession == nil, let id = orchestrator.activeAssistantMessageId {
                        orchestrator.updateMessage(id: id, content: text)
                        orchestrator.updateMessage(id: id, isStreaming: false)
                    }
                    AgentSignpost.event("NativeGenerate.Complete", detail: "multimodal (respond-direct)")
                    return nil
                }
            } catch {
                Logger.provider.error("Native multimodal respond(to:) failed: \(error.localizedDescription, privacy: .public)")
            }
            onUpdate("⚠️ The on-device model returned no output for this image. Switch Model Provider to “Local Ollama” or “Cloud Gemini” to continue.")
            return nil
        } else {
            // On macOS 27 beta 4, `streamResponse` hangs forever without ever
            // yielding or returning, so use `respond(to:)` directly, which DOES
            // yield a result on this beta. The app actually replies instead of
            // hanging on "thinking" or crashing on a nonexistent streaming API.
            //
            // Each turn is wrapped in a withThrowingTaskGroup timeout (90 s) so
            // that a hung model — AFM asset still downloading, beta instability,
            // or a CI environment where the model isn't installed — surfaces the
            // fallback onUpdate message instead of leaving the UI bubble empty
            // indefinitely. 90 s is well under the UI tests' 180 s total wait
            // and is also a production-quality safeguard.
            do {
                var fullText = ""
                var currentPrompt = SecretRedactor.redact(text: explicitToolDirective + promptWithContext)
                let maxTurns = 5

                for turn in 0..<maxTurns {
                    let turnPrompt = SecretRedactor.redact(text: currentPrompt)
                    let isTestMode = ProcessInfo.processInfo.environment["APEX_TEST_MODE"] == "1"
                    let defaultTimeout: TimeInterval = isTestMode ? 40 : (customSession == nil ? 180 : 90)
                    let timeoutSeconds = timeoutOverride ?? defaultTimeout
                    let coordinator = PromptCancellationCoordinator()
                    let responseText: String = try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            coordinator.setContinuation(continuation)

                            let responseTask = Task { @MainActor in
                                do {
                                    let result: String
                                    if let customResponder {
                                        result = try await customResponder(Prompt(turnPrompt), resolvedOptions)
                                    } else if let testResponder = Self.testResponder {
                                        result = try await testResponder(Prompt(turnPrompt), resolvedOptions)
                                    } else if let session {
                                        result = try await AFMCallSerializer.shared.withExclusiveLock {
                                            try await session.respond(to: turnPrompt, options: resolvedOptions).content
                                        }
                                    } else {
                                        throw NSError(
                                            domain: "NativeAppleEngine",
                                            code: -1,
                                            userInfo: [NSLocalizedDescriptionKey: "LanguageModelSession is not initialized."]
                                        )
                                    }
                                    coordinator.resume(returning: result)
                                } catch {
                                    coordinator.resume(throwing: error)
                                }
                            }

                            let timeoutTask = Task {
                                do {
                                    try await Task.sleep(for: .seconds(timeoutSeconds))
                                    coordinator.resume(throwing: NSError(
                                        domain: "NativeAppleEngine",
                                        code: Int(timeoutSeconds),
                                        userInfo: [NSLocalizedDescriptionKey: "On-device model response timed out after \(timeoutSeconds) seconds."]
                                    ))
                                } catch {
                                    // Task.sleep cancelled
                                }
                            }

                            coordinator.setTasks(responseTask: responseTask, timeoutTask: timeoutTask)
                        }
                    } onCancel: {
                        coordinator.cancel()
                    }
                    let text = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { break }

                    if fullText.isEmpty {
                        fullText = text
                    } else {
                        fullText += "\n\n" + text
                    }

                    onUpdate(fullText)
                    if customSession == nil, let id = orchestrator.activeAssistantMessageId {
                        orchestrator.updateMessage(id: id, content: fullText)
                    }

                    // Check if supervisor emitted text announcing future delegation or pseudo-status on turn 0 without having executed it
                    let lower = text.lowercased()
                    let announcesFutureDelegation = customSession == nil && turn == 0 && (
                        lower.contains("will now delegate")
                        || lower.contains("delegate these tasks")
                        || lower.contains("i will delegate")
                        || lower.contains("proceed to delegate")
                        || lower.contains("delegating these tasks")
                        || lower.contains("performing a deep-dive")
                        || lower.contains("currently mapping")
                        || lower.contains("mapping & analysis phase")
                        || lower.contains("has initiated a multi-dimensional audit")
                        || lower.contains("active audit progress")
                        || lower.contains("i am monitoring their progress")
                        || lower.contains("once they have completed their respective segments")
                        || lower.contains("auditing the \"trust boundaries\"")
                        || lower.contains("auditing the trust boundaries")
                        || lower.contains("running a series of \"execution paths\"")
                        || lower.contains("running a series of execution paths")
                        || lower.contains("dispatching the following specific tasks")
                        || lower.contains("awaiting the first wave of granular results")
                        || lower.contains("observing the concurrent output")
                        || lower.contains("i am now performing a direct")
                        || lower.contains("monitoring status")
                        || lower.contains("i am currently awaiting")
                    )

                    if announcesFutureDelegation && turn < maxTurns - 1 {
                        currentPrompt = "Proceed to execute the delegation immediately using `dispatch_swarm`, `delegate_task`, or `convene_meeting`. Do not merely state what you will do or narrate in-progress status in text; invoke the tool call now to perform the actions."
                        continue
                    } else {
                        break
                    }
                }

                if !fullText.isEmpty {
                    if customSession == nil, let id = orchestrator.activeAssistantMessageId {
                        orchestrator.updateMessage(id: id, content: fullText)
                        orchestrator.updateMessage(id: id, isStreaming: false)
                    }
                    AgentSignpost.event("NativeGenerate.Complete", detail: "chars=\(fullText.count) (respond-direct)")
                    return nil
                }
            } catch is CancellationError {
                Logger.provider.info("Native respond(to:) was cancelled.")
                return nil
            } catch {
                if Task.isCancelled {
                    Logger.provider.info("Native respond(to:) was cancelled during execution.")
                    return nil
                }
                Logger.provider.error("Native respond(to:) failed: \(error.localizedDescription, privacy: .public)")
            }
            guard !Task.isCancelled else { return nil }
            onUpdate("⚠️ The on-device model returned no output. This usually means its model asset is still downloading (enable Apple Intelligence in Settings → Siri and wait), or isn't available on this macOS build. Switch Model Provider to “Local Ollama” (if Ollama is running) or “Cloud Gemini” to continue.")
        }
        return nil
    }
}

// MARK: - Apple Foundation Models CLI Engine (/usr/bin/fm)

@MainActor
struct FMCLIAgentEngine: AgentEngine {
    let orchestrator: AgentOrchestrator
    let backend: FMCLILanguageModel.Backend

    var curatedKnowledge: CuratedSpaceKnowledge = .empty

    func makeProcess(
        prompt: String, hasAttachments: Bool, instructions: String, toolCallingMode: AgentToolCallingMode
    ) -> Process {
        let lowerPrompt = prompt.lowercased()
        let explicitlyNoTools = toolCallingMode == .disabled || !IntentToolSelector.shouldEnableTools(for: prompt, hasAttachments: hasAttachments)
            || lowerPrompt.contains("without tools")
            || lowerPrompt.contains("without running tools")
            || lowerPrompt.contains("without using tools")
            || lowerPrompt.contains("no tools")
            || lowerPrompt.contains("don't use tools")
            || lowerPrompt.contains("do not use tools")
            || lowerPrompt.contains("without running any tools")
            || (!hasAttachments && AgentOrchestrator.isConversationalGreetingOrSmallTalk(prompt))

        // On free-tier Apple accounts without the paid com.apple.developer.private-cloud-compute
        // provisioning profile, /usr/bin/fm --model pcc exits 1. Route cleanly to the licensed
        // on-device Apple Foundation Model (--model system) instead.
        let effectiveBackend: FMCLILanguageModel.Backend = (backend == .pcc && !AgentOrchestrator.isPrivateCloudComputeAvailable())
            ? .system
            : backend

        var args = ["respond", "--model", effectiveBackend.rawValue, "--no-stream"]
        let cleanInstructions = SecretRedactor.redact(text: instructions.trimmingCharacters(in: .whitespacesAndNewlines))
        if explicitlyNoTools {
            if effectiveBackend == .system, let reference = curatedKnowledge.referenceBlock {
                args += ["--instructions", SecretRedactor.redact(text: reference)]
            }
        } else if !cleanInstructions.isEmpty {
            args += ["--instructions", cleanInstructions]
            RunTraceSkillReceipt.noteSentContext(cleanInstructions)
        }
        args.append(SecretRedactor.redact(text: prompt.trimmingCharacters(in: .whitespacesAndNewlines)))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/fm")
        process.arguments = args
        process.standardInput = FileHandle.nullDevice

        return process
    }

    @discardableResult
    func streamResponse(
        prompt: String,
        attachments: [NSImage],
        history: [ChatMessage],
        instructions: String,
        toolCallingMode: AgentToolCallingMode,
        onUpdate: @MainActor @escaping (String) -> Void
    ) async throws -> TokenCountInfo? {
        let fmPath = "/usr/bin/fm"
        guard FileManager.default.fileExists(atPath: fmPath) else {
            throw NSError(
                domain: "FMCLIAgentEngine",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "fm CLI not found at /usr/bin/fm."]
            )
        }

        let process = makeProcess(
            prompt: prompt, hasAttachments: !attachments.isEmpty,
            instructions: instructions, toolCallingMode: toolCallingMode
        )
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw NSError(
                domain: "FMCLIAgentEngine",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "Failed to launch /usr/bin/fm: \(error.localizedDescription)"]
            )
        }

        let stdoutHandle = stdoutPipe.fileHandleForReading
        var accumulated = ""

        try await withTaskCancellationHandler {
            for try await line in stdoutHandle.bytes.lines {
                if Task.isCancelled {
                    if process.isRunning { process.terminate() }
                    throw CancellationError()
                }
                guard !line.isEmpty else { continue }
                accumulated += (accumulated.isEmpty ? "" : "\n") + line
                onUpdate(accumulated)
                if let id = orchestrator.activeAssistantMessageId {
                    orchestrator.updateMessage(id: id, content: accumulated)
                }
            }

            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let stderr = (String(data: stderrData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if accumulated.isEmpty {
                    throw NSError(
                        domain: "FMCLIAgentEngine",
                        code: 503,
                        userInfo: [NSLocalizedDescriptionKey: "fm (\(backend.rawValue)) exited \(process.terminationStatus): \(stderr)"]
                    )
                }
            }

            if !accumulated.isEmpty, let id = orchestrator.activeAssistantMessageId {
                orchestrator.updateMessage(id: id, content: accumulated)
                orchestrator.updateMessage(id: id, isStreaming: false)
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
        return nil
    }
}



// MARK: - Helper Utilities & JSON Schemas

func base64String(from image: NSImage) -> String? {
    guard let tiffData = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiffData),
          let pngData = bitmap.representation(using: .png, properties: [:]) else {
        return nil
    }
    return pngData.base64EncodedString()
}

@MainActor
func getParsedSchemas() -> [[String: Any]] {
    var array: [[String: Any]] = []
    var seenNames: Set<String> = []

    func appendIfUnique(_ dict: [String: Any]) {
        if let name = dict["name"] as? String {
            guard !seenNames.contains(name) else { return }
            seenNames.insert(name)
        }
        array.append(dict)
    }

    // Extract dynamic schemas from all active tools
    let orchestrator = MCPManager.shared.orchestrator
    for tool in orchestrator.allTools {
        if let jsonStr = tool.schemaJSON,
           let data = jsonStr.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            appendIfUnique(dict)
        }
    }

    // Fall back to the bundled static schemas if dynamic extraction is empty
    if array.isEmpty {
        if let url = Bundle.main.url(forResource: "ToolSchemas", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let staticList = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for dict in staticList {
                appendIfUnique(dict)
            }
        }
    }

    // Inject dynamic tools from toolbox
    let dynamicSchemas = DynamicToolbox.shared.dynamicTools.values.map { $0.schema }
    for dict in dynamicSchemas {
        appendIfUnique(dict)
    }
    return array
}

@MainActor
func getParsedGeminiFunctionDeclarations() -> [[String: Any]] {
    let schemas = getParsedSchemas()

    // Gemini wants uppercase types for properties, e.g. "STRING", "INTEGER", "BOOLEAN", "OBJECT"
    func convertTypesUppercase(_ dict: [String: Any]) -> [String: Any] {
        var copy = dict
        if let type = copy["type"] as? String {
            copy["type"] = type.uppercased()
        }
        if let properties = copy["properties"] as? [String: Any] {
            var newProps: [String: Any] = [:]
            for (k, v) in properties {
                if let vDict = v as? [String: Any] {
                    newProps[k] = convertTypesUppercase(vDict)
                } else {
                    newProps[k] = v
                }
            }
            copy["properties"] = newProps
        }
        return copy
    }

    return schemas.map { schema in
        var decl = schema
        if let params = decl["parameters"] as? [String: Any] {
            decl["parameters"] = convertTypesUppercase(params)
        }
        return decl
    }
}

@MainActor
func getParsedSchemasJSONData() -> Data {
    let schemas = getParsedSchemas()
    return (try? JSONSerialization.data(withJSONObject: schemas)) ?? Data()
}

@MainActor
func getParsedGeminiFunctionDeclarationsJSONData() -> Data {
    let decls = getParsedGeminiFunctionDeclarations()
    return (try? JSONSerialization.data(withJSONObject: decls)) ?? Data()
}

/// Checks at runtime if the on-device FoundationModels framework exports the expected symbol
/// for constructing an image Attachment. This prevents segmentation faults in environments/OS builds
/// where the multimodal symbols are missing or weak-linked.
public func isMultimodalAttachmentSupported() -> Bool {
    let symbol1 = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_$s16FoundationModels10AttachmentV01_aB7_AppKitAA05ImageC7ContentVRszrlE_11orientationACyAFGSo7NSImageC_So26CGImagePropertyOrientationVSgtcfC")
    let symbol2 = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_$s16FoundationModels10AttachmentVA2A05ImageC7ContentVRszrlE_11orientationACyAEGSo10CGImageRefa_So0G19PropertyOrientationVSgtcfC")
    return symbol1 != nil || symbol2 != nil
}
