// DotCredentialVault.swift
// Batch 126: Native macOS Keychain credential vault for persistent per-Dot
// secrets, model provider API keys, and credential access audit logging.

import Foundation
import Security
import CryptoKit

/// Recognized credential types and model provider secrets.
public enum DotCredentialType: String, Sendable, Codable, CaseIterable {
    case gitHubCopilotToken = "github.copilot.token"
    case geminiApiKey = "google.gemini.apikey"
    case anthropicApiKey = "anthropic.apikey"
    case openAIApiKey = "openai.apikey"
    case customDotSecret = "dot.custom.secret"
}

/// Metadata associated with a stored secret.
public struct DotCredentialMetadata: Sendable, Codable, Equatable {
    public let key: String
    public let dotId: UUID?
    public let credentialType: DotCredentialType
    public let createdAt: Date
    public var updatedAt: Date
    public var description: String

    public init(
        key: String,
        dotId: UUID? = nil,
        credentialType: DotCredentialType = .customDotSecret,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        description: String = ""
    ) {
        self.key = key
        self.dotId = dotId
        self.credentialType = credentialType
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.description = description
    }
}

/// Audit entry recorded whenever a secret is accessed or modified.
public struct CredentialAccessAuditEntry: Sendable, Codable, Equatable {
    public let timestamp: Date
    public let key: String
    public let action: String // "read", "write", "delete"
    public let success: Bool

    public init(
        timestamp: Date = Date(),
        key: String,
        action: String,
        success: Bool
    ) {
        self.timestamp = timestamp
        self.key = key
        self.action = action
        self.success = success
    }
}

/// The trusted Space and agent identifiers together name one credential scope.
struct SpaceAgentCredentialScope: Sendable, Hashable {
    let spaceID: UUID
    let agentID: UUID

    fileprivate static let prefix = "apex.scope.v1."

    func account(for key: String) -> String {
        let label = Data(key.utf8).base64EncodedString()
        return Self.prefix + spaceID.uuidString + "." + agentID.uuidString + "." + label
    }
}

/// Identifies a Space-owned operation without passing any account credential to tools.
enum SpaceAccountToolBoundary {
    @TaskLocal static var spaceOwned = false
    static let unavailable = "ERROR: This Space has no scoped account for this operation. The user's account was not accessed."

    // These built-ins use the host's active accounts. Provisioning a scoped
    // Keychain item alone does not authorize an unscoped adapter.
    private static let nativeOwnerTools: Set<String> = ["calendar", "reminders", "mail_automation"]

    static var requiresScopedAccount: Bool {
        spaceOwned || RunTraceContext.current?.usageSpaceID != nil
    }

    static func blocks(_ toolName: String) -> Bool {
        requiresScopedAccount && nativeOwnerTools.contains(toolName)
    }

    static func toolPlan(
        from tools: [String]?, mode: AgentToolCallingMode, requiresScopedAccount: Bool
    ) -> (tools: [String]?, mode: AgentToolCallingMode) {
        guard requiresScopedAccount else { return (tools, mode) }
        let remaining = (tools ?? []).filter { !nativeOwnerTools.contains($0) }
        // Do not let an empty filtered inventory expand to default tools.
        return (remaining, remaining.isEmpty ? .disabled : mode)
    }
}

/// Errors thrown by the DotCredentialVault.
public enum DotCredentialVaultError: LocalizedError, Sendable, Equatable {
    case emptyKey
    case reservedCredentialNamespace
    case storageFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyKey:
            return "Credential key cannot be empty."
        case .reservedCredentialNamespace:
            return "Use a Space and agent scope to access this credential."
        case .storageFailed(let message):
            return "Credential operation failed: \(message)"
        }
    }
}

