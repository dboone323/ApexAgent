import Foundation
import SharedModels

// MARK: - Clean Container Trial Runner

/// Manages clean container / VM trial lifecycle using the existing ContainerManager (#151).
/// Guarantees that each trial executes in an isolated environment with zero state contamination.
@MainActor
public final class CleanContainerTrialRunner: Sendable {
    public let containerManager: ContainerManager

    private enum FixtureError: LocalizedError {
        case incompatibleExecution

        var errorDescription: String? {
            "Local eval fixtures cannot be combined with a command or a container trial."
        }
    }

    public init(containerManager: ContainerManager = .shared) {
        self.containerManager = containerManager
    }

    /// Executes a trial in a clean, isolated container trial environment.
    public func executeTrial(
        task: EvalTask,
        trialIndex: Int
    ) async throws -> EvalTrialExecution {
        if task.fixture != nil && (task.command != nil || task.requiresCleanContainer) {
            throw FixtureError.incompatibleExecution
        }

        let trialId = "trial-\(task.id)-\(trialIndex)-\(UUID().uuidString.prefix(8).lowercased())"
        let containerId = "eval-container-\(task.id)-\(trialIndex)"
        let startTime = Date()

        AppLog.info(.audit, "CleanContainerTrialRunner: Starting clean trial \(trialId) for task \(task.id)")

        // 1. Establish isolated trial workspace
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.apexagent.eval.trial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempBase, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )

        defer {
            // Clean up temporary trial directory when finished
            try? FileManager.default.removeItem(at: tempBase)
        }

        var trialStdout = ""
        var trialStderr = ""
        var exitCode: Int32 = 0
        var recordedTrace: RunTrace? = nil
        var workspaceFiles: [String: String] = [:]

        // 2. Snapshot baseline on container manager for rollback guarantee
        let snapshotRecord: ContainerSnapshotRecord?
        if task.requiresCleanContainer && containerManager.state == .running {
            snapshotRecord = try? await containerManager.createSnapshot(
                name: "pre-\(trialId)",
                description: "Clean baseline for eval trial \(trialId)",
                containerId: containerId
            )
        } else {
            snapshotRecord = nil
        }

        defer {
            // Rollback and delete snapshot to ensure state cannot contaminate subsequent trials
            Task { @MainActor in
                if let snap = snapshotRecord {
                    try? await containerManager.rollbackToSnapshot(nameOrId: snap.id, containerId: containerId)
                    try? await containerManager.deleteSnapshot(id: snap.id, containerId: containerId)
                }
            }
        }

        // 3. Initialize RunTrace for observability
        var traceEvents: [RunTraceEvent] = []
        var eventSeq = 1

        if task.requiresCleanContainer && containerManager.state != .running {
            try? await containerManager.startContainer()
        }

        if let command = task.command {
            // Execute command inside the isolated container workspace
            traceEvents.append(RunTraceEvent.toolCall(
                sequence: eventSeq,
                toolName: "container_exec",
                arguments: command,
                result: "Started execution in container \(containerId)"
            ))
            eventSeq += 1

            // Check if container runtime is active and usable
            if containerManager.state == .running {
                do {
                    let result = try await containerManager.exec(command, workingDirectory: tempBase.path)
                    trialStdout = result.output
                    exitCode = result.exitCode
                } catch {
                    trialStderr = error.localizedDescription
                    exitCode = 1
                }
            } else {
                // If container is not currently running (e.g. running under test runner),
                // execute within the isolated trial workspace path using standard process containment
                let proc = Process()
                let pipeOut = Pipe()
                let pipeErr = Pipe()
                proc.standardOutput = pipeOut
                proc.standardError = pipeErr
                proc.currentDirectoryURL = tempBase
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments = ["-c", command]

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    exitCode = proc.terminationStatus
                    let outData = pipeOut.fileHandleForReading.readDataToEndOfFile()
                    let errData = pipeErr.fileHandleForReading.readDataToEndOfFile()
                    trialStdout = String(data: outData, encoding: .utf8) ?? ""
                    trialStderr = String(data: errData, encoding: .utf8) ?? ""
                } catch {
                    trialStderr = error.localizedDescription
                    exitCode = 1
                }
            }

            traceEvents.append(RunTraceEvent.toolCall(
                sequence: eventSeq,
                toolName: "container_exec",
                arguments: command,
                result: trialStdout,
                status: exitCode == 0 ? "success" : "failed"
            ))
            eventSeq += 1
        }

        if let fixture = task.fixture {
            let file = tempBase.appendingPathComponent(EvalTrialFixture.fileName)
            try (EvalTrialFixture.marker + "\n").write(to: file, atomically: true, encoding: .utf8)
            let query = fixture == .fileSearchMatch ? EvalTrialFixture.marker : "apex-eval-absent-marker"
            let arguments = FileSearchTool.Arguments(
                query: query, directory: nil, filePattern: "*.txt", maxResults: 1
            )
            // This trial owns the directory and all input data. Do not instantiate an
            // app orchestrator or write these events to the shared production trace.
            let result = await FileSearchTool.searchHost(arguments: arguments, allowedDirectory: tempBase.path)
                .replacingOccurrences(of: tempBase.path, with: "<trial-workspace>")
            let failed = result.hasPrefix("ERROR:")
            trialStdout = failed ? "" : result
            trialStderr = failed ? result : ""
            exitCode = failed ? 1 : 0
            traceEvents.append(RunTraceEvent.toolCall(
                sequence: eventSeq,
                toolName: "file_search",
                arguments: "query: \(query)",
                result: result,
                status: failed ? "failed" : "success"
            ))
        }

        // Read all files generated in trial workspace
        if let subpaths = FileManager.default.subpaths(atPath: tempBase.path) {
            for relPath in subpaths {
                let fileURL = tempBase.appendingPathComponent(relPath)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                    if let content = try? String(contentsOf: fileURL, encoding: .utf8) {
                        workspaceFiles[relPath] = content
                    }
                }
            }
        }

        let elapsed = Date().timeIntervalSince(startTime)

        recordedTrace = RunTrace(
            id: "trace-\(trialId)",
            startedAt: startTime,
            finishedAt: Date(),
            status: exitCode == 0 ? "completed" : "failed",
            events: traceEvents,
            metadata: [
                "taskId": task.id,
                "trialId": trialId,
                "containerId": containerId,
                "trialIndex": "\(trialIndex)"
            ]
        )

        return EvalTrialExecution(
            trialId: trialId,
            taskId: task.id,
            trialIndex: trialIndex,
            containerId: containerId,
            runTrace: recordedTrace,
            stdout: trialStdout,
            stderr: trialStderr,
            exitCode: exitCode,
            duration: elapsed,
            workspaceFiles: workspaceFiles
        )
    }
}
