import Foundation
import SwiftData

// MARK: - Space Enums

public enum SpaceOrchestrationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case mentionDriven = "mention_driven"
    case chiefOfStaffModerated = "chief_of_staff"
    case roundRobin = "round_robin"
    case parallelSwarm = "parallel_swarm"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mentionDriven: return "@Mention Driven"
        case .chiefOfStaffModerated: return "Chief of Staff"
        case .roundRobin: return "Round-Robin"
        case .parallelSwarm: return "Parallel Swarm"
        }
    }

    public var symbolName: String {
        switch self {
        case .mentionDriven: return "at"
        case .chiefOfStaffModerated: return "person.crop.square.fill"
        case .roundRobin: return "arrow.triangle.2.circlepath"
        case .parallelSwarm: return "sparkles.rectangle.stack.fill"
        }
    }
}

public enum SpaceParticipantKind: String, Codable, CaseIterable, Sendable {
    case humanLocal = "human_local"
    case humanRemote = "human_remote"
    case botProfile = "bot_profile"
    case remoteA2AAgent = "remote_a2a"

    public var isHuman: Bool {
        self == .humanLocal || self == .humanRemote
    }

    public var isAgent: Bool {
        self == .botProfile || self == .remoteA2AAgent
    }
}

public enum SpaceParticipantRole: String, Codable, CaseIterable, Sendable {
    case owner = "owner"
    case admin = "admin"
    case member = "member"
    case guest = "guest"
    case agentTeammate = "agent_teammate"

    public var badgeLabel: String {
        switch self {
        case .owner: return "OWNER"
        case .admin: return "ADMIN"
        case .member: return "HUMAN"
        case .guest: return "GUEST"
        case .agentTeammate: return "AGENT"
        }
    }
}

public enum SpacePresenceState: String, Codable, CaseIterable, Sendable {
    case online = "online"
    case idle = "idle"
    case generating = "generating"
    case offline = "offline"
}

/// Roster wording distinguishes saved teammate availability from proof of a live turn.
enum SpaceTeammatePresence: String {
    case configured = "Configured"
    case idle = "Idle"
    case responding = "Responding"
    case offline = "Offline"
    case unverified = "Status unverified"

    @MainActor
    static func project(
        _ participant: SpaceParticipant, in space: SpaceModel, runningChannels: [UUID: Bool]
    ) -> Self {
        guard space.participants.contains(where: { $0.id == participant.id }),
              participant.kind.isAgent else { return .unverified }
        if participant.presenceState == .offline { return .offline }
        guard participant.kind == .botProfile else { return .unverified }

        switch participant.presenceState {
        case .online: return .configured
        case .idle: return .idle
        case .offline: return .offline
        case .generating:
            // Persisted "generating" is not enough after relaunch. Require live
            // channel state and a streaming message by this exact participant.
            let current = space.channels.contains { channel in
                runningChannels[channel.id] == true && channel.messages.contains {
                    $0.isStreaming && $0.senderParticipantId == participant.id && $0.senderKind == .bot
                }
            }
            return current ? .responding : .idle
        }
    }
}

public enum SpaceChannelType: String, Codable, CaseIterable, Sendable {
    case chat = "chat"
    case playbookRun = "playbook_run"
    case debateRoom = "debate_room"
}

public enum SpaceSenderKind: String, Codable, CaseIterable, Sendable {
    case human = "human"
    case bot = "bot"
    case system = "system"
}

public enum SpaceProposalState: String, Codable, CaseIterable, Sendable {
    case pending = "pending"
    case approved = "approved"
    case denied = "denied"
    case modified = "modified"
}

/// Local role configuration only. It is not a runtime tool grant or a work queue.
struct SpaceTeammateDefinition: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable { case reviewer }
    enum Tool: String, Codable, CaseIterable, Sendable {
        case readFile = "read_file"
        case searchFiles = "file_search"
    }
    enum Permission: String, Codable, Sendable {
        case reviewOnly
        case draftForReview
    }

    let role: Role
    let brief: String
    let tools: [Tool]
    let permission: Permission

    init(brief: String, tools: Set<Tool>, permission: Permission) {
        self.role = .reviewer
        self.brief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tools = Tool.allCases.filter { tools.contains($0) }
        self.permission = permission
    }

    var isValid: Bool { !brief.isEmpty && brief.count <= 2_000 }
}

