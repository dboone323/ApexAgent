import Foundation
import Security
import Synchronization

private final class FallbackStorage: Sendable {
    static let shared = FallbackStorage()
    private let storage = Mutex<[String: String]>([:])

    func set(_ value: String, for key: String) {
        storage.withLock { $0[key] = value }
    }

    func get(_ key: String) -> String? {
        storage.withLock { $0[key] }
    }

    func remove(_ key: String) {
        _ = storage.withLock { $0.removeValue(forKey: key) }
    }
}

/// Explicit, user-side opt-in for macOS Keychain access.
///
/// The default is off. When off, KeychainManager and the GitHub Space connector
/// fail closed without reading or writing the login Keychain and without any
/// system authentication prompt. Turning the setting off never deletes items.
struct KeychainOptIn {
    static let defaultsKey = "apex.security.keychainOptIn"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    static var isEnabled: Bool { isEnabled() }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }

    static var effectiveIsEnabled: Bool { isEnabled }
}

/// Injectable Keychain backend. Production uses Security; tests inject a fake
/// so the opt-in boundary can be proven without touching the login keychain.
protocol KeychainBackend: Sendable {
    func save(key: String, value: String) -> Bool
    func get(key: String) -> String?
    func delete(key: String) -> Bool
}

struct KeychainManager {
    static let serviceName = "com.apexagent.ApexAgent"

    static var isTestProcess: Bool {
        getenv("APEX_TEST_MODE") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.processName.localizedCaseInsensitiveContains("test")
            || NSClassFromString("XCTestCase") != nil
    }

    static var activeServiceName: String {
        guard isTestProcess else { return serviceName }
        return "\(serviceName).test.\(ProcessInfo.processInfo.processIdentifier)"
    }

    /// Real Keychain access requires the user opt-in. Test mode uses an
    /// in-memory double that never touches the login Keychain. Tests can pass an
    /// explicit backend/opt-in to exercise the same gate without globals.
    static func keychainAccessAllowed(optIn: Bool?) -> Bool {
        optIn ?? (isTestProcess || KeychainOptIn.effectiveIsEnabled)
    }

    /// One-time migration of legacy plaintext "secure.*" UserDefaults values
    /// (C1): moves each into the Keychain and deletes the plaintext copy.
    /// Runs lazily on first save/get/delete.
    private static let migrateLegacySecureDefaults: Void = {
        let defaults = UserDefaults.standard
        for (key, value) in defaults.dictionaryRepresentation() {
            guard key.hasPrefix("secure."),
                  let stringValue = value as? String,
                  !stringValue.isEmpty else { continue }
            let account = String(key.dropFirst("secure.".count))
            guard !account.isEmpty else { continue }
            if addToKeychain(key: account, value: stringValue) {
                defaults.removeObject(forKey: key)
            }
        }
    }()

    private static func runLegacyMigration() {
        guard !isTestProcess else { return }
        _ = migrateLegacySecureDefaults
    }

    @discardableResult
    static func migrateLegacyFile(at url: URL, toKey key: String) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }

        do {
            let value = try String(contentsOf: url, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                try FileManager.default.removeItem(at: url)
                return true
            }
            guard save(key: key, value: value) else { return false }
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            AppLog.error(.security, "Keychain migration failed for legacy file \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    /// Writes a value to the Keychain (delete-then-add, with a legacy
    /// data-protection fallback). Returns the true Keychain result — callers
    /// must never report success when this returns false (C1).
    private static func addToKeychain(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        // Primary: Data Protection Keychain
        let dpDeleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: activeServiceName,
            kSecAttrAccount as String: key,
            kSecUseDataProtectionKeychain as String: true
        ]
        SecItemDelete(dpDeleteQuery as CFDictionary)

        let dpAddQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: activeServiceName,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecUseDataProtectionKeychain as String: true
        ]

        let status = SecItemAdd(dpAddQuery as CFDictionary, nil)
        if status == errSecSuccess { return true }

        // Fallback for legacy environments, but skip interactive UI prompts so the app is never blocked
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: activeServiceName,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]
        let legacyStatus = SecItemAdd(legacyQuery as CFDictionary, nil)
        return legacyStatus == errSecSuccess
    }
    
    @discardableResult
    static func save(key: String, value: String,
                    backend: KeychainBackend? = nil,
                    optIn: Bool? = nil) -> Bool {
        guard keychainAccessAllowed(optIn: optIn) else { return false }
        if let backend {
            return value.isEmpty ? backend.delete(key: key) : backend.save(key: key, value: value)
        }
        if isTestProcess {
            if value.isEmpty {
                FallbackStorage.shared.remove(key)
                return true
            }
            FallbackStorage.shared.set(value, for: key)
            return true
        }
        runLegacyMigration()
        guard !value.isEmpty else { return delete(key: key) }
        let success = addToKeychain(key: key, value: value)

        // In-memory fallback keeps the value available for this session when
        // the Keychain is unreachable. It is never persisted to disk (C1).
        FallbackStorage.shared.set(value, for: key)

        Task { await AgentAuditLog.shared.record(toolName: "keychain.save", arguments: "key=\(key)", wasConfirmed: false, status: success ? "success" : "failed") }
        Task { await KeychainAuditLogger.shared.record(operation: "save", key: key, success: success) }
        return success
    }

    static func get(key: String,
                    backend: KeychainBackend? = nil,
                    optIn: Bool? = nil) -> String? {
        guard keychainAccessAllowed(optIn: optIn) else { return nil }
        if let backend { return backend.get(key: key) }
        if isTestProcess {
            return FallbackStorage.shared.get(key)
        }
        runLegacyMigration()
        if let fallback = FallbackStorage.shared.get(key) {
            Task { await AgentAuditLog.shared.record(toolName: "keychain.get", arguments: "key=\(key)", wasConfirmed: false, status: "success") }
            Task { await KeychainAuditLogger.shared.record(operation: "get", key: key, success: true) }
            return fallback
        }

        // 1. Primary: Query the Data Protection Keychain first (no UI prompts)
        let dpQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: activeServiceName,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]
        
        var dataTypeRef: AnyObject?
        var status = SecItemCopyMatching(dpQuery as CFDictionary, &dataTypeRef)

        // 2. Fallback: Query legacy keychain ONLY with authentication UI skipped so we NEVER block the app with a modal
        if status != errSecSuccess {
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: activeServiceName,
                kSecAttrAccount as String: key,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
            ]
            status = SecItemCopyMatching(legacyQuery as CFDictionary, &dataTypeRef)
        }
        
        if status == errSecSuccess, let data = dataTypeRef as? Data, let str = String(data: data, encoding: .utf8) {
            Task { await AgentAuditLog.shared.record(toolName: "keychain.get", arguments: "key=\(key)", wasConfirmed: false, status: "success") }
            Task { await KeychainAuditLogger.shared.record(operation: "get", key: key, success: true) }
            return str
        }

        Task { await AgentAuditLog.shared.record(toolName: "keychain.get", arguments: "key=\(key)", wasConfirmed: false, status: "failed") }
        Task { await KeychainAuditLogger.shared.record(operation: "get", key: key, success: false) }
        return nil
    }

    @discardableResult
    static func delete(key: String,
                       backend: KeychainBackend? = nil,
                       optIn: Bool? = nil) -> Bool {
        guard keychainAccessAllowed(optIn: optIn) else { return false }
        if let backend { return backend.delete(key: key) }
        if isTestProcess {
            FallbackStorage.shared.remove(key)
            return true
        }
        runLegacyMigration()
        let dpQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: activeServiceName,
            kSecAttrAccount as String: key,
            kSecUseDataProtectionKeychain as String: true
        ]
        let dpStatus = SecItemDelete(dpQuery as CFDictionary)

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: activeServiceName,
            kSecAttrAccount as String: key,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]
        let legacyStatus = SecItemDelete(legacyQuery as CFDictionary)

        FallbackStorage.shared.remove(key)

        let success = dpStatus == errSecSuccess || dpStatus == errSecItemNotFound || legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound
        Task { await AgentAuditLog.shared.record(toolName: "keychain.delete", arguments: "key=\(key)", wasConfirmed: false, status: success ? "success" : "failed") }
        Task { await KeychainAuditLogger.shared.record(operation: "delete", key: key, success: success) }
        return success
    }
}

