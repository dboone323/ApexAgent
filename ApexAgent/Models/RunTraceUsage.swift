import Foundation
import Darwin

/// Read-only projection of the existing trace. Never infer unreported metrics.
struct RunTraceUsage: Sendable, Equatable {
    struct Call: Identifiable, Sendable, Equatable {
        let id: UUID
        let sequence: Int
        let model: String?
        let latencyMilliseconds: Double?
        let reportedTokens: TokenCountInfo?
        let costEstimateUSD: Decimal?
        let spaceID: UUID?
        let activatedSkillIDs: [String]?

        fileprivate init(event: RunTraceEvent) {
            id = event.id
            sequence = event.sequence
            let modelName = event.model?.trimmingCharacters(in: .whitespacesAndNewlines)
            model = modelName.flatMap { $0.isEmpty ? nil : RunTraceEvent.sanitizeSummary($0) }
            latencyMilliseconds = event.durationMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            reportedTokens = event.tokenCounts
            costEstimateUSD = event.modelCostEstimateUSD.flatMap { !$0.isNaN && $0 >= .zero ? $0 : nil }
            spaceID = event.modelAttribution?.spaceID
            activatedSkillIDs = event.modelAttribution?.activatedSkillIDs.flatMap(RunTraceModelAttribution.validatedSkillIDs)
        }
    }

    struct Summary: Sendable, Equatable {
        let callCount: Int
        let tokenCallCount: Int
        let latencyCallCount: Int
        let costEstimateCallCount: Int
        let totalCostEstimateUSD: Decimal?
        let totalReportedTokens: Decimal?
        let averageCallLatencyMilliseconds: Double?

        var hasPartialTokenTotal: Bool {
            tokenCallCount > 0 && tokenCallCount < callCount
        }

        var hasPartialCostTotal: Bool {
            costEstimateCallCount > 0 && costEstimateCallCount < callCount
        }

        fileprivate init(calls: [Call]) {
            var tokenTotal: Decimal = 0
            var tokensReported = 0
            var costTotal: Decimal = 0
            var costsRecorded = 0
            var latencyAverage = 0.0
            var latenciesRecorded = 0
            for call in calls {
                if let tokens = call.reportedTokens {
                    tokensReported += 1
                    tokenTotal += Decimal(tokens.totalTokens)
                }
                if let cost = call.costEstimateUSD {
                    costsRecorded += 1
                    costTotal += cost
                }
                if let latency = call.latencyMilliseconds {
                    latenciesRecorded += 1
                    // Update the mean without summing all the durations first.
                    latencyAverage += (latency - latencyAverage) / Double(latenciesRecorded)
                }
            }
            callCount = calls.count
            tokenCallCount = tokensReported
            latencyCallCount = latenciesRecorded
            costEstimateCallCount = costsRecorded
            totalCostEstimateUSD = costsRecorded == 0 || costTotal.isNaN ? nil : costTotal
            totalReportedTokens = tokensReported == 0 ? nil : tokenTotal
            averageCallLatencyMilliseconds = latenciesRecorded == 0 ? nil : latencyAverage
        }
    }

    /// Uses labels already in the execution trace; some providers record only their own name.
    struct ModelBreakdown: Identifiable, Sendable, Equatable {
        let recordedLabel: String?
        let summary: Summary

        var id: String? { recordedLabel }
    }

    struct SpaceBreakdown: Identifiable, Sendable, Equatable {
        let spaceID: UUID?
        let summary: Summary

        var id: UUID? { spaceID }
    }

    /// One bucket per exact set avoids multiplying a call across several skills.
    struct SkillContextBreakdown: Identifiable, Sendable, Equatable {
        let activatedSkillIDs: [String]?
        let summary: Summary

        var id: [String]? { activatedSkillIDs }
    }

    let calls: [Call]
    let spaceBreakdown: [SpaceBreakdown]
    let skillContextBreakdown: [SkillContextBreakdown]
    let modelBreakdown: [ModelBreakdown]
    let unclassifiedModelEventCount: Int
    let summary: Summary

