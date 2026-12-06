import CryptoKit
import Foundation
import Network
import Security

/// An explicit, in-memory read grant for exactly one participant in one Workspace.
/// The caller that issues a grant must already be authorized by the owner.
struct WorkspaceReadGrant: Sendable {
    let workspaceID: UUID
    let participantID: UUID
    private let verifier: Data

    static func issue(workspaceID: UUID, participantID: UUID) -> (grant: Self, credential: Data) {
        let key = SymmetricKey(size: .bits256)
        let binding = bindingData(workspaceID: workspaceID, participantID: participantID)
        let verifier = Data(HMAC<SHA256>.authenticationCode(for: binding, using: key))
        return (Self(workspaceID: workspaceID, participantID: participantID, verifier: verifier),
                key.withUnsafeBytes { Data($0) })
    }

    fileprivate func authenticates(_ credential: Data) -> Bool {
        guard credential.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            verifier, authenticating: Self.bindingData(workspaceID: workspaceID, participantID: participantID),
            using: SymmetricKey(data: credential)
        )
    }

    private static func bindingData(workspaceID: UUID, participantID: UUID) -> Data {
        Data("apex.workspace.read.v1:\(workspaceID.uuidString):\(participantID.uuidString)".utf8)
    }
}

/// A small read-only metadata projection. No live listener is registered here.
struct WorkspaceReadProjection: Encodable, Equatable, Sendable {
    let workspaceID: UUID
    let workspaceName: String
    let channelCount: Int
    let pageCount: Int
    let readerParticipantID: UUID

    enum Denial: Error, Equatable {
        case insecureTransport
        case notAuthorized
    }

    /// A future adapter must pass the *same inbound connection* that delivered
    /// the credential, and send the projection only on that TLS connection.
    /// Request headers, URL schemes, and supplied author IDs aren't evidence.
    @MainActor
    static func read(
        workspace: SpaceModel, requestedWorkspaceID: UUID, grant: WorkspaceReadGrant?,
        credential: Data, over connection: NWConnection
    ) throws -> Self {
        guard case .ready = connection.state,
              let transport = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { throw Denial.insecureTransport }
        let version = sec_protocol_metadata_get_negotiated_tls_protocol_version(transport.securityProtocolMetadata)
        guard version == .TLSv12 || version == .TLSv13 else { throw Denial.insecureTransport }

        guard let grant,
              grant.workspaceID == requestedWorkspaceID,
              workspace.id == requestedWorkspaceID,
              grant.authenticates(credential),
              workspace.participants.filter({ $0.id == grant.participantID }).count == 1
        else { throw Denial.notAuthorized }

        return Self(workspaceID: workspace.id, workspaceName: workspace.name,
                    channelCount: workspace.channels.count, pageCount: workspace.pages.count,
                    readerParticipantID: grant.participantID)
    }
}
