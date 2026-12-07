import Foundation

// MARK: - Agent Audit Log (persistent JSONL tool-call trail)
//
// Persistent audit trail of every tool call ApexAgent makes — critical for
// debugging and security review of an agent that can act on the system
// (WWDC26 "Secure your app: mitigate risks to agentic features"). Entries are
// appended as JSON Lines to Application Support so the trail survives
// restarts and can be inspected with standard tools (jq, grep).

actor AgentAuditLog {
    static let shared = AgentAuditLog()
    @TaskLocal static var scopedLogFileURL: URL?

    struct AuditEntry: Codable, Identifiable, Sendable {
        let id: UUID
        let timestamp: Date
        let toolName: String
        let arguments: String
        let riskLevel: String
        let wasConfirmed: Bool
        let status: String        // "success" | "failed" | "denied" | "started"
        // Decision-log attribution (O6): WHY the call was allowed/denied and by
        // which rule. Optional so previously-written rows still decode.
        var decisionSource: String?   // ApprovalVerdictSource rawValue, or "user"
        var decisionRule: String?     // guard regex source or granted key
        // Absent for older rows and ordinary, non-Space activity.
        let spaceID: UUID?
        let runID: String?
    }

    private(set) var entries: [AuditEntry] = []
    private let maxInMemoryEntries = 500
    private let customFileURL: URL?

    init(customFileURL: URL? = nil) {
        self.customFileURL = customFileURL
    }

    /// Resolved lazily; overridable for tests via APEX_AUDIT_LOG_PATH.
    /// Uses getenv (not ProcessInfo) so runtime setenv overrides are honored —
    /// ProcessInfo caches the environment at first access.
    nonisolated static var logFileURL: URL {
        if let raw = getenv("APEX_AUDIT_LOG_PATH") {
            let override = String(cString: raw)
            if !override.isEmpty { return URL(fileURLWithPath: override) }
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("ApexAgent", isDirectory: true)
            .appendingPathComponent("apexagent_audit.jsonl")
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private struct SpaceAttribution: Sendable {
        let spaceID: UUID
        let runID: String
    }

    private static var spaceAttribution: SpaceAttribution? {
        guard let recorder = RunTraceContext.current, let spaceID = recorder.usageSpaceID else { return nil }
        return SpaceAttribution(spaceID: spaceID, runID: recorder.runId)
    }

    private static func storedArguments(_ arguments: String, toolName: String, attribution: SpaceAttribution?) -> String {
        // Space rows record what happened, not what the agent typed or read.
        guard attribution == nil else { return "" }
        if toolName == BrowserToolTelemetry.toolName {
            return BrowserToolTelemetry.storedArguments(arguments)
        }
        let boundedArgs = String(arguments.prefix(4000))
        return String(SecretRedactor.redact(text: boundedArgs).prefix(2000))
    }

    func record(
        toolName: String,
        arguments: String,
        wasConfirmed: Bool = false,
        status: String = "success"
    ) {
        let attribution = Self.spaceAttribution
        let entry = AuditEntry(
            id: UUID(),
            timestamp: Date(),
            toolName: toolName,
            arguments: Self.storedArguments(arguments, toolName: toolName, attribution: attribution),
            riskLevel: AgentSecurity.riskLevel(for: toolName).rawValue,
            wasConfirmed: wasConfirmed,
            status: toolName == BrowserToolTelemetry.toolName
                ? BrowserToolTelemetry.storedOutcome(status) : status,
            spaceID: attribution?.spaceID,
            runID: attribution?.runID
        )
        entries.append(entry)
        if entries.count > maxInMemoryEntries {
            entries.removeFirst(entries.count - maxInMemoryEntries)
        }
        persist(entry)
    }

    /// Append an authorization decision. Space-owned rows keep only safe
    /// metadata: the matched rule or granted key can contain Space data.
    func recordDecision(
        toolName: String,
        arguments: String,
        approved: Bool,
        source: ApprovalVerdictSource?,
        rule: String?
    ) {
        let attribution = Self.spaceAttribution
        let entry = AuditEntry(
            id: UUID(),
            timestamp: Date(),
            toolName: toolName,
            arguments: Self.storedArguments(arguments, toolName: toolName, attribution: attribution),
            riskLevel: AgentSecurity.riskLevel(for: toolName).rawValue,
            wasConfirmed: approved,
            status: approved ? "auto-approved" : "denied",
            decisionSource: source?.rawValue,
            decisionRule: attribution == nil && toolName != BrowserToolTelemetry.toolName ? rule : nil,
            spaceID: attribution?.spaceID,
            runID: attribution?.runID
        )
        entries.append(entry)
        if entries.count > maxInMemoryEntries {
            entries.removeFirst(entries.count - maxInMemoryEntries)
        }
        persist(entry)
    }

    /// Most recent entries, newest first.
    func recent(limit: Int = 50) -> [AuditEntry] {
        Array(entries.suffix(limit).reversed())
    }

    private func persist(_ entry: AuditEntry) {
        let url = customFileURL ?? Self.scopedLogFileURL ?? Self.logFileURL
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard var data = try? Self.encoder.encode(entry) else { return }
            data.append(0x0A) // newline
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            // Audit persistence must never crash or block the agent loop.
            AppLog.error(.audit, "persist failed: \(error.localizedDescription)")
        }
    }
}
