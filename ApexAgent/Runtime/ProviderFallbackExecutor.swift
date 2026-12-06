import Foundation
import AppKit
import FoundationModels
import os

/// Records whether the current attempt forwarded the activated skill block.
/// The context stays in memory and is never written into the trace.
@MainActor
final class RunTraceSkillReceipt {
    @TaskLocal static var current: RunTraceSkillReceipt?
    private let expectedBlock: String
    private(set) var didForwardBlock = false

    init(expectedBlock: String) {
        self.expectedBlock = expectedBlock
    }

    static func noteSentContext(_ context: String) {
        guard let receipt = current, !receipt.expectedBlock.isEmpty else { return }
        if context.contains(receipt.expectedBlock) {
            receipt.didForwardBlock = true
        }
    }
}

// MARK: - Provider Fallback Executor
//
// Bounded runtime fallback executor that traverses candidate providers,
// classifies errors, handles timeouts/empty responses, emits transition events,
// and guarantees graceful terminal states without silent swallowed failures.

@MainActor
public final class ProviderFallbackExecutor {
    public static let shared = ProviderFallbackExecutor()
    private static let logger = Logger(subsystem: "com.apexagent.ApexAgent", category: "ProviderFallback")

    public init() {}

    /// No inference from missing token counters, candidate prices, or the
    /// legacy governance estimator, whose unknown-price fallback is also zero.
    static func recordableOnDeviceCost(
        provider: ModelProvider, usesDedicatedNativeSession: Bool
    ) -> Decimal? {
        switch provider {
        case .appleOnDevice where usesDedicatedNativeSession:
            // The executor supplied SystemLanguageModel.default explicitly.
            return .zero
        case .fmCLI:
            // ModelRegistry.engine always selects the FM CLI's .system backend.
            return .zero
        default:
            return nil
        }
    }