// MARK: - Keychain Audit Logging (WS 5.5)

public struct KeychainAuditEntry: Codable, Sendable, Identifiable {
    public var id: String { "\(timestamp)-\(key)-\(operation)" }
    public let timestamp: String
    public let operation: String
    public let key: String
    public let success: Bool
    public let caller: String?

    public init(
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        operation: String,
        key: String,
        success: Bool,
        caller: String? = nil
    ) {
        self.timestamp = timestamp
        self.operation = operation
        self.key = key
        self.success = success
        self.caller = caller
    }
}

public actor KeychainAuditLogger {
    public static let shared = KeychainAuditLogger()

    public static var logFileURL: URL {
        ApexAgentStoragePaths.collaborationLogs.appendingPathComponent("keychain-audit.log")
    }

    public func record(operation: String, key: String, success: Bool, caller: String? = nil) {
        let entry = KeychainAuditEntry(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            operation: operation,
            key: key,
            success: success,
            caller: caller
        )
        guard let data = try? JSONEncoder().encode(entry),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        let url = Self.logFileURL
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            if let fileHandle = try? FileHandle(forWritingTo: url) {
                defer { try? fileHandle.close() }
                _ = try? fileHandle.seekToEnd()
                try? fileHandle.write(contentsOf: lineData)
            }
        } else {
            try? lineData.write(to: url, options: .atomic)
        }
    }

    public func recentEntries(limit: Int = 50) -> [KeychainAuditEntry] {
        let url = Self.logFileURL
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = contents.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let entries: [KeychainAuditEntry] = lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(KeychainAuditEntry.self, from: data)
        }
        return Array(entries.suffix(limit))
    }

    public func clear() {
        try? FileManager.default.removeItem(at: Self.logFileURL)
    }

    // MARK: - Markdown Audit Export

    public func formatAuditLogMarkdown(limit: Int = 30) -> String {
        let entries = recentEntries(limit: limit)
        guard !entries.isEmpty else {
            return "No cryptographic Keychain audit entries recorded."
        }

        var md = "### 🔐 Cryptographic Keychain Audit Log (\(entries.count) recent)\n\n"
        md += "| Operation | Credential Key | Caller | Status | Timestamp |\n"
        md += "|---|---|---|---|---|\n"

        for entry in entries {
            let status = entry.success ? "🟢 OK" : "🔴 Failed"
            let callerStr = entry.caller ?? "System"
            let safeKey = entry.key.replacingOccurrences(of: "|", with: "\\|")
            md += "| `\(entry.operation)` | `\(safeKey)` | `\(callerStr)` | \(status) | `\(entry.timestamp)` |\n"
        }
        return md
    }
}


extension KeychainAuditEntry {
    public var operationBadge: String {
        switch operation {
        case "save": return "💾 Save"
        case "get": return "📖 Read"
        case "delete": return "🗑️ Delete"
        default: return "ℹ️ `\(operation)`"
        }
    }

    public func formatAsMarkdown() -> String {
        "| `\(timestamp)` | \(operationBadge) | `\(key)` | \(success ? "✅" : "❌") |"
    }
}
