import Foundation
import os

/// Host subprocess runner implementing pipe deadlock resistance and lifecycle management.
///
/// Designed during Deep Coverage Audit Batch 1 to prevent 64KB Darwin kernel pipe buffer
/// deadlocks via concurrent asynchronous pipe draining, combined with a SIGTERM/SIGKILL
/// watchdog escalation policy.
public enum ProcessRunner {

    private final class ProcessExecutionCoordinator: @unchecked Sendable {
        private struct State {
            var stdoutData = Data()
            var stderrData = Data()
            var stdoutFinished = false
            var stderrFinished = false
            var processFinished = false
            var isResumed = false
            var didTimeOut = false
            var continuation: CheckedContinuation<Void, Never>?

            mutating func checkNormalCompletion() -> CheckedContinuation<Void, Never>? {
                if stdoutFinished && stderrFinished && processFinished && !isResumed {
                    isResumed = true
                    let c = continuation
                    continuation = nil
                    return c
                }
                return nil
            }

            mutating func forceCompletion() -> CheckedContinuation<Void, Never>? {
                if !isResumed {
                    isResumed = true
                    let c = continuation
                    continuation = nil
                    return c
                }
                return nil
            }
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())

        func appendStdout(_ chunk: Data) {
            lock.withLock { $0.stdoutData.append(chunk) }
        }

        func appendStderr(_ chunk: Data) {
            lock.withLock { $0.stderrData.append(chunk) }
        }

        func finishStdout(processIsRunning: Bool) {
            let cont = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                state.stdoutFinished = true
                if !processIsRunning { state.processFinished = true }
                return state.checkNormalCompletion()
            }
            cont?.resume()
        }

        func finishStderr(processIsRunning: Bool) {
            let cont = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                state.stderrFinished = true
                if !processIsRunning { state.processFinished = true }
                return state.checkNormalCompletion()
            }
            cont?.resume()
        }

        func finishProcess() {
            let cont = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                state.processFinished = true
                return state.checkNormalCompletion()
            }
            cont?.resume()
        }

        // Record the deadline before signaling; a child can exit successfully
        // from SIGTERM and completion may resume before the watchdog finishes.
        func beginTimeout() -> Bool {
            lock.withLock { state in
                guard !state.isResumed, !(state.stdoutFinished && state.stderrFinished && state.processFinished) else {
                    return false
                }
                state.didTimeOut = true
                return true
            }
        }

        var didTimeOut: Bool { lock.withLock { $0.didTimeOut } }

        func forceFinish() {
            let cont = lock.withLock { $0.forceCompletion() }
            cont?.resume()
        }

        func setContinuation(_ continuation: CheckedContinuation<Void, Never>) {
            let shouldResumeImmediately: Bool = lock.withLock { state in
                if (state.stdoutFinished && state.stderrFinished && state.processFinished) || state.isResumed {
                    state.isResumed = true
                    state.continuation = nil
                    return true
                } else {
                    state.continuation = continuation
                    return false
                }
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }

        func results() -> (stdout: String, stderr: String) {
            lock.withLock { state in
                (String(data: state.stdoutData, encoding: .utf8) ?? "",
                 String(data: state.stderrData, encoding: .utf8) ?? "")
            }
        }
    }

    public static func runProcessSafely(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: TimeInterval = 600
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let result = await runProcessWithDeadline(
            executableURL: executableURL, arguments: arguments, timeoutSeconds: timeoutSeconds
        )
        return (result.exitCode, result.stdout, result.stderr)
    }

    static func runProcessWithDeadline(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async -> (exitCode: Int32, stdout: String, stderr: String, didTimeOut: Bool) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let coordinator = ProcessExecutionCoordinator()

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
                coordinator.finishStdout(processIsRunning: process.isRunning)
            } else {
                coordinator.appendStdout(chunk)
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
                coordinator.finishStderr(processIsRunning: process.isRunning)
            } else {
                coordinator.appendStderr(chunk)
            }
        }

        process.terminationHandler = { _ in
            coordinator.finishProcess()
        }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            return (-1, "", error.localizedDescription, false)
        }

        let timeoutTask = Task {
            do {
                try await Task.sleep(for: .seconds(timeoutSeconds))
            } catch {
                return
            }

            guard coordinator.beginTimeout() else { return }
            if process.isRunning {
                process.terminate()
                try? await Task.sleep(for: .seconds(2))
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }

            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()

            coordinator.forceFinish()
        }
        defer { timeoutTask.cancel() }

        await withCheckedContinuation { continuation in
            coordinator.setContinuation(continuation)
        }

        timeoutTask.cancel()

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        process.waitUntilExit()
        process.terminationHandler = nil

        let (stdout, stderr) = coordinator.results()
        return (process.terminationStatus, stdout, stderr, coordinator.didTimeOut)
    }
}

