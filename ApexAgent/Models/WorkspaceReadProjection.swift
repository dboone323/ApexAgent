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

    enum ProjectionError: Error, Equatable {
        case tooLarge
    }

    /// Bounds the complete encoded projection and does the JSON sizing/trimming
    /// off the caller's actor. Summary construction stays on the caller because
    /// it reads SwiftData relationships; encoding and incremental trimming are
    /// isolated and Sendable-only.
    nonisolated static func boundedProjection(
        workspaceID: UUID,
        workspaceName: String,
        channelCount: Int,
        pageCount: Int,
        readerParticipantID: UUID,
        pages: [WorkspacePageSummary],
        messages: [WorkspaceMessageSummary],
        pendingProposals: [WorkspaceProposalSummary],
        initialTruncated: Bool,
        budget: Int
    ) throws -> Self {
        let encoder = JSONEncoder()

        func make(
            pages: [WorkspacePageSummary],
            messages: [WorkspaceMessageSummary],
            pendingProposals: [WorkspaceProposalSummary],
            truncatedContent: Bool,
            contentBytes: Int
        ) -> Self {
            Self(workspaceID: workspaceID, workspaceName: workspaceName,
                 channelCount: channelCount, pageCount: pageCount,
                 readerParticipantID: readerParticipantID,
                 pages: pages, messages: messages, pendingProposals: pendingProposals,
                 truncatedContent: truncatedContent, contentBytes: contentBytes)
        }

        func sized<T: Encodable>(_ items: [T]) throws -> [(T, Int)] {
            try items.map { item in (item, try encoder.encode(item).count) }
        }

        let sizedPages = try sized(pages)
        let sizedMessages = try sized(messages)
        let sizedProposals = try sized(pendingProposals)

        let base = make(pages: [], messages: [], pendingProposals: [],
                        truncatedContent: initialTruncated, contentBytes: 0)
        let baseBytes = try encoder.encode(base).count

        func metrics(
            pages: [(WorkspacePageSummary, Int)],
            messages: [(WorkspaceMessageSummary, Int)],
            proposals: [(WorkspaceProposalSummary, Int)]
        ) -> (items: Int, bytes: Int, nonEmpty: Int) {
            let itemCount = pages.count + messages.count + proposals.count
            let byteCount = pages.reduce(0) { $0 + $1.1 }
                + messages.reduce(0) { $0 + $1.1 }
                + proposals.reduce(0) { $0 + $1.1 }
            let nonEmpty = (pages.isEmpty ? 0 : 1)
                + (messages.isEmpty ? 0 : 1)
                + (proposals.isEmpty ? 0 : 1)
            return (itemCount, byteCount, nonEmpty)
        }

        var pages = sizedPages
        var messages = sizedMessages
        var proposals = sizedProposals

        func refreshSize() -> Int {
            let m = metrics(pages: pages, messages: messages, proposals: proposals)
            return baseBytes + m.bytes + max(0, m.items - m.nonEmpty)
        }

        var estimated = refreshSize()
        var truncated = initialTruncated
        let safeLimit = max(0, budget - 64)

        func trimOne() -> Bool {
            if !pages.isEmpty {
                pages.removeLast()
            } else if !messages.isEmpty {
                messages.removeLast()
            } else if !proposals.isEmpty {
                proposals.removeLast()
            } else {
                return false
            }
            truncated = true
            estimated = refreshSize()
            return true
        }

        while estimated > safeLimit, trimOne() {}

        // `contentBytes` must equal the final encoding, so iterate to a fixed
        // point. Encoding with a 0 then the digit count converges in one or
        // two steps; trimming already bounded the candidate set below budget-64.
        var contentBytes = 0
        var finalProjection = make(
            pages: pages.map { $0.0 },
            messages: messages.map { $0.0 },
            pendingProposals: proposals.map { $0.0 },
            truncatedContent: truncated,
            contentBytes: 0
        )
        for _ in 0..<8 {
            let encoded = try encoder.encode(finalProjection)
            let size = encoded.count
            guard size <= budget else { throw ProjectionError.tooLarge }
            if size == contentBytes { return finalProjection }
            contentBytes = size
            finalProjection = make(
                pages: pages.map { $0.0 },
                messages: messages.map { $0.0 },
                pendingProposals: proposals.map { $0.0 },
                truncatedContent: truncated,
                contentBytes: contentBytes
            )
        }
        throw ProjectionError.tooLarge
    }

    /// A future adapter must pass the *same inbound connection* that delivered
    /// the credential, and send the projection only on that TLS connection.
    /// Request headers, URL schemes, and supplied author IDs aren't evidence.
    @MainActor
    static func read(
        workspace: SpaceModel, requestedWorkspaceID: UUID, grant: WorkspaceReadGrant?,
        credential: Data, over connection: NWConnection
    ) async throws -> Self {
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

        func isNewer(_ lhs: SpaceMessage, _ rhs: SpaceMessage) -> Bool {
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.id.uuidString > rhs.id.uuidString
        }

        var truncatedContent = false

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
            pages.append(summary)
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
            messages.append(summary)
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
            pendingProposals.append(summary)
        }
        if proposalTotal > proposalLimit { truncatedContent = true }

        let workspaceID = workspace.id
        let workspaceName = workspace.name
        let channelCount = workspace.channels.count
        let pageCount = workspace.pages.count
        let readerParticipantID = grant.participantID

        return try await Task.detached(priority: .utility) {
            try await WorkspaceReadProjection.boundedProjection(
                workspaceID: workspaceID,
                workspaceName: workspaceName,
                channelCount: channelCount,
                pageCount: pageCount,
                readerParticipantID: readerParticipantID,
                pages: pages,
                messages: messages,
                pendingProposals: pendingProposals,
                initialTruncated: truncatedContent,
                budget: 256 * 1024
            )
        }.value
    }
}