    init(trace: RunTrace) {
        self.init(events: trace.events)
    }

    fileprivate init(events: [RunTraceEvent]) {
        var calls: [Call] = []
        var unclassified = 0
        for event in events where event.kind == .modelCall {
            switch event.modelCallOrigin {
            case .confirmedExecution: calls.append(Call(event: event))
            case .routingDecision: break
            case nil: unclassified += 1
            }
        }
        self.calls = calls
        let byLabel = Dictionary(grouping: calls) { call -> String? in
            guard let label = call.model, !label.hasPrefix("«redacted sensitive payload") else { return nil }
            return label
        }
        modelBreakdown = byLabel.map { label, group in
            ModelBreakdown(recordedLabel: label, summary: Summary(calls: group))
        }.sorted { left, right in
            switch (left.recordedLabel, right.recordedLabel) {
            case let (lhs?, rhs?): lhs < rhs
            case (_?, nil): true
            default: false
            }
        }
        spaceBreakdown = Dictionary(grouping: calls, by: \.spaceID).map { spaceID, group in
            SpaceBreakdown(spaceID: spaceID, summary: Summary(calls: group))
        }.sorted { left, right in
            switch (left.spaceID, right.spaceID) {
            case let (lhs?, rhs?): lhs.uuidString < rhs.uuidString
            case (_?, nil): true
            default: false
            }
        }
        skillContextBreakdown = Dictionary(grouping: calls, by: \.activatedSkillIDs).map { ids, group in
            SkillContextBreakdown(activatedSkillIDs: ids, summary: Summary(calls: group))
        }.sorted { left, right in
            switch (left.activatedSkillIDs, right.activatedSkillIDs) {
            case let (lhs?, rhs?): lhs.lexicographicallyPrecedes(rhs)
            case (_?, nil): true
            default: false
            }
        }
        unclassifiedModelEventCount = unclassified
        summary = Summary(calls: calls)
    }
}

/// Today's recorded measurements in one Space, not a budget or billing ledger.
struct SpaceDailyRunTraceUsage: Sendable, Equatable {
    static let traceLimit = 100
    static let traceByteLimit = 512 * 1_024

    let dayStart: Date
    let sampledTraceCount: Int
    let contributingRunCount: Int
    let skippedTraceCount: Int
    let hitTraceLimit: Bool
    let usage: RunTraceUsage

    static func load(
        spaceID: UUID,
        now: Date = Date(),
        calendar: Calendar = .current,
        root: URL = ApexAgentStoragePaths.directory("space-usage")
    ) -> Self {
        let start = calendar.startOfDay(for: now)
        return withTraceDirectory(spaceID: spaceID, root: root) { directory in
            let files = recentFiles(in: directory)
            var events: [RunTraceEvent] = []
            var contributing = 0
            var skipped = 0
            for name in files.prefix(traceLimit) {
                guard let trace = loadTrace(named: name, in: directory) else {
                    skipped += 1
                    continue
                }
                let sameDay = trace.events.filter {
                    $0.kind == .modelCall && $0.modelCallOrigin == .confirmedExecution
                        && $0.modelAttribution?.spaceID == spaceID
                        && $0.timestamp >= start && $0.timestamp <= now
                }
                if !sameDay.isEmpty {
                    contributing += 1
                    events.append(contentsOf: sameDay)
                }
            }
            return Self(
                dayStart: start, sampledTraceCount: min(files.count, traceLimit),
                contributingRunCount: contributing, skippedTraceCount: skipped,
                hitTraceLimit: files.count > traceLimit, usage: RunTraceUsage(events: events)
            )
        } ?? Self(
            dayStart: start, sampledTraceCount: 0, contributingRunCount: 0, skippedTraceCount: 0,
            hitTraceLimit: false, usage: RunTraceUsage(events: [])
        )
    }

    /// The Space picker must never fall back to the unscoped trace directory.
    static func runIDs(for spaceID: UUID) -> [String] {
        withTraceDirectory(spaceID: spaceID, root: ApexAgentStoragePaths.directory("space-usage")) { directory in
            recentFiles(in: directory).prefix(traceLimit).map { String($0.dropLast(5)) }
        } ?? []
    }

