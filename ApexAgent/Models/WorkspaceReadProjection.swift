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
    let pages: [WorkspacePageSummary]
    let messages: [WorkspaceMessageSummary]
    let pendingProposals: [WorkspaceProposalSummary]
    let truncatedContent: Bool
    let contentBytes: Int

    struct WorkspacePageSummary: Encodable, Equatable, Sendable {
        let id: UUID
        let title: String
        let updatedAt: Date
        let lastEditedByName: String
        let content: String
    }

    struct WorkspaceMessageSummary: Encodable, Equatable, Sendable {
        let id: UUID
        let channelID: UUID
        let channelName: String
        let senderName: String
        let timestamp: Date
        let content: String
    }

    struct WorkspaceProposalSummary: Encodable, Equatable, Sendable {
        let id: UUID
        let pageTitle: String
        let authorName: String
        let summary: String
        let createdAt: Date
        let proposedContent: String
    }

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

        let budget = 256 * 1024
        let encoder = JSONEncoder()
        var contentBytes = 0
        var truncatedContent = false

        func add<T>(_ item: T, to array: inout [T], bytes: Int) {
            guard contentBytes + bytes <= budget else {
                truncatedContent = true
                return
            }
            contentBytes += bytes
            array.append(item)
        }

        func encodedBytes<T: Encodable>(_ item: T) throws -> Int {
            try encoder.encode(item).count
        }

        func isNewer(_ lhs: SpaceMessage, _ rhs: SpaceMessage) -> Bool {
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.id.uuidString > rhs.id.uuidString
        }

        let pageLimit = 100
        let pageTotal = Array(workspace.pages).count
        let sortedPages = Array(workspace.pages)
            .sorted(by: { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id.uuidString > rhs.id.uuidString
            })
            .prefix(pageLimit)
        var pages: [WorkspacePageSummary] = []
        for page in sortedPages {
            let summary = WorkspacePageSummary(
                id: page.id,
                title: page.title,
                updatedAt: page.updatedAt,
                lastEditedByName: page.lastEditedByName,
                content: page.markdownBody
            )
            add(summary, to: &pages, bytes: try encodedBytes(summary))
        }
        if pageTotal > pageLimit { truncatedContent = true }

        let messageLimit = 200
        let messageTotal = workspace.channels.reduce(0) { partial, channel in
            partial + channel.messages.filter { !$0.isStreaming }.count
        }

        var candidates: [(message: SpaceMessage, channel: SpaceChannel)] = []
        for channel in workspace.channels {
            for message in channel.messages where !message.isStreaming {
                if candidates.count < 200 {
                    candidates.append((message, channel))
                } else if let oldest = candidates.indices.min(by: {
                    let lhs = candidates[$0].message
                    let rhs = candidates[$1].message
                    if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                    return lhs.id.uuidString < rhs.id.uuidString
                }) {
                    let candidate: (message: SpaceMessage, channel: SpaceChannel) = (message, channel)
                    if isNewer(candidate.message, candidates[oldest].message) {
                        candidates[oldest] = candidate
                    }
                }
            }
        }

        if messageTotal > messageLimit { truncatedContent = true }
        var messages: [WorkspaceMessageSummary] = []
        for (message, channel) in candidates.sorted(by: { isNewer($0.message, $1.message) }) {
            let summary = WorkspaceMessageSummary(
                id: message.id,
                channelID: channel.id,
                channelName: channel.name,
                senderName: message.senderName,
                timestamp: message.timestamp,
                content: message.content
            )
            add(summary, to: &messages, bytes: try encodedBytes(summary))
        }

        let proposalLimit = 50
        let proposalTotal = Array(workspace.proposals).filter { $0.state == .pending }.count
        let sortedProposals = Array(workspace.proposals)
            .filter { $0.state == .pending }
            .sorted(by: { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                return lhs.id.uuidString > rhs.id.uuidString
            })
            .prefix(proposalLimit)
        var pendingProposals: [WorkspaceProposalSummary] = []
        for proposal in sortedProposals {
            let summary = WorkspaceProposalSummary(
                id: proposal.id,
                pageTitle: proposal.pageTitle,
                authorName: proposal.authorName,
                summary: proposal.summary,
                createdAt: proposal.createdAt,
                proposedContent: proposal.proposedContent
            )
            add(summary, to: &pendingProposals, bytes: try encodedBytes(summary))
        }
        if proposalTotal > proposalLimit { truncatedContent = true }

        return Self(workspaceID: workspace.id, workspaceName: workspace.name,
                    channelCount: workspace.channels.count, pageCount: workspace.pages.count,
                    readerParticipantID: grant.participantID,
                    pages: pages, messages: messages, pendingProposals: pendingProposals,
                    truncatedContent: truncatedContent, contentBytes: contentBytes)
    }
}
