import Foundation
import Combine

// MARK: - Action approval queue (#323 core slice)
//
// A durable queue for actions that are external, destructive, or costly. The
// queue only records decisions; it never executes an action. Approval is the
// caller's explicit step, so a pending entry cannot mutate the world by itself.

enum ApprovalRisk: String, Codable, Sendable, CaseIterable {
    case low
    case medium
    case high
    case critical

    var requiresExplicitApproval: Bool {
        self == .high || self == .critical
    }
}

enum ApprovalStatus: String, Codable, Sendable {
    case pending
    case approved
    case rejected
    case edited
    case expired
}

struct ActionApprovalRequest: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let dedupeKey: String
    let source: String
    let title: String
    let rationale: String
    var touches: [String]
    let risk: ApprovalRisk
    var amountMinor: Int?
    var currency: String?
    let createdAt: Date
    var status: ApprovalStatus
    var resolvedAt: Date?
    var resolutionNote: String?
    var revision: Int

    init(
        id: UUID = UUID(),
        dedupeKey: String,
        source: String,
        title: String,
        rationale: String,
        touches: [String],
        risk: ApprovalRisk,
        amountMinor: Int? = nil,
        currency: String? = nil,
        createdAt: Date = Date(),
        status: ApprovalStatus = .pending,
        resolvedAt: Date? = nil,
        resolutionNote: String? = nil,
        revision: Int = 1
    ) {
        self.id = id
        self.dedupeKey = dedupeKey
        self.source = source
        self.title = title
        self.rationale = rationale
        self.touches = touches
        self.risk = risk
        self.amountMinor = amountMinor
        self.currency = currency
        self.createdAt = createdAt
        self.status = status
        self.resolvedAt = resolvedAt
        self.resolutionNote = resolutionNote
        self.revision = revision
    }

    var amountText: String? {
        guard let amountMinor else { return nil }
        let dollars = Double(amountMinor) / 100.0
        return String(format: "%@ %.2f", currency ?? "USD", dollars)
    }

    /// Plain-language summary for the decision inbox and notifications.
    var summary: String {
        let touchesText = touches.joined(separator: ", ")
        var text = "\(title)\nWhy: \(rationale)\nTouches: \(touchesText)"
        if let amount = amountText {
            text += "\nAmount: \(amount)"
        }
        return text
    }
}

enum ApprovalQueueError: Error, Equatable {
    case notFound
    case alreadyResolved(String)
    case invalidRequest(String)
    case capacityExceeded
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "Approval request not found."
        case .alreadyResolved(let note):
            return "Approval request is already resolved: \(note)"
        case .invalidRequest(let reason):
            return reason
        case .capacityExceeded:
            return "Approval queue is full of unresolved requests; resolve or edit existing entries before adding another."
        case .saveFailed(let reason):
            return "Could not save approval queue: \(reason)"
        }
    }
}

enum ActionApprovalPolicy {
    static func validate(_ request: ActionApprovalRequest) -> String? {
        guard !request.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Approval title is required."
        }
        guard !request.rationale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Approval rationale is required."
        }
        guard !request.touches.isEmpty else {
            return "Approval must list what the action touches."
        }
        if let amount = request.amountMinor, amount < 0 {
            return "Amount cannot be negative."
        }
        if request.amountMinor != nil, (request.currency?.isEmpty ?? true) {
            return "Currency is required when an amount is present."
        }
        return nil
    }

    /// Every queued action is a human decision, but high/critical and any
    /// monetary amount are the explicit hard stops.
    static func requiresExplicitApproval(_ request: ActionApprovalRequest) -> Bool {
        request.amountMinor != nil || request.risk.requiresExplicitApproval
    }
}

struct ActionApprovalQueueStore: Sendable {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func load() throws -> [ActionApprovalRequest] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([ActionApprovalRequest].self, from: data)
    }

    func save(_ requests: [ActionApprovalRequest]) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(requests)
            try data.write(to: url, options: .atomic)
        } catch {
            throw ApprovalQueueError.saveFailed(error.localizedDescription)
        }
    }
}

