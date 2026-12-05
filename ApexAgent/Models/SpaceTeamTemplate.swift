import CryptoKit
import Foundation

/// Deliberately data-only. Callers select these values explicitly rather than
/// exporting a working Space's records, invite details, skills or permissions.
public struct SpaceTeamTemplate: Codable, Equatable, Sendable {
    public struct Channel: Codable, Equatable, Sendable {
        public let name: String
        public let topic: String

        public init(name: String, topic: String = "") {
            self.name = name
            self.topic = topic
        }
    }

    public let title: String
    public let channels: [Channel]
    public let roleNames: [String]

    public init(title: String, channels: [Channel], roleNames: [String]) {
        self.title = title
        self.channels = channels
        self.roleNames = roleNames
    }

    fileprivate var isValid: Bool {
        validName(title) && channels.count <= 24 && roleNames.count <= 24 &&
            channels.allSatisfy { validName($0.name) && $0.topic.utf8.count <= 512 } &&
            roleNames.allSatisfy(validName) &&
            Set(channels.map { normalized($0.name) }).count == channels.count &&
            Set(roleNames.map(normalized)).count == roleNames.count
    }

    private func validName(_ name: String) -> Bool {
        !normalized(name).isEmpty && name.utf8.count <= 96 &&
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Local signed template codec. The verifier never accepts trust asserted by a
/// bundle: the caller supplies a public key already known to them separately.
public enum SignedSpaceTeamTemplate {
    public enum Failure: Error, Equatable {
        case oversized
        case unsupportedVersion
        case invalidSignature
        case invalidTemplate
    }

    private struct Envelope: Codable {
        let formatVersion: Int
        let payload: Data
        let signature: Data
    }

    private static let version = 1
    private static let limit = 128 * 1024
    private static let domain = Data("ApexAgent.SpaceTeamTemplate.v1\u{0}".utf8)

    public static func sign(_ value: SpaceTeamTemplate, using signer: Curve25519.Signing.PrivateKey) throws -> Data {
        guard value.isValid else { throw Failure.invalidTemplate }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(value)
        let signature = try signer.signature(for: domain + payload)
        let envelope = try encoder.encode(Envelope(formatVersion: version, payload: payload, signature: signature))
        guard envelope.count <= limit else { throw Failure.oversized }
        return envelope
    }

    public static func verifiedTemplate(
        from bytes: Data,
        trustedKey: Curve25519.Signing.PublicKey
    ) throws -> SpaceTeamTemplate {
        guard bytes.count <= limit else { throw Failure.oversized }
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(Envelope.self, from: bytes)
        guard envelope.formatVersion == version else { throw Failure.unsupportedVersion }
        guard trustedKey.isValidSignature(envelope.signature, for: domain + envelope.payload) else {
            throw Failure.invalidSignature
        }
        let value = try decoder.decode(SpaceTeamTemplate.self, from: envelope.payload)
        guard value.isValid else { throw Failure.invalidTemplate }
        return value
    }
}
