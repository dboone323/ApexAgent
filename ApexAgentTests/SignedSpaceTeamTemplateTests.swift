import CryptoKit
import Foundation
import Testing
@testable import ApexAgentCore

struct SignedSpaceTeamTemplateTests {
    private let template = SpaceTeamTemplate(
        title: "Design Review",
        channels: [.init(name: "General"), .init(name: "Reviews", topic: "Review queue")],
        roleNames: ["Facilitator", "Reviewer"]
    )

    @Test func signedTemplateRoundTripsUnderTheCallerTrustedKey() throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try SignedSpaceTeamTemplate.sign(template, using: key)
        #expect(try SignedSpaceTeamTemplate.verifiedTemplate(from: signed, trustedKey: key.publicKey) == template)
        let object = try #require(JSONSerialization.jsonObject(with: signed) as? [String: Any])
        #expect(Set(object.keys) == ["formatVersion", "payload", "signature"])
        let encodedPayload = try #require(object["payload"] as? String)
        let payload = try #require(Data(base64Encoded: encodedPayload))
        let fields = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(Set(fields.keys) == ["title", "channels", "roleNames"])
    }

    @Test func modifiedPayloadAndUnknownSignerDoNotVerify() throws {
        let key = Curve25519.Signing.PrivateKey()
        let unknown = Curve25519.Signing.PrivateKey()
        let signed = try SignedSpaceTeamTemplate.sign(template, using: key)
        #expect(throws: SignedSpaceTeamTemplate.Failure.invalidSignature) {
            try SignedSpaceTeamTemplate.verifiedTemplate(from: signed, trustedKey: unknown.publicKey)
        }
        var object = try #require(JSONSerialization.jsonObject(with: signed) as? [String: Any])
        let edit = SpaceTeamTemplate(title: "Other Review", channels: template.channels, roleNames: template.roleNames)
        object["payload"] = try JSONEncoder().encode(edit).base64EncodedString()
        let changed = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: SignedSpaceTeamTemplate.Failure.invalidSignature) {
            try SignedSpaceTeamTemplate.verifiedTemplate(from: changed, trustedKey: key.publicKey)
        }
    }

    @Test func rejectsUnsupportedVersionsOversizeAndAmbiguousTemplates() throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try SignedSpaceTeamTemplate.sign(template, using: key)
        var object = try #require(JSONSerialization.jsonObject(with: signed) as? [String: Any])
        object["formatVersion"] = 2
        let future = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: SignedSpaceTeamTemplate.Failure.unsupportedVersion) {
            try SignedSpaceTeamTemplate.verifiedTemplate(from: future, trustedKey: key.publicKey)
        }
        #expect(throws: SignedSpaceTeamTemplate.Failure.oversized) {
            try SignedSpaceTeamTemplate.verifiedTemplate(from: Data(repeating: 0, count: 131_073), trustedKey: key.publicKey)
        }
        let invalid = SpaceTeamTemplate(title: "Design", channels: [], roleNames: ["Reviewer", " reviewer "])
        #expect(throws: SignedSpaceTeamTemplate.Failure.invalidTemplate) {
            try SignedSpaceTeamTemplate.sign(invalid, using: key)
        }
    }
}
