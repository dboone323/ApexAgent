import Foundation
import Darwin

/// Information about a recovered stale in-progress job.
public struct StaleJobRecovery: Sendable, Equatable {
    public let projectPath: String
    public let originalFileURL: URL
    public let recoveredFileURL: URL
    public let jobName: String
    public let reportURL: URL
    /// Affirmative classification behind the recovery (see `ClaimClassification`).
    public let classification: ClaimClassification
    public let classificationDetail: String

    public init(
        projectPath: String,
        originalFileURL: URL,
        recoveredFileURL: URL,
        jobName: String,
        reportURL: URL,
        classification: ClaimClassification,
        classificationDetail: String
    ) {
        self.projectPath = projectPath
        self.originalFileURL = originalFileURL
        self.recoveredFileURL = recoveredFileURL
        self.jobName = jobName
        self.reportURL = reportURL
        self.classification = classification
        self.classificationDetail = classificationDetail
    }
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

// MARK: - Claim metadata & affirmative recovery classification

/// Ownership metadata recorded beside an in-progress claim.
///
/// The in-progress file remains the hard lease: the owner holds an exclusive flock on
/// that inode for as long as it owns the claim. This sidecar records *who* holds it and
/// *how recently* it has been heard from, so recovery can affirmatively classify an
/// abandoned claim instead of inferring death from the absence of a lock.
public struct ClaimMetadata: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let host: String
    public let pid: Int32
    public let state: ClaimState
    public let jobID: String
    public let jobName: String
    /// When the claim was created (UTC).
    public let startedAt: Date
    /// Last liveness confirmation (UTC). A running claim advances this while executing.
    public let heartbeatAt: Date

    public init(
        schemaVersion: Int = ClaimMetadata.currentSchemaVersion,
        host: String,
        pid: Int32,
        state: ClaimState,
        jobID: String,
        jobName: String,
        startedAt: Date,
        heartbeatAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.host = host
        self.pid = pid
        self.state = state
        self.jobID = jobID
        self.jobName = jobName
        self.startedAt = startedAt
        self.heartbeatAt = heartbeatAt
    }

    /// Copy with a different state/heartbeat, used to promote a claim to running.
    public func with(state: ClaimState? = nil, heartbeatAt: Date) -> ClaimMetadata {
        ClaimMetadata(
            host: host,
            pid: pid,
            state: state ?? self.state,
            jobID: jobID,
            jobName: jobName,
            startedAt: startedAt,
            heartbeatAt: heartbeatAt
        )
    }

    public func ageSeconds(at date: Date) -> Double {
        max(0, date.timeIntervalSince(startedAt))
    }

    public func heartbeatAgeSeconds(at date: Date) -> Double {
        max(0, date.timeIntervalSince(heartbeatAt))
    }

    public func write(to url: URL) throws {
        try Self.jsonEncoder.encode(self).write(to: url, options: .atomic)
    }

    public static func load(from url: URL) -> ClaimMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? jsonDecoder.decode(ClaimMetadata.self, from: data)
    }

    /// Writes a brand-new sidecar without ever replacing an existing one, so a claim
    /// can never be silently re-owned by a second worker.
    public func writeNew(to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try Self.jsonEncoder.encode(self).write(to: temporary, options: .atomic)
        guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EEXIST)
        }
    }

    public static var jsonEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static var jsonDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Phase of a claim's lifecycle as recorded in its sidecar.
public enum ClaimState: String, Codable, Sendable, Equatable {
    /// Claimed but not yet executing; no heartbeat is required because the inode
    /// lease, not the sidecar, protects a never-started job.
    case claimed
    /// Executing (or waiting for the gate slot while holding the claim lease);
    /// the owner advances `heartbeatAt` while it runs.
    case running
}