@MainActor
final class ActionApprovalQueue: ObservableObject {
    @Published private(set) var requests: [ActionApprovalRequest]
    private let store: ActionApprovalQueueStore
    private let maxRetained = 200

    init(store: ActionApprovalQueueStore) throws {
        self.store = store
        self.requests = try store.load()
    }

    var pending: [ActionApprovalRequest] {
        requests.filter { $0.status == .pending }.sorted { $0.createdAt < $1.createdAt }
    }

    func enqueue(_ request: ActionApprovalRequest) throws -> ActionApprovalRequest {
        if let reason = ActionApprovalPolicy.validate(request) {
            throw ApprovalQueueError.invalidRequest(reason)
        }
        if let existing = requests.first(where: { $0.dedupeKey == request.dedupeKey }) {
            return existing
        }
        let next = try trimmed(requests + [request])
        try store.save(next)
        requests = next
        return request
    }

    @discardableResult
    func approve(_ id: UUID, note: String? = nil) throws -> ActionApprovalRequest {
        try resolve(id, to: .approved, note: note ?? "Approved")
    }

    @discardableResult
    func reject(_ id: UUID, note: String) throws -> ActionApprovalRequest {
        try resolve(id, to: .rejected, note: note)
    }

    /// Edits supersede the pending entry and re-queue a revision. The original
    /// stays in history as `.edited`; the new revision is pending.
    @discardableResult
    func edit(_ id: UUID, note: String) throws -> ActionApprovalRequest {
        guard let old = requests.first(where: { $0.id == id && $0.status == .pending }) else {
            throw ApprovalQueueError.notFound
        }
        let revised = ActionApprovalRequest(
            dedupeKey: "\(old.dedupeKey)#edit\(old.revision + 1)",
            source: old.source,
            title: old.title,
            rationale: "\(old.rationale)\nEdit: \(note)",
            touches: old.touches,
            risk: old.risk,
            amountMinor: old.amountMinor,
            currency: old.currency,
            createdAt: Date(),
            revision: old.revision + 1
        )
        var next = requests.map { current in
            guard current.id == old.id else { return current }
            var edited = current
            edited.status = .edited
            edited.resolvedAt = Date()
            edited.resolutionNote = "Superseded by revision \(revised.revision)"
            return edited
        } + [revised]
        next = try trimmed(next)
        try store.save(next)
        requests = next
        return revised
    }

    private func resolve(_ id: UUID, to status: ApprovalStatus, note: String) throws -> ActionApprovalRequest {
        guard let index = requests.firstIndex(where: { $0.id == id && $0.status == .pending }) else {
            if let current = requests.first(where: { $0.id == id }) {
                throw ApprovalQueueError.alreadyResolved(current.resolutionNote ?? "resolved")
            }
            throw ApprovalQueueError.notFound
        }
        var next = requests
        next[index].status = status
        next[index].resolvedAt = Date()
        next[index].resolutionNote = note
        try store.save(next)
        requests = next
        return next[index]
    }

    private func trimmed(_ candidates: [ActionApprovalRequest]) throws -> [ActionApprovalRequest] {
        var next = candidates
        let overflow = next.count - maxRetained
        guard overflow > 0 else {
            guard next.filter({ $0.status == .pending }).count <= maxRetained else {
                throw ApprovalQueueError.capacityExceeded
            }
            return next
        }

        var dropped = 0
        for index in next.indices.reversed() where next[index].status != .pending && dropped < overflow {
            next.remove(at: index)
            dropped += 1
        }
        guard dropped == overflow,
              next.filter({ $0.status == .pending }).count <= maxRetained
        else {
            throw ApprovalQueueError.capacityExceeded
        }
        return next
    }
}