/// One owner-requested local review checkpoint. Not a model memory store.
///
/// Priority-inversion note (#285): the real page link check performs network fetches on a
/// default-QoS thread; the app's main (user-interactive) thread can observe a framework-level
/// blocking wait (the #285 Hang Risk pattern) while waiting for that fetch. There is deliberately
/// NO first-party main-thread wait in this path. The guard test
/// `PriorityInversionEditPathGuardTests` fails if a first-party block is reintroduced.
struct SpaceTeammateLinkReview: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case queued, claimed, completed, inputChanged }
    let id: UUID
    let spaceID: UUID
    let memberID: UUID
    let profileID: UUID
    let pageID: UUID
    let pageVersion: Date
    var phase: Phase = .queued
    var claimToken: UUID?
    var checkpointStep: Int?
    var extractedLinkCount: Int?
    var extractedMissingCount: Int?
    var linkCount: Int?
    var missingCount: Int?
    var reviewRequired: Bool?
    var reviewedAt: Date?
    var reviewedByID: UUID?

    var isPending: Bool { phase == .queued || phase == .claimed }
    var needsOwnerReview: Bool { phase == .completed && (reviewRequired ?? true) && reviewedAt == nil }

    func phase(for selectedPage: SpacePage?) -> Phase? {
        guard let selectedPage, selectedPage.space?.id == spaceID, selectedPage.id == pageID else { return nil }
        if phase == .completed, selectedPage.updatedAt != pageVersion { return nil }
        return phase
    }
}

// MARK: - SwiftData Models

@Model
public final class SpaceModel {
    public var id: UUID
    public var name: String
    public var iconName: String
    public var summary: String
    public var workspacePath: String
    public var memoryNamespace: String
    public var defaultOrchestrationModeRaw: String
    public var executionTargetRaw: String = "host"
    public var inviteToken: String
    public var createdAt: Date
    public var updatedAt: Date

    @Relationship(deleteRule: .cascade, inverse: \SpaceChannel.space)
    public var channels: [SpaceChannel] = []

    @Relationship(deleteRule: .cascade, inverse: \SpaceParticipant.space)
    public var participants: [SpaceParticipant] = []

    @Relationship(deleteRule: .cascade, inverse: \SpacePage.space)
    public var pages: [SpacePage] = []

    @Relationship(deleteRule: .cascade, inverse: \SpacePageProposal.space)
    public var proposals: [SpacePageProposal] = []

    public init(
        id: UUID = UUID(),
        name: String,
        iconName: String = "person.3.sequence.fill",
        summary: String = "",
        workspacePath: String? = nil,
        defaultOrchestrationMode: SpaceOrchestrationMode = .mentionDriven,
        executionTargetRaw: String = "host"
    ) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.summary = summary
        let baseDir = ApexAgentStoragePaths.directory("spaces")
            .appendingPathComponent(id.uuidString, isDirectory: true)
        self.workspacePath = workspacePath ?? baseDir.appendingPathComponent("workspace").path
        self.memoryNamespace = "spaces/\(id.uuidString)"
        self.defaultOrchestrationModeRaw = defaultOrchestrationMode.rawValue
        self.executionTargetRaw = executionTargetRaw
        self.inviteToken = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    public var orchestrationMode: SpaceOrchestrationMode {
        get { SpaceOrchestrationMode(rawValue: defaultOrchestrationModeRaw) ?? .mentionDriven }
        set { defaultOrchestrationModeRaw = newValue.rawValue }
    }

    public var executionTarget: String { executionTargetRaw }

    public var isSandboxVM: Bool { executionTargetRaw == "tartVM" }

    public var isSeatbelt: Bool { executionTargetRaw == "seatbelt" }

    public var sortedChannels: [SpaceChannel] {
        channels.sorted { $0.createdAt < $1.createdAt }
    }

    public var sortedPages: [SpacePage] {
        pages.sorted { $0.updatedAt > $1.updatedAt }
    }