/// Affirmative classification of why a claim can be recovered.
public enum ClaimClassification: String, Sendable, Equatable {
    /// The recorded owner is alive and heartbeating within its limits: keep it.
    case liveOwner
    /// The recorded PID is not running: the owner is gone.
    case deadProcess
    /// The owner stopped heartbeating long enough to be gone.
    case staleHeartbeat
    /// The claim has been open longer than the maximum lifetime.
    case expiredClaim
    /// Never started; its inode lease is free, so no execution can be protected.
    case claimedLeaseReleased
    /// Metadata belongs to another machine; cannot affirm ownership locally.
    case foreignHost
    /// Missing, corrupt, or unsupported metadata: ambiguous, keep for inspection.
    case unknownMetadata
    /// Legacy claim with no sidecar; the free inode lease and slot are the only evidence.
    case leaseFreeNoMetadata
}

public struct ClaimVerdict: Sendable, Equatable {
    public let classification: ClaimClassification
    public let shouldRecover: Bool
    public let detail: String
}

/// Pure classification decisions, kept separate from the filesystem so they can be
/// reasoned about and tested without queues or clocks.
public enum ClaimClassifier {
    public static func classify(
        metadata: ClaimMetadata?,
        localHost: String,
        now: Date,
        heartbeatTimeout: TimeInterval,
        maxClaimLifetime: TimeInterval,
        isProcessAlive: (Int32) -> Bool
    ) -> ClaimVerdict {
        guard let metadata else {
            return ClaimVerdict(
                classification: .leaseFreeNoMetadata,
                shouldRecover: true,
                detail: "no claim metadata; inode lease and gate slot are free"
            )
        }
        guard metadata.schemaVersion == ClaimMetadata.currentSchemaVersion else {
            return ClaimVerdict(
                classification: .unknownMetadata,
                shouldRecover: false,
                detail: "unsupported claim schema \(metadata.schemaVersion)"
            )
        }
        guard metadata.host == localHost else {
            return ClaimVerdict(
                classification: .foreignHost,
                shouldRecover: false,
                detail: "claim belongs to host '\(metadata.host)'"
            )
        }
        guard isProcessAlive(metadata.pid) else {
            return ClaimVerdict(
                classification: .deadProcess,
                shouldRecover: true,
                detail: "owner pid \(metadata.pid) is not running"
            )
        }
        switch metadata.state {
        case .claimed:
            // Never started: there is no execution to protect, and the inode lease
            // is free, so the claim can be preserved as stale-recovered for review.
            return ClaimVerdict(
                classification: .claimedLeaseReleased,
                shouldRecover: true,
                detail: "claim was never started and its inode lease is free"
            )
        case .running:
            let heartbeatAge = metadata.heartbeatAgeSeconds(at: now)
            let claimAge = metadata.ageSeconds(at: now)
            if heartbeatAge > heartbeatTimeout {
                return ClaimVerdict(
                    classification: .staleHeartbeat,
                    shouldRecover: true,
                    detail: "heartbeat is \(Int(heartbeatAge))s old (limit \(Int(heartbeatTimeout))s)"
                )
            }
            if claimAge > maxClaimLifetime {
                return ClaimVerdict(
                    classification: .expiredClaim,
                    shouldRecover: true,
                    detail: "claim has been open \(Int(claimAge))s (limit \(Int(maxClaimLifetime))s)"
                )
            }
            return ClaimVerdict(
                classification: .liveOwner,
                shouldRecover: false,
                detail: "owner pid \(metadata.pid) is alive and last heartbeated \(Int(heartbeatAge))s ago"
            )
        }
    }
}

/// PID liveness used by the classifier. `ESRCH` is definitively dead; any other
/// failure (e.g. `EPERM` on another user's process) means the PID exists, which is
/// treated as alive so recovery fails closed instead of guessing.
enum ProcessLiveness {
    static func isAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }
}

/// Moves a claim sidecar beside a recovered job. The recovered job is the durable
/// artifact; a sidecar that cannot be moved must not roll back recovery.
private func moveClaimMetadata(_ url: URL, to destination: URL) {
    try? FileManager.default.removeItem(at: destination)
    guard renamex_np(url.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
        return
    }
}

