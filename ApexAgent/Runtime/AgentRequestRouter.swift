import Foundation
import AppKit
import FoundationModels

// MARK: - Canonical Agent Request Router
//
// Single request router and event dispatcher connecting all ingress points
// (GUI Bots, Legacy Chat, CLI, Gateway, Daemon, Routines, and App Intents)
// to candidate planning, tool governance, session task ownership, and lifecycle events.

@MainActor
public final class AgentRequestRouter {
    public static let shared = AgentRequestRouter()

    private var eventListeners: [(RuntimeEvent) -> Void] = []

    public init() {}

    // MARK: - Event Bus Subscription

    public func addEventListener(_ listener: @escaping (RuntimeEvent) -> Void) {
        eventListeners.append(listener)
    }

    public func broadcast(_ event: RuntimeEvent) {
        for listener in eventListeners {
            listener(event)
        }
    }

    // MARK: - Request Processing

    /// Dispatches an AgentRequest through candidate resolution, provider fallback, and tool governance.
    func route(
        _ request: AgentRequest,
        bot: BotProfile? = nil,
        session: LanguageModelSession? = nil,
        history: [ChatMessage] = [],
        instructions: String = "",
        hostedIngressInstructions: String? = nil,
        curatedLookup: CuratedSpaceKnowledge.Lookup? = nil,
        orchestrator: AgentOrchestrator,
        onEvent: (@Sendable (RuntimeEvent) -> Void)? = nil,
        onUpdate: (@Sendable (String) -> Void)? = nil
    ) async -> RuntimeTerminalState {
        // 0. Governance check on sender identity (#181)
        let effectiveSenderId: String = switch request.senderIdentity {
        case .archetype(let type): type.rawValue.lowercased()
        case .bot(_, let name): name.lowercased()
        case .orchestrator: "supervisor"
        case .custom(let s): s.lowercased()
        default: request.senderIdentity.displayName.lowercased()
        }

        let senderGovCheck = AgentGovernanceManager.shared.evaluateExecution(agentId: effectiveSenderId, estimatedCost: 0.0)
        if !senderGovCheck.allowed {
            let reason = senderGovCheck.refusalReason ?? "Agent '\(effectiveSenderId)' is blocked by governance policy."
            return .failed(error: reason, isRetryable: false)
        }

        // 1. Broadcast turn start
        let turnEvent = RuntimeEvent.turnStarted(requestId: request.id, conversationId: request.conversationId)
        broadcast(turnEvent)
        onEvent?(turnEvent)

        // 2. Validate the owning Space before either local lookup or model planning.
        let inheritedSpaceID = RunTraceContext.current?.usageSpaceID
        if let requested = request.spaceID, let inheritedSpaceID, requested != inheritedSpaceID {
            return .failed(error: "The request is not in its owning Space.", isRetryable: false)
        }
        let owningSpaceID = request.spaceID ?? inheritedSpaceID
        let owningSpace = owningSpaceID.flatMap { id in SpaceManager.shared.spaces.first { $0.id == id } }
        if owningSpaceID != nil && owningSpace == nil {
            return .failed(error: "The owning Space is not available.", isRetryable: false)
        }
        let workspacePath = owningSpace?.workspacePath ?? orchestrator.currentWorkspacePath
        let curatedKnowledge: CuratedSpaceKnowledge
        if let owningSpaceID {
            let directory = ApexAgentStoragePaths.directory("curated-knowledge")
            curatedKnowledge = await Task.detached(priority: .utility) {
                CuratedSpaceKnowledge.load(for: owningSpaceID, from: directory)
            }.value
        } else {
            curatedKnowledge = .empty
        }
        if let curatedLookup {
            guard owningSpaceID != nil else {
                let state = RuntimeTerminalState.failed(error: "Curated lookup requires an owning Space.", isRetryable: false)
                let event = RuntimeEvent.completed(requestId: request.id, state: state)
                broadcast(event)
                onEvent?(event)
                return state
            }
            // No model, tools or metadata substitutions on this path.
            let output = SecretRedactor.redact(
                text: curatedKnowledge.facts(for: curatedLookup).map(\.displayLine).joined(separator: "\n")
            )
            let state = RuntimeTerminalState.completed(output: output)
            let event = RuntimeEvent.completed(requestId: request.id, state: state)
            broadcast(event)
            onEvent?(event)
            return state
        }

        let archetypeName: String? = switch request.senderIdentity {
        case .archetype(let type): type.rawValue
        default: nil
        }
        let resolvedContext = AgentPrecedenceResolver.resolve(
            bot: bot,
            archetypeName: archetypeName,
            globalInstructions: instructions,
            globalProvider: ModelRegistry.activeProvider()
        )

        // Do not infer that a caller's full composed instructions are public.
        // A new or omitted ingress gets only the bot persona (or no shared context).
        let hostedBase = AgentPrecedenceResolver.resolve(
            bot: bot,
            archetypeName: archetypeName,
            globalInstructions: hostedIngressInstructions ?? bot?.hostedSystemInstructions ?? "",
            globalProvider: resolvedContext.effectiveProvider ?? ModelRegistry.activeProvider(),
            includeBotMemory: false
        ).effectiveInstructions
        let hostedInstructions = Self.applyingDirectAddressPolicy(
            base: AgentExecutionVerification.applyingDirective(to: hostedBase),
            isDirectMention: request.isDirectMention
        )
        var baseInstructions = resolvedContext.effectiveInstructions
        let skillContext = SkillCatalog.instructionContext(for: request.prompt, workspacePath: workspacePath)
        if !skillContext.text.isEmpty && !baseInstructions.contains(skillContext.text) {
            baseInstructions += "\n\n" + skillContext.text
        }

        let memoryTiers = await MainActor.run {
            SpaceMemoryTierManager.shared.buildComposedMemoryInstructions(space: owningSpace, workspacePath: workspacePath)
        }
        if !memoryTiers.isEmpty {
            let sections = memoryTiers.components(separatedBy: "\n\n===")
            for section in sections {
                let firstLine = section.components(separatedBy: "\n").first ?? ""
                let header = section.hasPrefix("===") ? firstLine : "===" + firstLine
                if !header.isEmpty && !baseInstructions.contains(header) {
                    let block = section.hasPrefix("===") ? section : "===" + section
                    baseInstructions += "\n\n" + block
                }
            }
        }

        let retrievedContext = await MainActor.run {
            let query = request.intentText.isEmpty ? request.prompt : request.intentText
            return SpaceMemoryTierManager.shared.retrieveRelevantContext(
                query: query,
                space: owningSpace,
                workspacePath: workspacePath,
                limit: 3
            )
        }
        if !retrievedContext.isEmpty && !baseInstructions.contains("=== RETRIEVED MEMORY CONTEXT") {
            baseInstructions += "\n\n" + retrievedContext
        }

        let verifiedInstructions = AgentExecutionVerification.applyingDirective(
            to: baseInstructions
        )
        let effectiveInstructions = Self.applyingDirectAddressPolicy(
            base: verifiedInstructions,
            isDirectMention: request.isDirectMention
        )
        let effectiveProvider = resolvedContext.effectiveProvider
        // Intent gating MUST run against the originating user utterance, not the
        // model-facing prompt. Spaces/group chat pass a synthesized transcript
        // scaffold whose boilerplate ("delegate", "meeting", teammate @handles)
        // would otherwise read as tool intent on every single turn and inject the
        // coordination pack regardless of what the human actually asked.
        let requestedToolCallingMode: AgentToolCallingMode = if request.toolCallingMode == .auto {
            IntentToolSelector.shouldEnableTools(
                for: request.intentText,
                hasAttachments: !request.attachments.isEmpty
            ) ? .auto : .disabled
        } else {
            request.toolCallingMode
        }

        let selectedTools: [String]? = Self.resolveEffectiveAllowedTools(
            resolvedContext: resolvedContext,
            toolCallingMode: requestedToolCallingMode,
            intentText: request.intentText,
            isDirectMention: request.isDirectMention
        )
        let explicitAccessibilityOnly = IntentToolSelector.requestsAccessibilityOnly(request.intentText)
        let requiresGuestDesktop = owningSpaceID != nil || SpaceDesktopToolBoundary.requiresGuest
        let desktopToolPlan = SpaceDesktopToolBoundary.toolPlan(
            from: selectedTools, mode: requestedToolCallingMode, requiresGuest: requiresGuestDesktop
        )
        let effectiveAllowedTools = desktopToolPlan.tools
        let effectiveToolCallingMode = Self.accessibilityOnlyToolMode(
            isExplicit: explicitAccessibilityOnly,
            requested: desktopToolPlan.mode, allowedTools: effectiveAllowedTools
        )

        // Secrets hygiene: credentials never enter model context (issue #108).
        // Ensure prompt, instructions, and conversation history are redacted before passing to models.
        let sanitizedPrompt = SecretRedactor.redact(text: request.prompt)
        let sanitizedInstructions = SecretRedactor.redact(text: effectiveInstructions)
        let sanitizedHistory = history.map { msg in
            ChatMessage(
                id: msg.id,
                role: msg.role,
                content: SecretRedactor.redact(text: msg.content),
                isStreaming: msg.isStreaming,
                attachments: msg.attachments
            )
        }

        // 3. Build candidate chain
        let candidates: [ProviderCandidate]
        if explicitAccessibilityOnly {
            candidates = Self.accessibilityOnlyCandidates()
        } else if owningSpaceID != nil {
            candidates = Self.privateSpaceCandidates(preferred: effectiveProvider ?? .autoPicker)
        } else {
            candidates = ModelRegistry.buildCandidateChain(
                preferred: effectiveProvider,
                bot: bot,
                prompt: sanitizedPrompt,
                history: sanitizedHistory,
                instructions: sanitizedInstructions,
                tools: effectiveAllowedTools ?? [],
                hasAttachments: !request.attachments.isEmpty
            )
        }

        // 4. Execute with bounded fallback
        let terminalState = await SpaceDesktopToolBoundary.$spaceOwned.withValue(requiresGuestDesktop) {
            await ProviderFallbackExecutor.shared.execute(
                candidates: candidates,
                prompt: sanitizedPrompt,
                attachments: request.attachments,
                history: sanitizedHistory,
                instructions: sanitizedInstructions,
                toolCallingMode: effectiveToolCallingMode,
                hostedInstructions: SecretRedactor.redact(text: hostedInstructions),
                privateSpace: owningSpaceID != nil,
                curatedKnowledge: curatedKnowledge,
                forceFreshOnDeviceSession: explicitAccessibilityOnly,
                bot: bot,
                session: session,
                allowedTools: effectiveAllowedTools,
                orchestrator: orchestrator,
                requestId: request.id,
                traceAttribution: RunTraceModelAttribution(spaceID: owningSpaceID, activatedSkillIDs: skillContext.activatedIDs),
                activatedSkillBlock: skillContext.activatedIDs.isEmpty ? "" : SecretRedactor.redact(text: skillContext.text),
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.broadcast(event)
                    }
                    onEvent?(event)
                },
                onUpdate: onUpdate
            )
        }

        // 4. Broadcast terminal event
        let completionEvent = RuntimeEvent.completed(requestId: request.id, state: terminalState)
        broadcast(completionEvent)
        onEvent?(completionEvent)

        // 5. Cleanup session lifecycle
        SessionLifecycleManager.shared.unregister(sessionId: request.conversationId)

        return terminalState
    }

    /// A turn explicitly scoped to macOS accessibility uses a fresh on-device
    /// profile, never an inherited session or a backend that can widen its tool set.
    static func accessibilityOnlyCandidates() -> [ProviderCandidate] {
        [ProviderCandidate(provider: .appleOnDevice, reason: "Accessibility-only: on-device", priority: 1)]
    }

    static func accessibilityOnlyToolMode(
        isExplicit: Bool, requested: AgentToolCallingMode, allowedTools: [String]?
    ) -> AgentToolCallingMode {
        if isExplicit && (allowedTools?.isEmpty ?? true) { return .disabled }
        return requested
    }

    /// Full Space turns contain a private transcript before provider selection;
    /// they must never fall back to a hosted or configurable network endpoint.
    static func privateSpaceCandidates(preferred: ModelProvider) -> [ProviderCandidate] {
        let provider: ModelProvider = preferred == .fmCLI ? .fmCLI : .appleOnDevice
        return [ProviderCandidate(provider: provider, reason: "Private Space: on-device only", priority: 1)]
    }

    // MARK: - Direct-Address Policy (extracted for unit testing)

    /// Appends the direct-address directive when a human explicitly @mentioned
    /// the agent. Idempotent so repeated routing cannot stack the directive.
    static func applyingDirectAddressPolicy(base: String, isDirectMention: Bool) -> String {
        guard isDirectMention else { return base }
        if base.contains(AgentRequest.directAddressDirective) { return base }
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AgentRequest.directAddressDirective }
        return trimmed + "\n\n" + AgentRequest.directAddressDirective
    }

    /// Resolves the final tool allowlist for a turn.
    ///
    /// Two invariants this function owns:
    /// 1. Gating/selection is computed from `intentText` (the human utterance),
    ///    never the model-facing transcript scaffold.
    /// 2. On a direct @mention, every delegation tool is withheld regardless of
    ///    how it entered the list — otherwise the agent responds with
    ///    "I'll have <teammate> handle that" instead of doing the work.
    static func resolveEffectiveAllowedTools(
        resolvedContext: ResolvedAgentContext,
        toolCallingMode: AgentToolCallingMode,
        intentText: String,
        isDirectMention: Bool
    ) -> [String]? {
        if IntentToolSelector.requestsAccessibilityOnly(intentText) {
            guard toolCallingMode != .disabled, !IntentToolSelector.isExplicitlyNoTools(intentText) else { return [] }
            let configured = resolvedContext.effectiveAllowedTools
            if !configured.isEmpty {
                return IntentToolSelector.accessibilityOnly(from: configured)
            }
            return IntentToolSelector.selectRelevantToolNames(for: intentText, allSchemas: getParsedSchemas())
        }

        var base: [String]

        switch resolvedContext.source {
        case .archetype, .botProfileOverride:
            let configured = resolvedContext.effectiveAllowedTools.filter {
                !AgentRuntimeCoordination.delegationTools.contains($0)
            }
            if configured.isEmpty {
                guard toolCallingMode != .disabled else { return [] }
                base = IntentToolSelector.selectRelevantToolNames(
                    for: intentText,
                    allSchemas: getParsedSchemas()
                )
            } else {
                base = configured
            }

        case .globalDefault:
            guard !resolvedContext.effectiveAllowedTools.isEmpty else {
                guard toolCallingMode != .disabled else { return [] }
                base = IntentToolSelector.selectRelevantToolNames(
                    for: intentText,
                    allSchemas: getParsedSchemas()
                )
                break
            }
            base = resolvedContext.effectiveAllowedTools
        }

        guard isDirectMention else { return base }
        return base.filter { !AgentRuntimeCoordination.delegationTools.contains($0) }
    }
}
