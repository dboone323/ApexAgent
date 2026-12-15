import Foundation
import Darwin

// MARK: - Durable Long Run Checkpoint Store (Issue #77)

struct LongRunAudit: Encodable, Sendable {
    struct Entry: Encodable, Sendable {
        enum State: String, CaseIterable, Encodable, Sendable {
            case queued, paused, interrupted, completed, failed, budgetExceeded
            case processPresentUnverified, processAbsent, processUnverified
            case unreadable
        }

        let runId: UUID
        let state: State
        let savedAt: Date?
        let sequence: Int?
        let budgetType: LongRunBudgetType?
    }

    let readComplete: Bool
    let entries: [Entry]

    struct Summary: Encodable, Sendable {
        enum Disposition: String, Encodable, Sendable {
            case incompleteEvidence, reviewNeeded, queuedCheckpoints, noQueuedCheckpoints
        }

        let readComplete: Bool
        let checkpointCount: Int
        let countsByState: [String: Int]
        let disposition: Disposition
    }

    struct NextAction: Encodable, Equatable, Sendable {
        enum Action: String, Encodable, Sendable {
            case verifyCheckpointEvidence, reviewBlockers, reviewQueuedWork, noPendingWork
        }

        let action: Action
        let blockedCountsByState: [String: Int]
        let queuedCount: Int
        let readComplete: Bool
    }

    /// Advisory only. Presence of a process or a queued checkpoint never
    /// grants authority to launch, resume, or act on it.
    var nextAction: NextAction {
        let snapshot = summary
        let action: NextAction.Action
        switch snapshot.disposition {
        case .incompleteEvidence: action = .verifyCheckpointEvidence
        case .reviewNeeded: action = .reviewBlockers
        case .queuedCheckpoints: action = .reviewQueuedWork
        case .noQueuedCheckpoints: action = .noPendingWork
        }
        let blocked = snapshot.countsByState.filter {
            $0.value > 0 && $0.key != Entry.State.queued.rawValue && $0.key != Entry.State.completed.rawValue
        }
        return NextAction(action: action, blockedCountsByState: blocked,
                          queuedCount: snapshot.countsByState[Entry.State.queued.rawValue, default: 0],
                          readComplete: snapshot.readComplete)
    }

    // Saved checkpoint state is not a launch decision or proof of ownership.
    var summary: Summary {
        var counts = Dictionary(uniqueKeysWithValues: Entry.State.allCases.map { ($0.rawValue, 0) })
        var requiresReview = false
        for entry in entries {
            counts[entry.state.rawValue, default: 0] += 1
            switch entry.state {
            case .queued, .completed, .unreadable:
                break
            case .paused, .interrupted, .failed, .budgetExceeded,
                 .processPresentUnverified, .processAbsent, .processUnverified:
                requiresReview = true
            }
        }

        let disposition: Summary.Disposition
        if !readComplete || counts[Entry.State.unreadable.rawValue, default: 0] > 0 {
            disposition = .incompleteEvidence
        } else if requiresReview {
            disposition = .reviewNeeded
        } else if counts[Entry.State.queued.rawValue, default: 0] > 0 {
            disposition = .queuedCheckpoints
        } else {
            disposition = .noQueuedCheckpoints
        }
        return Summary(readComplete: readComplete, checkpointCount: entries.count,
                       countsByState: counts, disposition: disposition)
    }
}

extension LongRunAudit {
    struct BudgetStopSummary: Encodable, Sendable {
        let readComplete: Bool
        let unreadableCheckpointCount: Int
        let observedBudgetStopCount: Int
        let observedCountsByType: [String: Int]
    }

    /// Describes persisted budget stops; never inspects a live budget or authorizes a retry.
    var budgetStops: BudgetStopSummary {
        let types: [LongRunBudgetType] = [.time, .tokens, .steps]
        var counts = Dictionary(uniqueKeysWithValues: types.map { ($0.rawValue, 0) })
        var unreadable = 0
        for entry in entries {
            if entry.state == .unreadable { unreadable += 1 }
            if entry.state == .budgetExceeded, let type = entry.budgetType {
                counts[type.rawValue, default: 0] += 1
            }
        }
        return BudgetStopSummary(
            readComplete: readComplete, unreadableCheckpointCount: unreadable,
            observedBudgetStopCount: counts.values.reduce(0, +), observedCountsByType: counts
        )
    }
}

private struct LongRunAuditCheckpoint: Decodable {
    struct Status: Decodable {
        let kind: String
        let budgetType: LongRunBudgetType?
    }