/// Actor managing the Gate Queue lifecycle, strict machine-wide serialization,
/// log streaming, sentinel emission, and report generation.
public actor GateQueueWorker {
    public private(set) var registeredProjects: [URL]
    public let lock: GateSlotLock
    public let analyzer: GateLogAnalyzer
    /// How often a running claim refreshes its heartbeat sidecar.
    public let claimHeartbeatInterval: TimeInterval
    /// Silence after which a running claim's heartbeat is considered stale.
    public let claimHeartbeatTimeout: TimeInterval
    /// Maximum age of a claim before it is expired regardless of heartbeats.
    public let maxClaimLifetime: TimeInterval
    // The kernel releases a claim on process exit, even if the worker is interrupted.
    private var claims: [URL: FileHandle] = [:]

    public init(
        registeredProjects: [URL] = [],
        lock: GateSlotLock = GateSlotLock(),
        analyzer: GateLogAnalyzer = GateLogAnalyzer(),
        claimHeartbeatInterval: TimeInterval = 2,
        claimHeartbeatTimeout: TimeInterval = 60,
        maxClaimLifetime: TimeInterval = 12 * 3600
    ) {
        self.registeredProjects = registeredProjects
        self.lock = lock
        self.analyzer = analyzer
        self.claimHeartbeatInterval = claimHeartbeatInterval
        self.claimHeartbeatTimeout = claimHeartbeatTimeout
        self.maxClaimLifetime = maxClaimLifetime
    }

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

                    let metadataURL = item.deletingPathExtension().appendingPathExtension("claim.json")
                    let sidecarExists = FileManager.default.fileExists(atPath: metadataURL.path)
                    let metadata = ClaimMetadata.load(from: metadataURL)
                    let verdict: ClaimVerdict
                    if sidecarExists && metadata == nil {
                        // A sidecar that exists but cannot be parsed is ambiguous,
                        // not a legacy claim: never rename it automatically.
                        verdict = ClaimVerdict(
                            classification: .unknownMetadata,
                            shouldRecover: false,
                            detail: "claim metadata is present but unreadable or invalid"
                        )
                    } else {
                        verdict = ClaimClassifier.classify(
                            metadata: metadata,
                            localHost: ProcessInfo.processInfo.hostName,
                            now: Date(),
                            heartbeatTimeout: claimHeartbeatTimeout,
                            maxClaimLifetime: maxClaimLifetime,
                            isProcessAlive: { ProcessLiveness.isAlive(pid: $0) }
                        )
                    }
                    // Only an affirmative abandonment may move the claim. A live
                    // owner, a foreign host, or ambiguous metadata is left untouched.
                    guard verdict.shouldRecover else { continue }

                    let baseName = String(name.dropLast(suffix.count))
                    let recoveredURL = queueDir.appendingPathComponent("\(baseName).stale-recovered.json")
                    let recoveredMetadataURL = recoveredURL.deletingPathExtension()
                        .appendingPathExtension("claim.json")
                    let reportURL = queueDir.appendingPathComponent("\(baseName)-stale-recovery.md")

                    let formatter = ISO8601DateFormatter()
                    formatter.formatOptions = [.withInternetDateTime]
                    let nowStr = formatter.string(from: Date())
                    let ownerLines: String
                    if let metadata {
                        ownerLines = """
                        - **Owner Host:** `\(metadata.host)`
                        - **Owner PID:** `\(metadata.pid)`
                        - **Claim Started:** \(formatter.string(from: metadata.startedAt))
                        - **Last Heartbeat:** \(formatter.string(from: metadata.heartbeatAt))
                        - **Claim Age:** \(Int(metadata.ageSeconds(at: Date())))s
                        - **Heartbeat Age:** \(Int(metadata.heartbeatAgeSeconds(at: Date())))s
                        """
                    } else {
                        ownerLines = "- **Owner Metadata:** none (legacy claim)"
                    }

                    let reportContent = """
                    # Stale In-Progress Gate Job Recovery

                    - **Project:** `\(projectURL.path)`
                    - **Stale Job File:** `\(name)`
                    - **Recovered File:** `\(recoveredURL.lastPathComponent)`
                    - **Detected At:** \(nowStr)
                    - **Classification:** `\(verdict.classification.rawValue)`
                    - **Classification Detail:** \(verdict.detail)

                    ## Owner Evidence
                    \(ownerLines)

                    ## Status
                    This job was found in an `in-progress` state during worker startup and was affirmatively classified as `\(verdict.classification.rawValue)`: \(verdict.detail)

                    Per Worker Semantics, this job has been preserved as `\(recoveredURL.lastPathComponent)` and will **not** be silently re-run or dropped. Manual inspection or resubmission is required.
                    """

                    guard stillOwns(item, handle: lease),
                          renamex_np(item.path, recoveredURL.path, UInt32(RENAME_EXCL)) == 0 else { continue }
                    // Keep the owner evidence beside the recovered job when possible.
                    if let metadata {
                        moveClaimMetadata(metadataURL, to: recoveredMetadataURL)
                    }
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
                        reportURL: reportURL,
                        classification: verdict.classification,
                        classificationDetail: verdict.detail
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
        let metadataURL = inProgressURL.deletingPathExtension().appendingPathExtension("claim.json")

        // Existing ownership evidence is never replaced or deleted. If a sidecar is
        // already present, leave the pending job untouched rather than clobbering
        // another attempt's metadata.
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            return nil
        }

        guard let lease = reserve(sourceURL), stillOwns(sourceURL, handle: lease) else { return nil }

        // Claim the inode first, then publish ownership metadata. A metadata write
        // failure rolls the claim back to pending instead of leaving an orphan that
        // no classifier can affirm and no worker can safely re-run.
        let now = Date()
        let metadata = ClaimMetadata(
            host: ProcessInfo.processInfo.hostName,
            pid: getpid(),
            state: .claimed,
            jobID: pendingItem.spec.id,
            jobName: pendingItem.spec.jobName,
            startedAt: now,
            heartbeatAt: now
        )

        guard renamex_np(sourceURL.path, inProgressURL.path, UInt32(RENAME_EXCL)) == 0 else {
            return nil
        }
        do {
            try metadata.writeNew(to: metadataURL)
        } catch {
            if renamex_np(inProgressURL.path, sourceURL.path, UInt32(RENAME_EXCL)) == 0 {
                // Deliberately do not remove metadataURL: it may be pre-existing
                // ownership evidence this worker did not create.
                try? lease.close()
            }
            return nil
        }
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
        guard stillOwns(inProgressURL, handle: lease) else {
            // The claim is no longer ours; drop only our stale lease entry.
            if let current = claims[inProgressURL], current === lease {
                claims[inProgressURL] = nil
            }
            lock.release()
            throw CocoaError(.fileReadNoSuchFile)
        }

        defer { lock.release() }

        // Publish the running state before any work starts. A metadata write failure
        // must never fall through to execution: the claim stays intact, the slot is
        // released, and ownership cannot transfer silently.
        let claimMetadataURL = inProgressURL.deletingPathExtension().appendingPathExtension("claim.json")
        guard let existingMetadata = ClaimMetadata.load(from: claimMetadataURL) else {
            throw GateEvidenceError(jobID: spec.id, processExitCode: nil, stage: "claim-metadata",
                                    detail: "claim metadata is missing; refusing to execute")
        }
        let promotedMetadata = existingMetadata.with(state: .running, heartbeatAt: Date())
        do {
            try promotedMetadata.write(to: claimMetadataURL)
        } catch {
            throw GateEvidenceError(jobID: spec.id, processExitCode: nil, stage: "claim-metadata",
                                    detail: "cannot refresh claim metadata before execution: \(error.localizedDescription)")
        }

        // From here the claim is owned by this execution. If metadata promotion
        // failed above, the inode lease is deliberately retained so recovery cannot
        // move a claim this worker still owns.
        defer {
            if let current = claims[inProgressURL], current === lease {
                claims[inProgressURL] = nil
            }
        }

        // Heartbeat the claim for as long as this job runs so a live owner is never
        // mistaken for a dead one. The inode lease remains the hard ownership token.
        let heartbeatURL = claimMetadataURL
        let heartbeatNanos = UInt64(max(0.5, claimHeartbeatInterval) * 1_000_000_000)
        let heartbeatTask = Task.detached {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: heartbeatNanos) } catch { break }
                guard let current = ClaimMetadata.load(from: heartbeatURL) else { break }
                try? current.with(heartbeatAt: Date()).write(to: heartbeatURL)
            }
        }
        defer { heartbeatTask.cancel() }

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