    static func trace(runID: String, spaceID: UUID) -> RunTrace? {
        guard !runID.isEmpty, !runID.hasPrefix("."), !runID.contains("/"), !runID.utf8.contains(0) else { return nil }
        let result = withTraceDirectory(
            spaceID: spaceID, root: ApexAgentStoragePaths.directory("space-usage")
        ) { directory -> RunTrace? in
            guard var trace = loadTrace(named: runID + ".json", in: directory) else { return nil }
            trace.events = trace.events.filter {
                $0.kind == .modelCall && $0.modelCallOrigin == .confirmedExecution && $0.modelAttribution?.spaceID == spaceID
            }
            trace.artifacts = []
            trace.metadata = [:]
            return trace
        }
        return result.flatMap { $0 }
    }

    private static func withTraceDirectory<T>(spaceID: UUID, root: URL, _ body: (Int32) -> T) -> T? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let rootFD = Darwin.open(root.path, flags)
        guard rootFD >= 0 else { return nil }
        defer { Darwin.close(rootFD) }
        let spaceFD = Darwin.openat(rootFD, spaceID.uuidString, flags)
        guard spaceFD >= 0 else { return nil }
        defer { Darwin.close(spaceFD) }
        let apexFD = Darwin.openat(spaceFD, ".apex", flags)
        guard apexFD >= 0 else { return nil }
        defer { Darwin.close(apexFD) }
        let tracesFD = Darwin.openat(apexFD, "traces", flags)
        guard tracesFD >= 0 else { return nil }
        defer { Darwin.close(tracesFD) }
        return body(tracesFD)
    }

    /// List immediate entries from an established descriptor without traversing links.
    private static func recentFiles(in directory: Int32) -> [String] {
        let duplicate = Darwin.dup(directory)
        guard duplicate >= 0 else { return [] }
        guard let entries = Darwin.fdopendir(duplicate) else {
            Darwin.close(duplicate)
            return []
        }
        defer { Darwin.closedir(entries) }
        var files: [(name: String, seconds: Int, nanos: Int)] = []
        while let entry = Darwin.readdir(entries) {
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }
            guard let name, !name.hasPrefix("."), name.hasSuffix(".json") else { continue }
            var info = stat()
            guard Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            files.append((name, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec))
        }
        return files.sorted {
            ($0.seconds, $0.nanos, $0.name) > ($1.seconds, $1.nanos, $1.name)
        }.prefix(traceLimit + 1).map(\.name)
    }

    private static func loadTrace(named name: String, in directory: Int32) -> RunTrace? {
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = Darwin.openat(directory, name, flags)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= traceByteLimit,
              let bytes = try? file.read(upToCount: traceByteLimit + 1), bytes.count <= traceByteLimit
        else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let trace = try? decoder.decode(RunTrace.self, from: bytes),
              trace.id == String(name.dropLast(5)) else { return nil }
        return trace
    }
}

/// An app estimate from the first recorded positive execution, not a bill or a budget limit.
struct SpaceDailyCostAlert: Codable, Sendable, Equatable {
    let spaceID: UUID
    let day: String
    let recordedAt: Date
    let estimateUSD: Decimal
    /// Preserve the calendar provenance needed to distinguish a zone shift from corruption.
    /// Legacy markers are readable in their valid day but cannot be displaced without proof.
    let recordedTimeZoneID: String?

    init?(event: RunTraceEvent, spaceID: UUID, calendar: Calendar) {
        guard event.kind == .modelCall, event.modelCallOrigin == .confirmedExecution,
              event.modelAttribution?.spaceID == spaceID,
              let estimate = event.modelCostEstimateUSD, !estimate.isNaN, estimate > 0 else { return nil }
        self.spaceID = spaceID
        var recordingCalendar = calendar
        let timeZone = calendar.timeZone
        recordingCalendar.timeZone = timeZone
        day = Self.dayKey(for: event.timestamp, calendar: recordingCalendar)
        recordedAt = event.timestamp
        estimateUSD = estimate
        recordedTimeZoneID = timeZone.identifier
    }

    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.era, .year, .month, .day], from: date)
        return [parts.era, parts.year, parts.month, parts.day].map { String($0 ?? 0) }.joined(separator: "-")
    }
}

