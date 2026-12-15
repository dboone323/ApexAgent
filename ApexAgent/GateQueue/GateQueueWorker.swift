import Foundation
import Darwin

/// Information about a recovered stale in-progress job.
public struct StaleJobRecovery: Sendable, Equatable {
    public let projectPath: String
    public let originalFileURL: URL
    public let recoveredFileURL: URL
    public let jobName: String
    public let reportURL: URL
}

/// A gate command may have exited successfully even when its receipt was lost.
public struct GateEvidenceError: LocalizedError, Sendable {
    public let jobID: String
    public let processExitCode: Int32?
    public let stage: String
    public let detail: String

    public var errorDescription: String? {
        let outcome = processExitCode.map { "process exit \($0)" } ?? "not started"
        return "Gate evidence failure for \(jobID) at \(stage) (\(outcome)): \(detail)"
    }
}

/// Actor managing the Gate Queue lifecycle, strict machine-wide serialization,
/// log streaming, sentinel emission, and report generation.
public actor GateQueueWorker {
    public private(set) var registeredProjects: [URL]
    public let lock: GateSlotLock
    public let analyzer: GateLogAnalyzer
    // The kernel releases a claim on process exit, even if the worker is interrupted.
    private var claims: [URL: FileHandle] = [:]

    private func reserve(_ url: URL) -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return handle
    }

    private func stillOwns(_ url: URL, handle: FileHandle) -> Bool {
        var held = stat()
        var current = stat()
        return fstat(handle.fileDescriptor, &held) == 0 && lstat(url.path, &current) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    public init(
        registeredProjects: [URL] = [],
        lock: GateSlotLock = GateSlotLock(),
        analyzer: GateLogAnalyzer = GateLogAnalyzer()
    ) {
        self.registeredProjects = registeredProjects
        self.lock = lock
        self.analyzer = analyzer
    }

    /// Registers a project directory for queue polling.
    public func registerProject(at url: URL) {
        let standard = url.standardizedFileURL
        if !registeredProjects.contains(standard) {
            registeredProjects.append(standard)
        }
    }

    /// Unregisters a project directory.
    public func unregisterProject(at url: URL) {
        let standard = url.standardizedFileURL
        registeredProjects.removeAll { $0 == standard }
    }

    // MARK: - Startup & Recovery (§Intake Lifecycle)

    /// Scans registered projects for any stale `.in-progress` jobs from previous interrupted runs.
    /// Emits a recovery report and renames them to `.stale-recovered.json` so they are never silently re-run or dropped.
    @discardableResult
    public func recoverStaleInProgressJobs() -> [StaleJobRecovery] {
        var recoveries: [StaleJobRecovery] = []

        for projectURL in registeredProjects {
            let queueDir = GateJobSpec.queueDirectory(for: projectURL.path)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: queueDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for item in items {
                let name = item.lastPathComponent
                let suffix = ".in-progress.json"
                if name.hasSuffix(suffix) {
                    // A live worker holds this inode even before it acquires the gate
                    // slot. Leave ambiguous files and active legacy slots alone.
                    guard let lease = reserve(item) else { continue }
                    defer { withExtendedLifetime(lease) {} }
                    guard !lock.isLocked, stillOwns(item, handle: lease),
                          let data = try? Data(contentsOf: item),
                          (try? GateJobSpec.fromJSONData(data)) != nil else { continue }
                    let baseName = String(name.dropLast(suffix.count))

                    let recoveredURL = queueDir.appendingPathComponent("\(baseName).stale-recovered.json")
                    let reportURL = queueDir.appendingPathComponent("\(baseName)-stale-recovery.md")

                    // Write recovery notification report
                    let formatter = ISO8601DateFormatter()
                    formatter.formatOptions = [.withInternetDateTime]
                    let nowStr = formatter.string(from: Date())

                    let reportContent = """
                    # Stale In-Progress Gate Job Recovery

                    - **Project:** `\(projectURL.path)`
                    - **Stale Job File:** `\(name)`
                    - **Recovered File:** `\(recoveredURL.lastPathComponent)`
                    - **Detected At:** \(nowStr)

                    ## Status
                    This job was found in an `in-progress` state during worker startup, indicating that a previous worker process or machine crashed or was interrupted while processing this job.

                    Per Worker Semantics, this job has been preserved as `\(recoveredURL.lastPathComponent)` and will **not** be silently re-run or dropped. Manual inspection or resubmission is required.
                    """

                    guard stillOwns(item, handle: lease),
                          renamex_np(item.path, recoveredURL.path, UInt32(RENAME_EXCL)) == 0 else { continue }
                    do {
                        try reportContent.write(to: reportURL, atomically: true, encoding: .utf8)
                    } catch {
                        // Keep the recovered job, but do not advertise a missing report.
                        continue
                    }

                    recoveries.append(StaleJobRecovery(
                        projectPath: projectURL.path,
                        originalFileURL: item,
                        recoveredFileURL: recoveredURL,
                        jobName: baseName,
                        reportURL: reportURL
                    ))
                }
            }
        }

        return recoveries
    }

    // MARK: - Polling & Queue Inspection

    /// Item in the pending queue.
    public struct PendingQueueItem: Sendable {
        public let fileURL: URL
        public let spec: GateJobSpec
        public let fileCreationDate: Date
    }

    /// Finds all pending jobs across registered projects, ordered strictly by submission timestamp.
    public func findPendingJobs() -> [PendingQueueItem] {
        var pending: [PendingQueueItem] = []

        for projectURL in registeredProjects {
            let queueDir = GateJobSpec.queueDirectory(for: projectURL.path)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: queueDir,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for fileURL in items {
                let name = fileURL.lastPathComponent

                // Pending jobs are .json files that are NOT in-progress, completed, recovered, or reports
                guard name.hasSuffix(".json"),
                      !name.contains(".in-progress"),
                      !name.contains(".completed"),
                      !name.contains(".stale-recovered"),
                      !name.contains(".done") else {
                    continue
                }

                if let data = try? Data(contentsOf: fileURL),
                   let spec = try? GateJobSpec.fromJSONData(data) {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
                    let creationDate = (attrs?[.creationDate] as? Date) ?? spec.submittedAt
                    pending.append(PendingQueueItem(
                        fileURL: fileURL,
                        spec: spec,
                        fileCreationDate: creationDate
                    ))
                }
            }
        }

        // Strictly order by submittedAt / creationDate (FIFO queue)
        return pending.sorted {
            if $0.spec.submittedAt != $1.spec.submittedAt {
                return $0.spec.submittedAt < $1.spec.submittedAt
            }
            return $0.fileCreationDate < $1.fileCreationDate
        }
    }

    /// Claims a pending job atomically by renaming its file to `.in-progress.json`.
    /// Returns the new in-progress file URL, or nil if claiming failed (e.g. another worker claimed it).
    public func claim(pendingItem: PendingQueueItem) -> URL? {
        let sourceURL = pendingItem.fileURL
        let queueDir = sourceURL.deletingLastPathComponent()
        let filename = sourceURL.deletingPathExtension().lastPathComponent
        let inProgressURL = queueDir.appendingPathComponent("\(filename).in-progress.json")

        guard let lease = reserve(sourceURL), stillOwns(sourceURL, handle: lease),
              renamex_np(sourceURL.path, inProgressURL.path, UInt32(RENAME_EXCL)) == 0 else { return nil }
        claims[inProgressURL] = lease
        return inProgressURL
    }

    // MARK: - Job Execution (§Worker Semantics 1–4)

    /// Executes a claimed job under the gate lock, streaming log output, writing sentinel and report.
    /// If slot is busy, waits until slot becomes free.
    public func executeJob(
        spec: GateJobSpec,
        inProgressURL: URL,
        lockWaitTimeout: TimeInterval? = nil
    ) async throws -> GateJobReport {
        let queueDir = inProgressURL.deletingLastPathComponent()
        let targetURL = URL(fileURLWithPath: spec.targetProject, isDirectory: true)

        guard !spec.id.isEmpty, !spec.id.contains("/"), !spec.id.contains("\0") else {
            throw GateEvidenceError(jobID: spec.id, processExitCode: nil, stage: "identity", detail: "Invalid job ID")
        }
        let baseFilePrefix = "gate-\(spec.id)"
        let completedURL = inProgressURL.deletingPathExtension().deletingPathExtension()
            .appendingPathExtension("completed.json")
        let logFileURL = queueDir.appendingPathComponent("\(baseFilePrefix).log")
        let sentinelFileURL = queueDir.appendingPathComponent("\(baseFilePrefix).log.done")
        let reportFileURL = queueDir.appendingPathComponent("\(baseFilePrefix)-report.md")

        // 1. Strict serialization via GateSlotLock: wait-instead-of-stop
        let ownerTag = "gate-queue-worker-\(spec.jobName)-\(spec.id.prefix(8))"
        guard let lease = claims[inProgressURL], stillOwns(inProgressURL, handle: lease) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        // A failed slot acquisition leaves the claim with this worker for retry.
        try await lock.acquire(owner: ownerTag, maxWaitTime: lockWaitTimeout)
        defer { claims[inProgressURL] = nil }
        guard stillOwns(inProgressURL, handle: lease) else {
            lock.release()
            throw CocoaError(.fileReadNoSuchFile)
        }

        defer { lock.release() }

        var status: Int32?
        func evidence<T>(_ stage: String, _ operation: () throws -> T) throws -> T {
            do {
                return try operation()
            } catch {
                throw GateEvidenceError(jobID: spec.id, processExitCode: status,
                                        stage: stage, detail: error.localizedDescription)
            }
        }

        func validateClaim() throws {
            let claimed = try GateJobSpec.fromJSONData(Data(contentsOf: inProgressURL))
            // Normalize submittedAt to the queue's ISO-8601 wire precision.
            guard inProgressURL.lastPathComponent.hasSuffix(".in-progress.json"),
                  try claimed.toJSONData() == spec.toJSONData() else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        let startTime = Date()
        let logHandle = try evidence("reserve") {
            try validateClaim()
            for url in [sentinelFileURL, reportFileURL, completedURL] where FileManager.default.fileExists(atPath: url.path) {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
            }
            let fd = open(logFileURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        // 3. Execution without shell interpolation
        let process = Process()
        process.currentDirectoryURL = targetURL

        guard !spec.gateCommand.isEmpty else {
            throw NSError(domain: "GateQueueWorker", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "gateCommand is empty"
            ])
        }

        let executable = spec.gateCommand[0]
        if executable.hasPrefix("/") || executable.hasPrefix("./") || executable.hasPrefix("../") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = Array(spec.gateCommand.dropFirst())
        } else {
            // Use /usr/bin/env to resolve executable in PATH without shell interpolation
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = spec.gateCommand
        }

        process.standardOutput = logHandle
        process.standardError = logHandle

        try process.run()
        process.waitUntilExit()
        let processExitCode = process.terminationStatus
        status = processExitCode
        let logString = try evidence("log") {
            try logHandle.synchronize()
            var original = stat()
            var current = stat()
            guard fstat(logHandle.fileDescriptor, &original) == 0,
                  lstat(logFileURL.path, &current) == 0,
                  original.st_dev == current.st_dev, original.st_ino == current.st_ino,
                  current.st_nlink == 1 else { throw CocoaError(.fileReadCorruptFile) }
            try logHandle.close()
            return try String(contentsOf: logFileURL, encoding: .utf8)
        }

        let duration = Date().timeIntervalSince(startTime)
        let completedAt = Date()

        // Load baseline if provided
        var baseline: GateBaseline? = nil
        if let baselinePath = spec.baselineFile, !baselinePath.isEmpty {
            let baselineURL: URL
            if baselinePath.hasPrefix("/") {
                baselineURL = URL(fileURLWithPath: baselinePath)
            } else {
                baselineURL = targetURL.appendingPathComponent(baselinePath)
            }
            baseline = try evidence("baseline") { try GateBaseline.load(from: baselineURL) }
        }

        // 3. Log analysis & effective exit code (never report 0 when xcodebuild printed ** TEST FAILED **)
        let analysis = analyzer.analyze(log: logString, baseline: baseline)

        let hasXcodebuildTestFailedLine = logString
            .components(separatedBy: .newlines)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "** TEST FAILED **" }
        let effectiveExitCode: Int32
        if processExitCode == 0 && (hasXcodebuildTestFailedLine || (analysis.totals?.failed ?? 0) > 0) {
            effectiveExitCode = 1
        } else {
            effectiveExitCode = processExitCode
        }

        // Write sibling .done sentinel: "<exit code> <UTC timestamp>\n"
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let sentinelText = "\(effectiveExitCode) \(isoFormatter.string(from: completedAt))\n"

        let report = GateJobReport(
            jobSpec: spec,
            exitCode: effectiveExitCode,
            duration: duration,
            logFileURL: logFileURL,
            sentinelFileURL: sentinelFileURL,
            reportFileURL: reportFileURL,
            completedAt: completedAt,
            analysis: analysis
        )
        try evidence("claim") { try validateClaim() }
        // A command may have created the destination after reservation. Do not
        // publish a successful sentinel for an already occupied completion.
        try evidence("completion") {
            if FileManager.default.fileExists(atPath: completedURL.path) {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: completedURL.path])
            }
        }
        try evidence("report") { try report.writeReport() }
        try evidence("sentinel") {
            try GateJobReport.publish(sentinelText, to: sentinelFileURL)
        }
        try evidence("completion") {
            try validateClaim()
            guard try Data(contentsOf: sentinelFileURL) == Data(sentinelText.utf8),
                  try Data(contentsOf: reportFileURL) == Data(report.renderMarkdown().utf8),
                  try Data(contentsOf: logFileURL, options: .mappedIfSafe).elementsEqual(logString.utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try GateJobReport.moveExclusively(inProgressURL, to: completedURL)
        }

        return report
    }

    /// Processes the next pending job across registered projects.
    /// Returns the report if a job was found and executed, or nil if the queue was empty.
    public func processNextPendingJob(lockWaitTimeout: TimeInterval? = nil) async throws -> GateJobReport? {
        let pending = findPendingJobs()
        guard let nextItem = pending.first else {
            return nil
        }

        guard let inProgressURL = claim(pendingItem: nextItem) else {
            // If claiming failed, another worker or thread claimed it
            return nil
        }

        return try await executeJob(
            spec: nextItem.spec,
            inProgressURL: inProgressURL,
            lockWaitTimeout: lockWaitTimeout
        )
    }

    /// Drains all currently pending jobs one by one in strict submission order.
    public func drainQueue(lockWaitTimeout: TimeInterval? = nil) async throws -> [GateJobReport] {
        var reports: [GateJobReport] = []
        while let report = try await processNextPendingJob(lockWaitTimeout: lockWaitTimeout) {
            reports.append(report)
        }
        return reports
    }

    /// Runs the polling loop on a specified interval until stopped.
    public func runPollLoop(
        intervalSeconds: TimeInterval = 60,
        stopCondition: @Sendable () -> Bool
    ) async throws -> [GateJobReport] {
        var allReports: [GateJobReport] = []
        _ = recoverStaleInProgressJobs()

        while !stopCondition() {
            let reports = try await drainQueue()
            allReports.append(contentsOf: reports)

            if stopCondition() { break }

            let sleepNanos = UInt64(intervalSeconds * 1_000_000_000)
            try await Task.sleep(nanoseconds: sleepNanos)
        }

        return allReports
    }
}
