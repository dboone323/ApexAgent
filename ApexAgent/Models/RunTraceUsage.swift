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

    init?(event: RunTraceEvent, spaceID: UUID, calendar: Calendar) {
        guard event.kind == .modelCall, event.modelCallOrigin == .confirmedExecution,
              event.modelAttribution?.spaceID == spaceID,
              let estimate = event.modelCostEstimateUSD, !estimate.isNaN, estimate > 0 else { return nil }
        self.spaceID = spaceID
        day = Self.dayKey(for: event.timestamp, calendar: calendar)
        recordedAt = event.timestamp
        estimateUSD = estimate
    }

    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.era, .year, .month, .day], from: date)
        return [parts.era, parts.year, parts.month, parts.day].map { String($0 ?? 0) }.joined(separator: "-")
    }
}

/// A separate private marker per Space/day. The write queue does not run on the main actor;
/// the directory descriptor and exclusive final rename make the claim safe across app instances.
struct SpaceDailyCostAlertStore: Sendable {
    static let didRecord = Notification.Name("SpaceDailyCostAlertStore.didRecord")
    private static let queue = DispatchQueue(label: "ApexAgent.SpaceDailyCostAlert", qos: .utility)
    private static let maximumBytes = 4_096

    let root: URL
    let calendar: Calendar

    init(root: URL = ApexAgentStoragePaths.directory("space-usage"), calendar: Calendar = .autoupdatingCurrent) {
        self.root = root
        self.calendar = calendar
    }

    func enqueue(_ alerts: [SpaceDailyCostAlert]) {
        guard !alerts.isEmpty else { return }
        Self.queue.async {
            for alert in alerts where claim(alert) {
                NotificationCenter.default.post(name: Self.didRecord, object: alert.spaceID)
            }
        }
    }

    /// Run from a worker (like the dashboard read), never from the main actor.
    func load(spaceID: UUID, now: Date = Date()) -> SpaceDailyCostAlert? {
        let day = SpaceDailyCostAlert.dayKey(for: now, calendar: calendar)
        let alert: SpaceDailyCostAlert? = Self.queue.sync {
            withDirectory(spaceID: spaceID, create: false) { directory in
                let descriptor = Darwin.openat(directory, fileName(for: day), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else { return nil }
                let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                defer { try? file.close() }
                var info = stat()
                guard Darwin.fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_nlink == 1, info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= Self.maximumBytes,
                      let data = try? file.read(upToCount: Self.maximumBytes + 1), data.count <= Self.maximumBytes,
                      let alert = try? JSONDecoder().decode(SpaceDailyCostAlert.self, from: data),
                      alert.spaceID == spaceID, alert.day == day, alert.recordedAt <= now,
                      SpaceDailyCostAlert.dayKey(for: alert.recordedAt, calendar: calendar) == day,
                      !alert.estimateUSD.isNaN, alert.estimateUSD > 0 else { return nil }
                return alert
            }
        }
        return alert
    }

    private func claim(_ alert: SpaceDailyCostAlert) -> Bool {
        guard let data = try? JSONEncoder().encode(alert) else { return false }
        return withDirectory(spaceID: alert.spaceID, create: true) { directory in
            let target = fileName(for: alert.day)
            var existing = stat()
            guard Darwin.fstatat(directory, target, &existing, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { return false }
            let temporary = ".pending-" + UUID().uuidString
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
            // Never publish a partial marker or replace a winner, even if another process races.
            return Darwin.renameatx_np(directory, temporary, directory, target, UInt32(RENAME_EXCL)) == 0
        } ?? false
    }

    private func fileName(for day: String) -> String { day + ".json" }

    private func withDirectory<T>(
        spaceID: UUID, create: Bool, _ body: (Int32) -> T?
    ) -> T? {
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
        let name = "daily-cost-alerts"
        if create, Darwin.mkdirat(apexFD, name, mode_t(0o700)) != 0, errno != EEXIST { return nil }
        let alertFD = Darwin.openat(apexFD, name, flags)
        guard alertFD >= 0 else { return nil }
        defer { Darwin.close(alertFD) }
        return body(alertFD)
    }
}