/// Private recovery pointer; never copies the prompt, model, skills, or other run contents.
struct SpaceDailyCostAlertIntent: Codable, Sendable {
    let alert: SpaceDailyCostAlert
    let runID: String
    let eventID: UUID

    init?(event: RunTraceEvent, runID: String, spaceID: UUID, calendar: Calendar) {
        guard Self.isRunID(runID),
              let alert = SpaceDailyCostAlert(event: event, spaceID: spaceID, calendar: calendar) else { return nil }
        self.alert = alert
        self.runID = runID
        self.eventID = event.id
    }

    static func isRunID(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count < 128 && !name.contains("/") && !name.utf8.contains(0)
    }
}

/// A private, write-once marker per Space/day. A bounded pending pointer precedes the
/// positive trace write. Recovery reads the one exact private trace named by the pointer,
/// never searches dashboard history, and never claims a prepared-only record.
struct SpaceDailyCostAlertStore: Sendable {
    static let didRecord = Notification.Name("SpaceDailyCostAlertStore.didRecord")
    private static let queue = DispatchQueue(label: "ApexAgent.SpaceDailyCostAlert", qos: .utility)
    private static let maximumMarkerBytes = 4_096
    private static let maximumRecoveryTraceBytes = 2 * 1024 * 1024
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    let root: URL
    private let currentCalendar: @Sendable () -> Calendar
    var calendar: Calendar { currentCalendar() }

    init(root: URL = ApexAgentStoragePaths.directory("space-usage"), calendar: Calendar = .autoupdatingCurrent) {
        self.init(root: root, currentCalendar: { calendar })
    }

    init(root: URL, currentCalendar: @escaping @Sendable () -> Calendar) {
        self.root = root
        self.currentCalendar = currentCalendar
    }

    func enqueue(
        _ intents: [SpaceDailyCostAlertIntent], after release: DispatchSemaphore,
        save: @escaping @Sendable () throws -> Void
    ) {
        Self.queue.async {
            release.wait()
            try? persist(intents, save: save)
        }
    }

    /// Run from a worker. It can also recover a write interrupted after the private trace landed.
    func load(spaceID: UUID, now: Date = Date()) -> SpaceDailyCostAlert? {
        let day = SpaceDailyCostAlert.dayKey(for: now, calendar: calendar)
        let result: SpaceDailyCostAlert? = Self.queue.sync {
            withDirectory(spaceID: spaceID, create: false) { directory, apex in
                if let marker = validMarker(day, spaceID: spaceID, in: directory) { return marker }
                guard case .bytes = read(pendingName(day), in: directory) else { return nil }
                return withLock(in: directory) {
                    _ = recover(day, spaceID: spaceID, directory: directory, apex: apex)
                    return validMarker(day, spaceID: spaceID, in: directory)
                }
            }
        }
        guard let result, result.recordedAt <= now else { return nil }
        return result
    }

    /// The existing atomic trace write stays inside the private Space file lock. A throw
    /// leaves the pointer for bounded recovery, which must independently verify the trace.
    func persist(_ intents: [SpaceDailyCostAlertIntent], save: () throws -> Void) throws {
        guard let spaceID = intents.first?.alert.spaceID,
              intents.allSatisfy({ $0.alert.spaceID == spaceID }) else { return try save() }
        let result: Result<[String], Error>? = withDirectory(spaceID: spaceID, create: true) { directory, apex in
            withLock(in: directory) {
                var publishedDays: Set<String> = []
                for intent in intents {
                    let day = intent.alert.day
                    guard isValid(intent.alert, day: day, spaceID: spaceID) else { continue }
                    preserveDisplacedClaim(day, spaceID: spaceID, in: directory)
                    if recover(day, spaceID: spaceID, directory: directory, apex: apex) {
                        publishedDays.insert(day)
                    }
                    guard case .absent = read(fileName(day), in: directory),
                          case .absent = read(pendingName(day), in: directory) else { continue }
                    _ = writeExclusive(intent, name: pendingName(day), in: directory)
                }
                do {
                    try save()
                } catch {
                    return .failure(error)
                }
                for intent in intents where recover(
                    intent.alert.day, spaceID: spaceID, directory: directory, apex: apex
                ) {
                    publishedDays.insert(intent.alert.day)
                }
                return .success(Array(publishedDays))
            }
        }
        guard let result else {
            // Preserve the ordinary private trace if the alert store itself is unavailable.
            return try save()
        }
        if try !result.get().isEmpty {
            NotificationCenter.default.post(name: Self.didRecord, object: spaceID)
        }
    }