/// Actor managing macOS Keychain integration, per-Dot secrets, and audit logging.
public actor DotCredentialVault {
    public static let shared = DotCredentialVault()

    private var auditLog: [CredentialAccessAuditEntry] = []
    private var memoryStore: [String: String] = [:]
    private var metadataStore: [String: DotCredentialMetadata] = [:]

    public init() {}

    /// Stores a secret into the macOS Keychain with memory-store mirroring.
    public func storeSecret(
        key: String,
        value: String,
        dotId: UUID? = nil,
        type: DotCredentialType = .customDotSecret,
        description: String = ""
    ) throws {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DotCredentialVaultError.emptyKey
        }

        try Self.validateUnscopedCredentialKey(key)
        _ = KeychainManager.save(key: key, value: value)
        memoryStore[key] = value

        let now = Date()
        if var existing = metadataStore[key] {
            existing.updatedAt = now
            if !description.isEmpty {
                existing.description = description
            }
            metadataStore[key] = existing
        } else {
            metadataStore[key] = DotCredentialMetadata(
                key: key,
                dotId: dotId,
                credentialType: type,
                createdAt: now,
                updatedAt: now,
                description: description
            )
        }

        auditLog.append(CredentialAccessAuditEntry(
            timestamp: now,
            key: key,
            action: "write",
            success: true
        ))
    }

    /// Retrieves a secret from Keychain, falling back to memory store if unavailable.
    public func retrieveSecret(key: String) throws -> String? {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DotCredentialVaultError.emptyKey
        }

        try Self.validateUnscopedCredentialKey(key)
        let found = KeychainManager.get(key: key) ?? memoryStore[key]
        if let found {
            memoryStore[key] = found
            if metadataStore[key] == nil {
                let inferredType = DotCredentialType(rawValue: key) ?? .customDotSecret
                metadataStore[key] = DotCredentialMetadata(
                    key: key,
                    dotId: nil,
                    credentialType: inferredType,
                    createdAt: Date(),
                    updatedAt: Date(),
                    description: ""
                )
            }
        }

        auditLog.append(CredentialAccessAuditEntry(
            timestamp: Date(),
            key: key,
            action: "read",
            success: found != nil
        ))
        return found
    }

    /// Deletes a secret from both the Keychain and memory store.
    public func deleteSecret(key: String) throws {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DotCredentialVaultError.emptyKey
        }

        try Self.validateUnscopedCredentialKey(key)
        _ = KeychainManager.delete(key: key)
        memoryStore.removeValue(forKey: key)
        metadataStore.removeValue(forKey: key)

        auditLog.append(CredentialAccessAuditEntry(
            timestamp: Date(),
            key: key,
            action: "delete",
            success: true
        ))
    }

    private static func validateUnscopedCredentialKey(_ key: String) throws {
        if key.hasPrefix(SpaceAgentCredentialScope.prefix) {
            throw DotCredentialVaultError.reservedCredentialNamespace
        }
    }

    // Scoped lookups never fall back to legacy owner credentials or another
    // scope. The namespace is storage isolation, not a separate OS process.
    func storeSecret(key: String, value: String, scope: SpaceAgentCredentialScope) throws {
        let account = try Self.scopedAccount(key, scope: scope)
        guard !value.isEmpty else { throw DotCredentialVaultError.storageFailed("Credential is empty.") }
        let stored = KeychainManager.save(key: account, value: value)
        noteScopedAccess(account: account, action: "write", success: stored)
        guard stored else { throw DotCredentialVaultError.storageFailed("Could not save scoped credential.") }
    }

    func retrieveSecret(key: String, scope: SpaceAgentCredentialScope) throws -> String? {
        let account = try Self.scopedAccount(key, scope: scope)
        let found = KeychainManager.get(key: account)
        noteScopedAccess(account: account, action: "read", success: found != nil)
        return found
    }

    func deleteSecret(key: String, scope: SpaceAgentCredentialScope) throws {
        let account = try Self.scopedAccount(key, scope: scope)
        let deleted = KeychainManager.delete(key: account)
        noteScopedAccess(account: account, action: "delete", success: deleted)
        guard deleted else { throw DotCredentialVaultError.storageFailed("Could not delete scoped credential.") }
    }

    private static func scopedAccount(_ key: String, scope: SpaceAgentCredentialScope) throws -> String {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DotCredentialVaultError.emptyKey
        }
        return scope.account(for: key)
    }

    private func noteScopedAccess(account: String, action: String, success: Bool) {
        auditLog.append(CredentialAccessAuditEntry(timestamp: Date(), key: account, action: action, success: success))
    }

    /// Checks if a secret exists in the vault.
    public func hasSecret(key: String) -> Bool {
        (try? retrieveSecret(key: key)) != nil
    }

    /// Returns a copy of the audit log.
    public func getAuditLog() -> [CredentialAccessAuditEntry] {
        auditLog
    }

    /// Clears the audit log.
    public func clearAuditLog() {
        auditLog.removeAll()
    }

    /// Stores a model provider credential using its standard key.
    public func storeProviderKey(provider: DotCredentialType, secret: String) throws {
        try storeSecret(key: provider.rawValue, value: secret, type: provider)
    }

    /// Retrieves a model provider credential using its standard key.
    public func retrieveProviderKey(provider: DotCredentialType) throws -> String? {
        try retrieveSecret(key: provider.rawValue)
    }

    /// Deletes a model provider credential.
    public func deleteProviderKey(provider: DotCredentialType) throws {
        try deleteSecret(key: provider.rawValue)
    }

    /// Checks if a provider credential exists.
    public func hasProviderKey(provider: DotCredentialType) -> Bool {
        hasSecret(key: provider.rawValue)
    }

    /// Returns metadata for the given key, if available.
    public func getMetadata(key: String) -> DotCredentialMetadata? {
        metadataStore[key]
    }

    /// Returns all stored metadata entries.
    public func listCredentials() -> [DotCredentialMetadata] {
        Array(metadataStore.values)
    }

    /// Computes a SHA-256 fingerprint of the secret for safe identification.
    public static func fingerprint(secret: String) -> String {
        let digest = SHA256.hash(data: Data(secret.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Resets all in-memory secrets and audit entries, removing entries from Keychain.
    public func resetAll() {
        for key in memoryStore.keys {
            _ = KeychainManager.delete(key: key)
        }
        memoryStore.removeAll()
        metadataStore.removeAll()
        auditLog.removeAll()
    }
}