    /// Executes a request across an ordered chain of provider candidates with bounded fallback.
    func execute(
        candidates: [ProviderCandidate],
        prompt: String,
        attachments: [NSImage] = [],
        history: [ChatMessage] = [],
        instructions: String = "",
        toolCallingMode: AgentToolCallingMode = .auto,
        hostedInstructions: String? = nil,
        privateSpace: Bool = false,
        forceFreshOnDeviceSession: Bool = false,
        bot: BotProfile? = nil,
        session: LanguageModelSession? = nil,
        allowedTools: [String]? = nil,
        orchestrator: AgentOrchestrator,
        requestId: UUID = UUID(),
        traceAttribution: RunTraceModelAttribution? = nil,
        activatedSkillBlock: String = "",
        onEvent: (@Sendable (RuntimeEvent) -> Void)? = nil,
        onUpdate: (@Sendable (String) -> Void)? = nil
    ) async -> RuntimeTerminalState {
        let eligible: [ProviderCandidate]
        if forceFreshOnDeviceSession {
            eligible = candidates.filter { $0.provider == .appleOnDevice }
        } else {
            eligible = privateSpace ? candidates.filter { Self.canReceivePrivateContext($0.provider) } : candidates
        }
        let activeCandidates = ModelCircuitBreaker.shared.filterAvailableCandidates(candidates: eligible)
        guard !activeCandidates.isEmpty else {
            return .fallbackExhausted(errors: ["No provider candidates available"])
        }

        var attemptedErrors: [String] = []
        var previousProvider: ModelProvider?

        for (index, candidate) in activeCandidates.enumerated() {
            // Check cancellation before each attempt
            if Task.isCancelled {
                return .cancelled(reason: "Task was cancelled before invoking \(candidate.provider.displayName)")
            }

            if let prev = previousProvider {
                let lastErr = attemptedErrors.last ?? "Unknown error"
                onEvent?(.providerFallback(from: prev, to: candidate.provider, error: lastErr))
            } else {
                onEvent?(.providerSelected(provider: candidate.provider, reason: candidate.reason))
            }
            previousProvider = candidate.provider

            var accumulatedText = ""
            let attemptStartedAt = ContinuousClock.now

            let sendPrivateInstructions = Self.canReceivePrivateContext(candidate.provider)
            let attemptHistory = Self.historyForAttempt(provider: candidate.provider, history: history)
            let attemptInstructions = Self.instructionsForAttempt(
                provider: candidate.provider, local: instructions, hosted: hostedInstructions
            )
            let explicitNativeContext = candidate.provider == .appleOnDevice
                && (forceFreshOnDeviceSession || privateSpace || (hostedInstructions != nil && attemptInstructions != hostedInstructions))
            let attemptSession: LanguageModelSession?
            if explicitNativeContext {
                let profile = SpecializedAgentProfile(
                    instructions: attemptInstructions,
                    model: SystemLanguageModel.default,
                    toolCallingMode: toolCallingMode == .disabled ? .disallowed : .allowed,
                    orchestrator: orchestrator,
                    allowedTools: allowedTools ?? []
                )
                let transcript = orchestrator.sessionCoordinator.buildRehydratedTranscript(
                    messages: attemptHistory, instructions: attemptInstructions
                )
                attemptSession = LanguageModelSession(profile: profile, history: transcript)
            } else if candidate.provider == .applePCC, let hostedInstructions {
                let profile = SpecializedAgentProfile(
                    instructions: hostedInstructions,
                    model: PrivateCloudComputeLanguageModel(),
                    toolCallingMode: toolCallingMode == .disabled ? .disallowed : .allowed,
                    orchestrator: orchestrator,
                    allowedTools: allowedTools ?? [],
                    usePrivateCloudIfAvailable: true
                )
                let transcript = orchestrator.sessionCoordinator.buildRehydratedTranscript(
                    messages: attemptHistory, instructions: hostedInstructions
                )
                attemptSession = LanguageModelSession(profile: profile, history: transcript)
            } else if !sendPrivateInstructions {
                // An inherited session may already hold private context.
                attemptSession = nil
            } else {
                attemptSession = session
            }

            let engine = ModelRegistry.engine(
                for: candidate.provider,
                modelName: candidate.modelName,
                bot: bot,
                session: attemptSession,
                customSessionCarriesInstructions: explicitNativeContext,
                allowedTools: allowedTools ?? [],
                orchestrator: orchestrator
            )

            let skillReceipt = activatedSkillBlock.isEmpty ? nil : RunTraceSkillReceipt(expectedBlock: activatedSkillBlock)
            do {
                let capturedTokenCounts = try await RunTraceSkillReceipt.$current.withValue(skillReceipt) {
                    try await engine.streamResponse(
                        prompt: prompt,
                        attachments: attachments,
                        history: attemptHistory,
                        instructions: attemptInstructions,
                        toolCallingMode: toolCallingMode,
                        onUpdate: { partial in
                            accumulatedText = partial
                            if !partial.hasPrefix("⚠️ The on-device model returned no output") || index == activeCandidates.count - 1 {
                                onUpdate?(partial)
                                onEvent?(.streamingDelta(requestId: requestId, delta: partial))
                            }
                        }
                    )
                }

                let trimmed = accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !trimmed.hasPrefix("⚠️ The on-device model returned no output") {
                    let elapsedMs = self.elapsedMilliseconds(since: attemptStartedAt)
                    ModelCircuitBreaker.shared.recordSuccess(for: candidate.provider)
                    RunTraceManager.shared.recordModelCall(
                        model: candidate.provider.displayName,
                        prompt: prompt,
                        tokenCounts: capturedTokenCounts,
                        durationMs: elapsedMs,
                        costEstimateUSD: Self.recordableOnDeviceCost(
                            provider: candidate.provider, usesDedicatedNativeSession: explicitNativeContext
                        ),
                        origin: .confirmedExecution,
                        attribution: traceAttribution.map { attribution in
                            guard let matched = attribution.activatedSkillIDs else { return attribution }
                            return RunTraceModelAttribution(
                                spaceID: attribution.spaceID,
                                activatedSkillIDs: skillReceipt?.didForwardBlock == true ? matched : []
                            )
                        }
                    )

                    // Record actual spend at execution time for billed model calls (#181 Round 11)
                    let totalTokens = (capturedTokenCounts?.promptTokens ?? 0) + (capturedTokenCounts?.completionTokens ?? 0)
                    let actualCost = ModelRouter.shared.costFor(provider: candidate.provider, totalTokens: totalTokens)
                    if actualCost > 0.0 || totalTokens > 0 {
                        AgentGovernanceManager.shared.recordSpend(
                            agentId: bot?.name.lowercased() ?? "supervisor",
                            modelId: candidate.modelName ?? candidate.provider.displayName,
                            amount: actualCost,
                            tokens: totalTokens
                        )
                    }

                    Self.logger.info(
                        "Provider attempt succeeded: \(candidate.provider.displayName, privacy: .public) in \(elapsedMs, format: .fixed(precision: 1)) ms"
                    )
                    let finalState = RuntimeTerminalState.completed(output: trimmed)
                    onEvent?(.completed(requestId: requestId, state: finalState))
                    return finalState
                } else {
                    let emptyErr = "\(candidate.provider.displayName) produced an empty response."
                    ModelCircuitBreaker.shared.recordFailure(for: candidate.provider, errorMessage: emptyErr)
                    attemptedErrors.append(emptyErr)
                    Self.logger.warning(
                        "Provider attempt returned empty output: \(candidate.provider.displayName, privacy: .public) after \(self.elapsedMilliseconds(since: attemptStartedAt), format: .fixed(precision: 1)) ms"
                    )
                }
            } catch {
                let errorMsg = "\(candidate.provider.displayName) error: \(error.localizedDescription)"
                ModelCircuitBreaker.shared.recordFailure(for: candidate.provider, errorMessage: errorMsg)
                attemptedErrors.append(errorMsg)
                Self.logger.warning(
                    "Provider attempt failed: \(candidate.provider.displayName, privacy: .public) after \(self.elapsedMilliseconds(since: attemptStartedAt), format: .fixed(precision: 1)) ms"
                )
            }
        }

        let terminal = RuntimeTerminalState.fallbackExhausted(errors: attemptedErrors)
        onEvent?(.completed(requestId: requestId, state: terminal))
        return terminal
    }

    static func instructionsForAttempt(provider: ModelProvider, local: String, hosted: String?) -> String {
        canReceivePrivateContext(provider) ? local : (hosted ?? "")
    }

    static func historyForAttempt(provider: ModelProvider, history: [ChatMessage]) -> [ChatMessage] {
        // System history includes automatic local compaction summaries. Preserve
        // explicit conversation messages but never forward those system records.
        canReceivePrivateContext(provider) ? history : history.filter { $0.role != .system }
    }

    static func canReceivePrivateContext(_ provider: ModelProvider) -> Bool {
        provider == .appleOnDevice || provider == .fmCLI
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return (Double(duration.seconds) + Double(duration.attoseconds) / 1e18) * 1_000
    }
}