// MARK: - Lifecycle script hooks

/// Lifecycle events that can run a user script (first slice: tool completion and local file edits).
public enum LifecycleHookEvent: String, Codable, Sendable, CaseIterable {
    case afterTool = "after_tool"
    case afterFileEdit = "after_file_edit"
}

/// What the app does when a hook script exits non-zero or times out.
public enum LifecycleHookFailurePolicy: String, Codable, Sendable {
    /// Log the failure and continue the operation.
    case warn = "warn"
    /// Abort/return failure for the operation.
    case failRun = "fail_run"
}

public struct LifecycleHook: Codable, Sendable, Identifiable {
    public var id: UUID
    public var event: LifecycleHookEvent
    public var scriptPath: String
    public var timeoutSeconds: Double
    public var failurePolicy: LifecycleHookFailurePolicy
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        event: LifecycleHookEvent,
        scriptPath: String,
        timeoutSeconds: Double = 5,
        failurePolicy: LifecycleHookFailurePolicy = .warn,
        enabled: Bool = true
    ) {
        self.id = id
        self.event = event
        self.scriptPath = scriptPath
        self.timeoutSeconds = timeoutSeconds
        self.failurePolicy = failurePolicy
        self.enabled = enabled
    }
}

public struct LifecycleHookConfig: Codable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var hooks: [LifecycleHook]

    public init(version: Int = currentVersion, hooks: [LifecycleHook] = []) {
        self.version = version
        self.hooks = hooks
    }

    /// Default user config: Application Support/ApexAgent/hooks.json.
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ApexAgent/hooks.json")
    }

    public static func load(from url: URL) -> LifecycleHookConfig {
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(LifecycleHookConfig.self, from: data) else {
            return LifecycleHookConfig()
        }
        return config
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

public struct LifecycleHookResult: Sendable {
    public let hook: LifecycleHook
    public let exitCode: Int32
    public let didTimeOut: Bool
    public let stderr: String

    public var succeeded: Bool {
        exitCode == 0 && !didTimeOut
    }
}

public enum LifecycleHookRunOutcome: Sendable {
    case passed
    case failed(policy: LifecycleHookFailurePolicy, results: [LifecycleHookResult])

    public var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    public var failurePolicy: LifecycleHookFailurePolicy? {
        if case .failed(let policy, _) = self { return policy }
        return nil
    }
}

/// Executes user scripts directly (no shell interpolation) with a hard timeout.
/// The script receives exactly two argv values: the event name and the tool name.
///
/// Per-task hook runner override, used by integration tests so they cannot
/// mutate the process-wide shared runner.
enum LifecycleHookRunnerOverride {
    @TaskLocal static var runner: LifecycleHookRunner?
}

extension LifecycleHookRunner {
    static var current: LifecycleHookRunner {
        LifecycleHookRunnerOverride.runner ?? shared
    }
}

public actor LifecycleHookRunner {
    public static let shared = LifecycleHookRunner()

    private var configURL: URL

    public init(configURL: URL = LifecycleHookConfig.defaultURL) {
        self.configURL = configURL
    }

    public func setConfigURL(_ url: URL) {
        self.configURL = url
    }

    public func fire(event: LifecycleHookEvent, toolName: String) async -> LifecycleHookRunOutcome {
        let config = LifecycleHookConfig.load(from: configURL)
        let hooks = config.hooks.filter { $0.enabled && $0.event == event }

        var results: [LifecycleHookResult] = []
        var failurePolicy: LifecycleHookFailurePolicy?

        for hook in hooks {
            let url = URL(fileURLWithPath: hook.scriptPath)
            let result = await ProcessRunner.runProcessWithDeadline(
                executableURL: url,
                arguments: [event.rawValue, toolName],
                timeoutSeconds: max(0.1, hook.timeoutSeconds)
            )
            let hookResult = LifecycleHookResult(
                hook: hook,
                exitCode: result.exitCode,
                didTimeOut: result.didTimeOut,
                stderr: result.stderr
            )
            results.append(hookResult)
            if !hookResult.succeeded {
                failurePolicy = hook.failurePolicy
                if hook.failurePolicy == .failRun {
                    return .failed(policy: hook.failurePolicy, results: results)
                }
            }
        }

        if let failurePolicy {
            return .failed(policy: failurePolicy, results: results)
        }
        return .passed
    }
}

// MARK: - Gitleaks adapter (Campus Phase 0, #329)

/// One Gitleaks finding, reduced to the fields the audit surface needs.
public struct GitleaksFinding: Sendable, Codable, Equatable {
    public let ruleID: String
    public let description: String
    public let file: String
    public let startLine: Int?
    public let commit: String?
    public let match: String?
}

public enum GitleaksScanResult: Sendable {
    case findings([GitleaksFinding])
    case clean
    /// The scan did not complete (timeout, launch failure, or missing report).
    /// Deliberately distinct from `.clean` so partial coverage is never
    /// reported as zero findings (the HabitQuest e0f46595 timeout failure mode).
    case incomplete(reason: String)
}

public struct GitleaksAdapter: Sendable {
    public let executableURL: URL
    public let timeoutSeconds: TimeInterval

    public init(
        executableURL: URL = URL(fileURLWithPath: "/opt/homebrew/bin/gitleaks"),
        timeoutSeconds: TimeInterval = 120
    ) {
        self.executableURL = executableURL
        self.timeoutSeconds = timeoutSeconds
    }

    /// Scans a working tree (`gitleaks dir`) or a git revision
    /// (`gitleaks detect --log-opts`). Secrets are redacted in the report.
    public func scan(source: URL, revision: String? = nil) async -> GitleaksScanResult {
        let report = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gitleaks-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: report) }

        var arguments: [String]
        if let revision {
            arguments = ["detect", source.path, "--log-opts", revision,
                         "--report-format", "json", "--redact",
                         "--exit-code", "0", "--report-path", report.path]
        } else {
            arguments = ["dir", source.path,
                         "--report-format", "json", "--redact",
                         "--exit-code", "0", "--report-path", report.path]
        }

        let result = await ProcessRunner.runProcessWithDeadline(
            executableURL: executableURL,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds
        )

        guard !result.didTimeOut else {
            return .incomplete(reason: "gitleaks timed out after \(Int(timeoutSeconds))s; incomplete coverage, not zero findings")
        }
        guard let data = try? Data(contentsOf: report),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return .incomplete(reason: "gitleaks exited \(result.exitCode) without a readable report: \(result.stderr.prefix(300))")
        }

        switch parseFindings(raw) {
        case .parsed(let findings):
            return findings.isEmpty ? .clean : .findings(findings)
        case .unrecognized(let reason):
            return .incomplete(reason: "unrecognized gitleaks report shape: \(reason)")
        }
    }

    private enum ParsedFindings {
        case parsed([GitleaksFinding])
        case unrecognized(String)
    }

    private func parseFindings(_ raw: Any) -> ParsedFindings {
        if let array = raw as? [Any] {
            return .parsed(array.compactMap(Self.finding(from:)))
        }
        if let dict = raw as? [String: Any] {
            if let findings = dict["Findings"] as? [Any] { return .parsed(findings.compactMap(Self.finding(from:))) }
            if let results = dict["results"] as? [Any] { return .parsed(results.compactMap(Self.finding(from:))) }
            return .unrecognized("object has neither Findings nor results")
        }
        return .unrecognized("top-level JSON is \(type(of: raw)), expected an array or object")
    }

    private static func finding(from item: Any) -> GitleaksFinding? {
        guard let dict = item as? [String: Any] else { return nil }
        return GitleaksFinding(
            ruleID: dict["RuleID"] as? String ?? "",
            description: dict["Description"] as? String ?? "",
            file: dict["File"] as? String ?? "",
            startLine: dict["StartLine"] as? Int,
            commit: dict["Commit"] as? String,
            match: dict["Match"] as? String
        )
    }
}