    public var humanParticipants: [SpaceParticipant] {
        participants
            .filter { $0.kind.isHuman }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public var agentParticipants: [SpaceParticipant] {
        participants
            .filter { $0.kind.isAgent }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public var pendingProposals: [SpacePageProposal] {
        proposals
            .filter { $0.state == .pending }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public var sortedProposals: [SpacePageProposal] {
        proposals.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - Files-First Memory Tier Paths

    public var memoryFilePath: String {
        let ws = (workspacePath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: ws).appendingPathComponent("MEMORY.md").path
    }

    public var personaFilePath: String {
        let ws = (workspacePath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: ws).appendingPathComponent("PERSONA.md").path
    }

    public var userFilePath: String {
        let ws = (workspacePath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: ws).appendingPathComponent("USER.md").path
    }

    public var dailyNotesDirectoryPath: String {
        let ws = (workspacePath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: ws).appendingPathComponent("daily").path
    }
}

@Model
public final class SpaceParticipant {
    public var id: UUID
    public var displayName: String
    public var handle: String
    public var roleTitle: String
    public var avatarSymbol: String
    public var colorHex: String
    public var kindRaw: String
    public var roleRaw: String
    public var presenceStateRaw: String
    public var botProfileId: UUID?
    public var a2aEndpointURL: String?
    // Optional for existing memberships. Only the local roster editor writes it.
    var teammateDefinitionData: Data?
    var teammateLinkReviewData: Data?
    public var joinedAt: Date

    public var space: SpaceModel?

    public init(
        id: UUID = UUID(),
        displayName: String,
        handle: String? = nil,
        roleTitle: String = "",
        avatarSymbol: String = "person.fill",
        colorHex: String = "#7C5CFF",
        kind: SpaceParticipantKind,
        role: SpaceParticipantRole,
        presenceState: SpacePresenceState = .online,
        botProfileId: UUID? = nil,
        a2aEndpointURL: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.handle = Self.normalizeHandle(handle ?? displayName)
        self.roleTitle = roleTitle
        self.avatarSymbol = avatarSymbol
        self.colorHex = colorHex
        self.kindRaw = kind.rawValue
        self.roleRaw = role.rawValue
        self.presenceStateRaw = presenceState.rawValue
        self.botProfileId = botProfileId
        self.a2aEndpointURL = a2aEndpointURL
        self.joinedAt = Date()
    }

    public var kind: SpaceParticipantKind {
        get { SpaceParticipantKind(rawValue: kindRaw) ?? .humanLocal }
        set { kindRaw = newValue.rawValue }
    }

    public var role: SpaceParticipantRole {
        get { SpaceParticipantRole(rawValue: roleRaw) ?? .member }
        set { roleRaw = newValue.rawValue }
    }

    public var presenceState: SpacePresenceState {
        get { SpacePresenceState(rawValue: presenceStateRaw) ?? .online }
        set { presenceStateRaw = newValue.rawValue }
    }

    var teammateDefinition: SpaceTeammateDefinition? {
        guard kind == .botProfile, role == .agentTeammate, botProfileId != nil,
              let teammateDefinitionData,
              let stored = try? JSONDecoder().decode(SpaceTeammateDefinition.self, from: teammateDefinitionData),
              stored.isValid else { return nil }
        return stored
    }

    var teammateLinkReview: SpaceTeammateLinkReview? {
        teammateLinkReviews.last
    }

    var teammateLinkReviews: [SpaceTeammateLinkReview] {
        (try? storedTeammateLinkReviews()) ?? []
    }

    /// Reads the original single-receipt format as well as the ordered queue.
    func storedTeammateLinkReviews() throws -> [SpaceTeammateLinkReview] {
        guard teammateDefinition != nil, let data = teammateLinkReviewData, let space else { return [] }
        let decoder = JSONDecoder()
        let entries: [SpaceTeammateLinkReview]
        if let decoded = try? decoder.decode([SpaceTeammateLinkReview].self, from: data) {
            entries = decoded
        } else {
            entries = [try decoder.decode(SpaceTeammateLinkReview.self, from: data)]
        }
        return entries.filter {
            $0.spaceID == space.id && $0.memberID == id && $0.profileID == botProfileId
        }
    }

    public static func normalizeHandle(_ raw: String) -> String {
        let cleaned = raw
            .lowercased()
            .replacingOccurrences(of: "@", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return cleaned.isEmpty ? "member" : cleaned
    }
}

@Model
public final class SpaceChannel {
    public var id: UUID
    public var name: String
    public var topic: String
    public var channelTypeRaw: String
    public var activePlaybookRunId: UUID?
    public var createdAt: Date
    public var updatedAt: Date

    public var space: SpaceModel?

    @Relationship(deleteRule: .cascade, inverse: \SpaceMessage.channel)
    public var messages: [SpaceMessage] = []

    public init(
        id: UUID = UUID(),
        name: String,
        topic: String = "",
        channelType: SpaceChannelType = .chat
    ) {
        self.id = id
        self.name = Self.normalizeChannelName(name)
        self.topic = topic
        self.channelTypeRaw = channelType.rawValue
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    public var channelType: SpaceChannelType {
        get { SpaceChannelType(rawValue: channelTypeRaw) ?? .chat }
        set { channelTypeRaw = newValue.rawValue }
    }

    public var rootMessages: [SpaceMessage] {
        messages
            .filter { $0.threadParentId == nil }
            .sorted { $0.timestamp < $1.timestamp }
    }

    public func threadReplies(for parentId: UUID) -> [SpaceMessage] {
        messages
            .filter { $0.threadParentId == parentId }
            .sorted { $0.timestamp < $1.timestamp }
    }

    public static func normalizeChannelName(_ raw: String) -> String {
        let cleaned = raw
            .lowercased()
            .replacingOccurrences(of: "#", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        return cleaned.isEmpty ? "general" : cleaned
    }
}

@Model
public final class SpaceMessage {
    public var id: UUID
    public var senderParticipantId: UUID
    public var senderName: String
    public var senderHandle: String
    public var senderKindRaw: String
    public var senderAvatarSymbol: String
    public var content: String
    public var timestamp: Date
    public var threadParentId: UUID?
    public var mentionedHandlesCSV: String
    public var isStreaming: Bool

    public var channel: SpaceChannel?

    public init(
        id: UUID = UUID(),
        senderParticipantId: UUID,
        senderName: String,
        senderHandle: String,
        senderKind: SpaceSenderKind,
        senderAvatarSymbol: String = "person.fill",
        content: String,
        timestamp: Date = Date(),
        threadParentId: UUID? = nil,
        mentionedHandles: [String] = [],
        isStreaming: Bool = false
    ) {
        self.id = id
        self.senderParticipantId = senderParticipantId
        self.senderName = senderName
        self.senderHandle = senderHandle
        self.senderKindRaw = senderKind.rawValue
        self.senderAvatarSymbol = senderAvatarSymbol
        self.content = content
        self.timestamp = timestamp
        self.threadParentId = threadParentId
        self.mentionedHandlesCSV = mentionedHandles.joined(separator: ",")
        self.isStreaming = isStreaming
    }

    public var senderKind: SpaceSenderKind {
        get { SpaceSenderKind(rawValue: senderKindRaw) ?? .human }
        set { senderKindRaw = newValue.rawValue }
    }

    public var mentionedHandles: [String] {
        get {
            mentionedHandlesCSV
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        set {
            mentionedHandlesCSV = newValue.joined(separator: ",")
        }
    }
}

@Model
public final class SpacePage {
    public var id: UUID
    public var title: String
    public var markdownBody: String
    public var lastEditedByName: String
    public var createdAt: Date
    public var updatedAt: Date

    public var space: SpaceModel?

    public init(
        id: UUID = UUID(),
        title: String,
        markdownBody: String,
        lastEditedByName: String = "System"
    ) {
        self.id = id
        self.title = title
        self.markdownBody = markdownBody
        self.lastEditedByName = lastEditedByName
        self.createdAt = Date()
        self.updatedAt = Date()
    }
}

// MARK: - Local Workspace Activity

struct SpaceActivityEntry: Identifiable {
    enum Kind: String {
        case message = "Message"
        case reply = "Reply"
        case pageEdit = "Latest page edit"
        case pendingProposal = "Pending proposal"

        var icon: String {
            switch self {
            case .message: "bubble"
            case .reply: "arrowshape.turn.up.left"
            case .pageEdit: "doc.text"
            case .pendingProposal: "clock.badge"
            }
        }
    }

    let sourceID: UUID
    let kind: Kind
    let timestamp: Date
    let actor: String
    let subject: String
    var id: String { "\(kind.rawValue):\(sourceID.uuidString)" }

    @MainActor
    static func recent(in space: SpaceModel, limit: Int = 30) -> [SpaceActivityEntry] {
        guard limit > 0 else { return [] }

        var entries = space.channels.flatMap { channel in
            channel.messages.lazy.filter { !$0.isStreaming }.map { message in
                SpaceActivityEntry(
                    sourceID: message.id, kind: message.threadParentId == nil ? .message : .reply,
                    timestamp: message.timestamp, actor: message.senderName, subject: "#\(channel.name)"
                )
            }
        }
        entries += space.pages.map { page in
            SpaceActivityEntry(
                sourceID: page.id, kind: .pageEdit, timestamp: page.updatedAt,
                actor: page.lastEditedByName, subject: page.title
            )
        }
        entries += space.proposals.lazy.filter { $0.state == .pending }.map { proposal in
            SpaceActivityEntry(
                sourceID: proposal.id, kind: .pendingProposal, timestamp: proposal.createdAt,
                actor: proposal.authorName, subject: proposal.pageTitle
            )
        }

        return Array(entries.sorted {
            $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp
        }.prefix(limit))
    }
}

// MARK: - Space Page Proposal (Human-in-the-Loop Diff Staging)

@Model
public final class SpacePageProposal {
    public var id: UUID
    public var pageId: UUID
    public var pageTitle: String
    public var authorBotId: UUID?
    public var authorName: String
    public var summary: String
    public var originalContent: String
    public var proposedContent: String
    public var stateRaw: String
    public var createdAt: Date
    public var reviewedAt: Date?
    public var userFeedback: String?

    public var space: SpaceModel?

    public init(
        id: UUID = UUID(),
        pageId: UUID,
        pageTitle: String,
        authorBotId: UUID? = nil,
        authorName: String = "Agent",
        summary: String,
        originalContent: String,
        proposedContent: String,
        state: SpaceProposalState = .pending
    ) {
        self.id = id
        self.pageId = pageId
        self.pageTitle = pageTitle
        self.authorBotId = authorBotId
        self.authorName = authorName
        self.summary = summary
        self.originalContent = originalContent
        self.proposedContent = proposedContent
        self.stateRaw = state.rawValue
        self.createdAt = Date()
    }

    public var state: SpaceProposalState {
        get { SpaceProposalState(rawValue: stateRaw) ?? .pending }
        set { stateRaw = newValue.rawValue }
    }
}

public enum ChatAutocomplete {

    public enum Trigger: Character, Sendable {
        case mention = "@"
        case command = "/"
    }

    public struct Suggestion: Identifiable, Hashable, Sendable {
        public let id: UUID
        public let display: String
        public let insertion: String
        public init(display: String, insertion: String) {
            self.id = UUID()
            self.display = display
            self.insertion = insertion
        }
    }

    public static func currentToken(in text: String) -> String? {
        if text.isEmpty { return nil }
        var start = text.endIndex
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isWhitespace { break }
            start = prev
        }
        if start == text.endIndex { return nil }
        return String(text[start..<text.endIndex])
    }

    public static func trigger(for token: String) -> Trigger? {
        guard let first = token.first else { return nil }
        switch first {
        case "@": return .mention
        case "/": return .command
        default: return nil
        }
    }

    public static func isActiveTrigger(in text: String) -> Bool {
        guard let token = currentToken(in: text) else { return false }
        return trigger(for: token) != nil
    }

    public static func query(for token: String) -> String {
        guard token.count > 1 else { return "" }
        return String(token.dropFirst())
    }

    public static func mentionSuggestions(botNames: [String], query: String) -> [Suggestion] {
        let q = query.lowercased()
        return botNames
            .filter { bot in
                if q.isEmpty { return true }
                if bot.localizedCaseInsensitiveContains(q) { return true }
                return handle(for: bot).localizedCaseInsensitiveContains(q)
            }
            .map { name in
                Suggestion(display: name, insertion: "@" + handle(for: name))
            }
    }

    public static func commandSuggestions(commands: [String], query: String) -> [Suggestion] {
        let q = query.lowercased()
        return commands
            .filter { q.isEmpty || $0.localizedCaseInsensitiveContains(q) }
            .map { Suggestion(display: $0, insertion: "/" + $0) }
    }

    public static func applyInsertion(_ insertion: String, to text: String) -> String {
        guard let token = currentToken(in: text) else {
            var result = text + insertion
            if !result.hasSuffix(" ") { result += " " }
            return result
        }
        let tokenStart = text.index(text.endIndex, offsetBy: -token.count)
        var result = String(text[..<tokenStart]) + insertion
        if !result.hasSuffix(" ") { result += " " }
        return result
    }

    private static func handle(for raw: String) -> String {
        let cleaned = raw
            .lowercased()
            .replacingOccurrences(of: "@", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return cleaned.isEmpty ? "member" : cleaned
    }
}