    let runId: UUID
    let status: Status
    let sequenceNumber: Int
    let savedAt: Date
    let processId: Int32

    var auditState: LongRunAudit.Entry.State {
        switch status.kind {
        case "queued": .queued
        case "paused": .paused
        case "interrupted": .interrupted
        case "completed": .completed
        case "failed": .failed
        case "budgetExceeded": status.budgetType == nil ? .unreadable : .budgetExceeded
        case "running": processState
        default: .unreadable
        }
    }

    private var processState: LongRunAudit.Entry.State {
        guard processId > 0 else { return .processUnverified }
        // A PID can be reused; existence alone never verifies that the run owns it.
        if Darwin.kill(processId, 0) == 0 { return .processPresentUnverified }
        return errno == ESRCH ? .processAbsent : .processUnverified
    }
}

/// Actor responsible for persisting, indexing, and recovering long run checkpoints.
public actor LongRunCheckpointStore {
    public static let shared = LongRunCheckpointStore()

    public let baseDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else if let env = ProcessInfo.processInfo.environment["APEX_LONG_RUNS_DIR"], !env.isEmpty {
            self.baseDirectory = URL(fileURLWithPath: env, isDirectory: true)
        } else {
            self.baseDirectory = ApexAgentStoragePaths.directory("long_runs")
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    /// Directory for a specific run.
    public func runDirectory(for runId: UUID) -> URL {
        baseDirectory.appendingPathComponent(runId.uuidString, isDirectory: true)
    }

    /// Path to the latest checkpoint for a run.
    public func latestCheckpointURL(for runId: UUID) -> URL {
        runDirectory(for: runId).appendingPathComponent("checkpoint.json")
    }

    /// Path to the immutable spec for a run.
    public func specURL(for runId: UUID) -> URL {
        runDirectory(for: runId).appendingPathComponent("spec.json")
    }

    /// Path to historical sequenced checkpoints.
    public func historyDirectory(for runId: UUID) -> URL {
        runDirectory(for: runId).appendingPathComponent("checkpoints", isDirectory: true)
    }

    public func save(checkpoint: LongRunCheckpoint) throws {
        do {
            try publish(checkpoint)
        } catch {
            throw LongRunCoordinatorError.checkpointSaveFailed(
                "Run \(checkpoint.runId), sequence \(checkpoint.sequenceNumber). Reconcile before retrying. \(error.localizedDescription)"
            )
        }
    }

    private func publish(_ checkpoint: LongRunCheckpoint) throws {
        let runDir = runDirectory(for: checkpoint.runId)
        let histDir = historyDirectory(for: checkpoint.runId)
        let fm = FileManager.default

        if !fm.fileExists(atPath: histDir.path) {
            try fm.createDirectory(at: histDir, withIntermediateDirectories: true)
        }

        let latestFile = latestCheckpointURL(for: checkpoint.runId)
        if fm.fileExists(atPath: latestFile.path) {
            guard let previous = loadLatestCheckpoint(runId: checkpoint.runId),
                  previous.runId == checkpoint.runId,
                  previous.sequenceNumber < checkpoint.sequenceNumber else {
                throw CocoaError(.fileWriteFileExists)
            }
        }

        // 1. Ensure spec is written
        let specFile = specURL(for: checkpoint.runId)
        if !fm.fileExists(atPath: specFile.path) {
            let specData = try encoder.encode(checkpoint.spec)
            try specData.write(to: specFile, options: .atomic)
        }

        // 2. Encode checkpoint
        let data = try encoder.encode(checkpoint)

        // Publish complete history without replacing an occupied slot. If the
        // latest pointer fails, preserve the snapshot for reconciliation.
        let snapshot = histDir.appendingPathComponent(String(format: "%06lld.json", Int64(checkpoint.sequenceNumber)))
        let staging = histDir.appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? fm.removeItem(at: staging) }
        try data.write(to: staging, options: .withoutOverwriting)
        try fm.linkItem(at: staging, to: snapshot)
        try data.write(to: latestFile, options: .atomic)

        // 5. If terminal, write Markdown receipt
        if checkpoint.status.isTerminal {
            let receiptFile = runDir.appendingPathComponent("receipt.md")
            let md = checkpoint.formatMarkdownReceipt()
            try? md.write(to: receiptFile, atomically: true, encoding: .utf8)
        }
    }

    /// Loads the latest checkpoint for a run, if present.
    public func loadLatestCheckpoint(runId: UUID) -> LongRunCheckpoint? {
        let file = latestCheckpointURL(for: runId)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let data = try Data(contentsOf: file)
            return try decoder.decode(LongRunCheckpoint.self, from: data)
        } catch {
            return nil
        }
    }

    /// Loads a specific sequence checkpoint.
    public func loadCheckpointSequence(runId: UUID, sequence: Int) -> LongRunCheckpoint? {
        let histDir = historyDirectory(for: runId)
        let file = histDir.appendingPathComponent(String(format: "%06lld.json", Int64(sequence)))
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let data = try Data(contentsOf: file)
            return try decoder.decode(LongRunCheckpoint.self, from: data)
        } catch {
            return nil
        }
    }

    /// Lists all known runs sorted by savedAt descending.
    public func listAllRuns() -> [LongRunCheckpoint] {
        let fm = FileManager.default
        guard let subdirs = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return []
        }

        var results: [LongRunCheckpoint] = []
        for dir in subdirs {
            guard let uuid = UUID(uuidString: dir.lastPathComponent) else { continue }
            if let ckpt = loadLatestCheckpoint(runId: uuid) {
                results.append(ckpt)
            }
        }

        return results.sorted { $0.savedAt > $1.savedAt }
    }

    /// Reads checkpoint status only. Does not recover, rewrite, or start any run.
    func audit() throws -> LongRunAudit {
        let paths: [URL]
        do {
            paths = try FileManager.default.contentsOfDirectory(
                at: baseDirectory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [CocoaError.fileReadNoSuchFile.rawValue, CocoaError.fileNoSuchFile.rawValue].contains(error.code) {
            return LongRunAudit(readComplete: true, entries: [])
        }

        let maxCheckpointBytes = 32 * 1024 * 1024
        let entries = paths.compactMap { path -> LongRunAudit.Entry? in
            guard let id = UUID(uuidString: path.lastPathComponent) else { return nil }
            let unreadable = LongRunAudit.Entry(
                runId: id, state: .unreadable, savedAt: nil, sequence: nil, budgetType: nil
            )
            let file = path.appendingPathComponent("checkpoint.json")
            guard let directory = try? path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  directory.isDirectory == true, directory.isSymbolicLink == false,
                  let metadata = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  metadata.isRegularFile == true, metadata.isSymbolicLink == false,
                  let bytes = metadata.fileSize, (1...maxCheckpointBytes).contains(bytes),
                  let data = Self.readAuditBytes(at: file, limit: maxCheckpointBytes),
                  let checkpoint = try? decoder.decode(LongRunAuditCheckpoint.self, from: data),
                  checkpoint.runId == id, checkpoint.sequenceNumber >= 0
            else { return unreadable }
            let state = checkpoint.auditState
            if state == .unreadable { return unreadable }
            return LongRunAudit.Entry(
                runId: id, state: state, savedAt: checkpoint.savedAt, sequence: checkpoint.sequenceNumber,
                budgetType: state == .budgetExceeded ? checkpoint.status.budgetType : nil
            )
        }.sorted { $0.runId.uuidString < $1.runId.uuidString }

        return LongRunAudit(readComplete: entries.allSatisfy { $0.state != .unreadable }, entries: entries)
    }

    private static func readAuditBytes(at url: URL, limit: Int) -> Data? {
        // Refuse direct symlinks and bound the bytes even if the file grows after stat.
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard Darwin.fstat(fd, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let bytes = try? file.read(upToCount: limit + 1), !bytes.isEmpty, bytes.count <= limit
        else { return nil }
        return bytes
    }

    /// Discovers runs that were left in `.running` state when process crashed or machine slept.
    public func findInterruptedRuns() -> [LongRunCheckpoint] {
        let all = listAllRuns()
        return all.filter { ckpt in
            guard ckpt.status == .running else { return false }
            // Verify if process ID is still alive
            let isAlive = isProcessAlive(pid: ckpt.processId)
            return !isAlive
        }
    }

    /// Deletes all files associated with a run.
    public func deleteRun(runId: UUID) throws {
        let dir = runDirectory(for: runId)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Cleans all runs in the store (primarily for test teardown).
    public func cleanAll() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: baseDirectory.path) {
            try fm.removeItem(at: baseDirectory)
            try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        }
    }

    /// Internal POSIX check to see if PID is actively running.
    private func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if pid == ProcessInfo.processInfo.processIdentifier {
            return true
        }
        let res = Darwin.kill(pid, 0)
        if res == 0 {
            return true
        }
        return Darwin.errno != ESRCH
    }
}