    private enum Read {
        case absent
        case unreadable
        case bytes(Data)
    }

    private func validMarker(_ day: String, spaceID: UUID, in directory: Int32) -> SpaceDailyCostAlert? {
        guard case .bytes(let data) = read(fileName(day), in: directory),
              let alert = try? JSONDecoder().decode(SpaceDailyCostAlert.self, from: data),
              isValid(alert, day: day, spaceID: spaceID) else { return nil }
        return alert
    }

    private func isValid(_ alert: SpaceDailyCostAlert, day: String, spaceID: UUID) -> Bool {
        dayAlignment(of: alert, day: day, spaceID: spaceID) == .current
    }

    private enum DayAlignment {
        case current
        case displaced
        case invalid
    }

    private func dayAlignment(of alert: SpaceDailyCostAlert, day: String, spaceID: UUID) -> DayAlignment {
        guard alert.spaceID == spaceID, alert.day == day,
              !alert.estimateUSD.isNaN, alert.estimateUSD > 0,
              alert.recordedAt.timeIntervalSinceReferenceDate.isFinite else { return .invalid }
        let currentZone = calendar.timeZone
        var local = calendar
        local.timeZone = currentZone
        let sameDay = SpaceDailyCostAlert.dayKey(for: alert.recordedAt, calendar: local) == day
        guard let origin = alert.recordedTimeZoneID else {
            return sameDay ? .current : .invalid
        }
        guard let recordingZone = TimeZone(identifier: origin) else { return .invalid }
        local.timeZone = recordingZone
        guard SpaceDailyCostAlert.dayKey(for: alert.recordedAt, calendar: local) == day else { return .invalid }
        return sameDay ? .current : .displaced
    }

    /// Called with the Space writer lock held, only when preparing a valid current-day claim.
    /// Preserve a proven displaced record instead of overwriting or recasting it as a
    /// different day's alert. Corrupt, unsafe, or unverifiable slots stay untouched.
    private func preserveDisplacedClaim(_ day: String, spaceID: UUID, in directory: Int32) {
        let marker = fileName(day)
        if case .bytes(let bytes) = read(marker, in: directory),
           let alert = try? JSONDecoder().decode(SpaceDailyCostAlert.self, from: bytes),
           dayAlignment(of: alert, day: day, spaceID: spaceID) == .displaced {
            let archive = ".displaced-marker-" + day + "-" + UUID().uuidString + ".json"
            _ = Darwin.renameatx_np(directory, marker, directory, archive, UInt32(RENAME_EXCL))
        }

        let pending = pendingName(day)
        if case .bytes(let bytes) = read(pending, in: directory),
           let intent = try? JSONDecoder().decode(SpaceDailyCostAlertIntent.self, from: bytes),
           SpaceDailyCostAlertIntent.isRunID(intent.runID),
           dayAlignment(of: intent.alert, day: day, spaceID: spaceID) == .displaced {
            let archive = ".displaced-pending-" + day + "-" + UUID().uuidString + ".json"
            _ = Darwin.renameatx_np(directory, pending, directory, archive, UInt32(RENAME_EXCL))
        }
    }

    private func recover(_ day: String, spaceID: UUID, directory: Int32, apex: Int32) -> Bool {
        guard case .absent = read(fileName(day), in: directory),
              case .bytes(let bytes) = read(pendingName(day), in: directory),
              let intent = try? JSONDecoder().decode(SpaceDailyCostAlertIntent.self, from: bytes),
              isValid(intent.alert, day: day, spaceID: spaceID),
              SpaceDailyCostAlertIntent.isRunID(intent.runID) else { return false }
        let traces = Darwin.openat(apex, "traces", Self.directoryFlags)
        if traces < 0 {
            if errno == ENOENT { _ = Darwin.unlinkat(directory, pendingName(day), 0) }
            return false
        }
        defer { Darwin.close(traces) }
        let evidence = read(intent.runID + ".json", in: traces, maximumBytes: Self.maximumRecoveryTraceBytes)
        switch evidence {
        case .absent:
            _ = Darwin.unlinkat(directory, pendingName(day), 0)
            return false
        case .unreadable:
            // An unreadable claim must not be overwritten by a later execution.
            return false
        case .bytes(let data):
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let trace = try? decoder.decode(RunTrace.self, from: data), trace.id == intent.runID else { return false }
            guard let event = trace.events.first(where: { $0.id == intent.eventID }) else {
                _ = Darwin.unlinkat(directory, pendingName(day), 0)
                return false
            }
            guard event.kind == .modelCall, event.modelCallOrigin == .confirmedExecution,
                  event.modelAttribution?.spaceID == spaceID, event.modelCostEstimateUSD == intent.alert.estimateUSD,
                  abs(event.timestamp.timeIntervalSince(intent.alert.recordedAt)) < 1,
                  writeExclusive(intent.alert, name: fileName(day), in: directory) else { return false }
            _ = Darwin.unlinkat(directory, pendingName(day), 0)
            return true
        }
    }

    private func fileName(_ day: String) -> String { day + ".json" }
    private func pendingName(_ day: String) -> String { "." + day + ".pending.json" }

    private func read(_ name: String, in directory: Int32, maximumBytes: Int = Self.maximumMarkerBytes) -> Read {
        let descriptor = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? .absent : .unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size > 0, info.st_size <= maximumBytes,
              let data = try? file.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return .unreadable }
        return .bytes(data)
    }

    private func writeExclusive<T: Encodable>(_ value: T, name: String, in directory: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(value), data.count <= Self.maximumMarkerBytes else { return false }
        let temporary = ".writing-" + UUID().uuidString
        let descriptor = Darwin.openat(
            directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)
        )
        guard descriptor >= 0 else { return false }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
            _ = Darwin.unlinkat(directory, temporary, 0)
        }
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
        } catch {
            return false
        }
        return Darwin.renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0
    }

    private func withLock<T>(in directory: Int32, _ body: () -> T?) -> T? {
        let descriptor = Darwin.openat(
            directory, ".scope.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600)
        )
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              flock(descriptor, LOCK_EX) == 0 else { return nil }
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    private func withDirectory<T>(
        spaceID: UUID, create: Bool, _ body: (Int32, Int32) -> T?
    ) -> T? {
        if create {
            try? FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
        let rootFD = Darwin.open(root.path, Self.directoryFlags)
        guard rootFD >= 0 else { return nil }
        defer { Darwin.close(rootFD) }
        func child(_ parent: Int32, _ name: String) -> Int32 {
            if create, Darwin.mkdirat(parent, name, mode_t(0o700)) != 0, errno != EEXIST { return -1 }
            return Darwin.openat(parent, name, Self.directoryFlags)
        }
        let spaceFD = child(rootFD, spaceID.uuidString)
        guard spaceFD >= 0 else { return nil }
        defer { Darwin.close(spaceFD) }
        let apexFD = child(spaceFD, ".apex")
        guard apexFD >= 0 else { return nil }
        defer { Darwin.close(apexFD) }
        let alertFD = child(apexFD, "daily-cost-alerts")
        guard alertFD >= 0 else { return nil }
        defer { Darwin.close(alertFD) }
        return body(alertFD, apexFD)
    }
}
