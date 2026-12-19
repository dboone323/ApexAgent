import Foundation

// MARK: - Shared whiteboard core (#324 core slice)

public enum WhiteboardActorKind: String, Codable, Sendable, Equatable {
    case user
    case agent
}

public struct WhiteboardActor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let kind: WhiteboardActorKind

    public init(id: String, name: String, kind: WhiteboardActorKind = .user) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

public enum WhiteboardItemKind: String, Codable, Sendable, Equatable {
    case shape
    case text
    case sticky
}

public struct WhiteboardFrame: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        width > 0 && height > 0
    }
}

public struct WhiteboardItem: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: WhiteboardItemKind
    public var text: String
    public var frame: WhiteboardFrame
    public var color: String
    public var zIndex: Int
    public var isDeleted: Bool
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        kind: WhiteboardItemKind,
        text: String,
        frame: WhiteboardFrame,
        color: String = "#FFFFFF",
        zIndex: Int = 0,
        isDeleted: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.frame = frame
        self.color = color
        self.zIndex = zIndex
        self.isDeleted = isDeleted
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isVisible: Bool {
        !isDeleted
    }
}

public enum WhiteboardOperationKind: String, Codable, Sendable, Equatable {
    case add
    case move
    case resize
    case updateText
    case delete
    case restore
    case undo
}

public struct WhiteboardOperation: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sequence: Int
    public let timestamp: Date
    public let actor: WhiteboardActor
    public let kind: WhiteboardOperationKind
    public let itemID: UUID
    public let before: WhiteboardItem?
    public let after: WhiteboardItem?

    public init(
        id: UUID = UUID(),
        sequence: Int,
        timestamp: Date,
        actor: WhiteboardActor,
        kind: WhiteboardOperationKind,
        itemID: UUID,
        before: WhiteboardItem?,
        after: WhiteboardItem?
    ) {
        self.id = id
        self.sequence = sequence
        self.timestamp = timestamp
        self.actor = actor
        self.kind = kind
        self.itemID = itemID
        self.before = before
        self.after = after
    }
}

public struct WhiteboardEdit: Sendable, Equatable {
    public let session: WhiteboardSession
    public let operation: WhiteboardOperation

    public init(session: WhiteboardSession, operation: WhiteboardOperation) {
        self.session = session
        self.operation = operation
    }
}

public enum WhiteboardError: Error, Equatable, LocalizedError {
    case duplicateItem(UUID)
    case emptyText
    case invalidFrame
    case notFound(UUID)
    case alreadyDeleted(UUID)
    case staleSequence(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyText:
            return "Whiteboard text items need non-empty text."
        case .invalidFrame:
            return "Whiteboard items need a width and height greater than zero."
        case .notFound(let id):
            return "Whiteboard item \(id.uuidString) was not found."
        case .alreadyDeleted(let id):
            return "Whiteboard item \(id.uuidString) is already deleted."
        case .duplicateItem(let id):
            return "Whiteboard item \(id.uuidString) already exists."
        case .staleSequence(let expected, let actual):
            return "Whiteboard operation sequence \(actual) is stale; expected \(expected)."
        }
    }
}

public struct WhiteboardSession: Codable, Sendable, Equatable {
    public let spaceID: UUID
    public let title: String
    public private(set) var items: [WhiteboardItem]
    public private(set) var history: [WhiteboardOperation]
    public private(set) var undoStack: [WhiteboardOperation]
    public private(set) var redoStack: [WhiteboardOperation]
    private var nextSequence: Int

    public init(
        spaceID: UUID,
        title: String,
        items: [WhiteboardItem],
        history: [WhiteboardOperation],
        undoStack: [WhiteboardOperation],
        redoStack: [WhiteboardOperation],
        nextSequence: Int
    ) {
        self.spaceID = spaceID
        self.title = title
        self.items = items
        self.history = history
        self.undoStack = undoStack
        self.redoStack = redoStack
        self.nextSequence = nextSequence
    }

    public static func empty(spaceID: UUID, title: String, now: Date = Date()) -> WhiteboardSession {
        WhiteboardSession(
            spaceID: spaceID,
            title: title,
            items: [],
            history: [],
            undoStack: [],
            redoStack: [],
            nextSequence: 0
        )
    }

    public var undoCount: Int { undoStack.count }
    public var redoCount: Int { redoStack.count }
    public var visibleItems: [WhiteboardItem] {
        items.filter(\.isVisible)
    }

    @discardableResult
    public func adding(
        _ item: WhiteboardItem,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit {
        try validate(item)
        guard !items.contains(where: { $0.id == item.id }) else {
            throw WhiteboardError.duplicateItem(item.id)
        }
        let operation = WhiteboardOperation(
            sequence: nextSequence,
            timestamp: now,
            actor: actor,
            kind: .add,
            itemID: item.id,
            before: nil,
            after: item
        )
        let session = try applying(
            operation,
            undoStack: undoStack + [operation],
            redoStack: redoStack
        )
        return WhiteboardEdit(session: session, operation: operation)
    }

    public func moving(
        id: UUID,
        to frame: WhiteboardFrame,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit {
        guard let item = items.first(where: { $0.id == id }) else {
            throw WhiteboardError.notFound(id)
        }
        try validate(item)
        var updated = item
        updated.frame = frame
        updated.updatedAt = now
        try validate(updated)
        return try edit(
            .move,
            item: id,
            before: item,
            after: updated,
            actor: actor,
            now: now
        )
    }

    public func resizing(
        id: UUID,
        frame: WhiteboardFrame,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit {
        guard let item = items.first(where: { $0.id == id }) else {
            throw WhiteboardError.notFound(id)
        }
        try validate(item)
        var updated = item
        updated.frame = frame
        updated.updatedAt = now
        try validate(updated)
        return try edit(
            .resize,
            item: id,
            before: item,
            after: updated,
            actor: actor,
            now: now
        )
    }

    @discardableResult
    public func updatingText(
        id: UUID,
        text: String,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit {
        guard let item = items.first(where: { $0.id == id }) else {
            throw WhiteboardError.notFound(id)
        }
        try validate(item)
        var updated = item
        updated.text = text
        updated.updatedAt = now
        try validate(updated)
        return try edit(
            .updateText,
            item: id,
            before: item,
            after: updated,
            actor: actor,
            now: now
        )
    }

    @discardableResult
    public func deleting(
        id: UUID,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit {
        guard let item = items.first(where: { $0.id == id }) else {
            throw WhiteboardError.notFound(id)
        }
        guard !item.isDeleted else {
            throw WhiteboardError.alreadyDeleted(id)
        }
        var updated = item
        updated.isDeleted = true
        updated.updatedAt = now
        return try edit(
            .delete,
            item: id,
            before: item,
            after: updated,
            actor: actor,
            now: now
        )
    }

    @discardableResult
    public func restoring(
        id: UUID,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit {
        guard let item = items.first(where: { $0.id == id }) else {
            throw WhiteboardError.notFound(id)
        }
        guard item.isDeleted else {
            throw WhiteboardError.alreadyDeleted(id)
        }
        var updated = item
        updated.isDeleted = false
        updated.updatedAt = now
        return try edit(
            .restore,
            item: id,
            before: item,
            after: updated,
            actor: actor,
            now: now
        )
    }

    public func undoing(
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit? {
        guard let previous = undoStack.last else { return nil }
        let inverse = WhiteboardOperation(
            sequence: nextSequence,
            timestamp: now,
            actor: actor,
            kind: .undo,
            itemID: previous.itemID,
            before: previous.after,
            after: previous.before
        )
        let session = try applying(
            inverse,
            undoStack: Array(undoStack.dropLast()),
            redoStack: redoStack + [previous],
            clearRedo: false
        )
        return WhiteboardEdit(session: session, operation: inverse)
    }

    public func redoing(
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardEdit? {
        guard let previous = redoStack.last else { return nil }
        let replayed = WhiteboardOperation(
            id: UUID(),
            sequence: nextSequence,
            timestamp: now,
            actor: actor,
            kind: previous.kind,
            itemID: previous.itemID,
            before: previous.before,
            after: previous.after
        )
        let session = try applying(
            replayed,
            undoStack: undoStack + [replayed],
            redoStack: Array(redoStack.dropLast()),
            clearRedo: false
        )
        return WhiteboardEdit(session: session, operation: replayed)
    }

    private func edit(
        _ kind: WhiteboardOperationKind,
        item id: UUID,
        before: WhiteboardItem,
        after: WhiteboardItem,
        actor: WhiteboardActor,
        now: Date
    ) throws -> WhiteboardEdit {
        let operation = WhiteboardOperation(
            sequence: nextSequence,
            timestamp: now,
            actor: actor,
            kind: kind,
            itemID: id,
            before: before,
            after: after
        )
        let session = try applying(
            operation,
            undoStack: undoStack + [operation],
            redoStack: redoStack,
            clearRedo: true
        )
        return WhiteboardEdit(session: session, operation: operation)
    }

    private func applying(
        _ operation: WhiteboardOperation,
        undoStack: [WhiteboardOperation],
        redoStack: [WhiteboardOperation],
        clearRedo: Bool = true
    ) throws -> WhiteboardSession {
        guard operation.sequence == nextSequence else {
            throw WhiteboardError.staleSequence(expected: nextSequence, actual: operation.sequence)
        }
        var updatedItems = items
        if let after = operation.after {
            try validate(after)
            updatedItems.removeAll { $0.id == operation.itemID }
            updatedItems.append(after)
        } else {
            updatedItems.removeAll { $0.id == operation.itemID }
        }
        var updatedHistory = history
        updatedHistory.append(operation)
        return WhiteboardSession(
            spaceID: spaceID,
            title: title,
            items: updatedItems,
            history: updatedHistory,
            undoStack: undoStack,
            redoStack: clearRedo ? [] : redoStack,
            nextSequence: nextSequence + 1
        )
    }

    private func validate(_ item: WhiteboardItem) throws {
        guard item.frame.isValid else {
            throw WhiteboardError.invalidFrame
        }
        switch item.kind {
        case .text, .sticky:
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WhiteboardError.emptyText
            }
        case .shape:
            break
        }
    }
}

public actor WhiteboardStore {
    private let url: URL
    private var session: WhiteboardSession

    public init(url: URL, spaceID: UUID, title: String) throws {
        self.url = url
        self.session = try Self.load(url: url, spaceID: spaceID, title: title)
    }

    public func snapshot() -> WhiteboardSession {
        session
    }

    @discardableResult
    public func add(
        _ item: WhiteboardItem,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation {
        let edit = try session.adding(item, actor: actor, now: now)
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func move(
        id: UUID,
        to frame: WhiteboardFrame,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation {
        let edit = try session.moving(id: id, to: frame, actor: actor, now: now)
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func resize(
        id: UUID,
        frame: WhiteboardFrame,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation {
        let edit = try session.resizing(id: id, frame: frame, actor: actor, now: now)
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func updateText(
        id: UUID,
        text: String,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation {
        let edit = try session.updatingText(id: id, text: text, actor: actor, now: now)
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func delete(
        id: UUID,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation {
        let edit = try session.deleting(id: id, actor: actor, now: now)
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func restore(
        id: UUID,
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation {
        let edit = try session.restoring(id: id, actor: actor, now: now)
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func undo(
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation? {
        guard let edit = try session.undoing(actor: actor, now: now) else { return nil }
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    @discardableResult
    public func redo(
        actor: WhiteboardActor,
        now: Date = Date()
    ) throws -> WhiteboardOperation? {
        guard let edit = try session.redoing(actor: actor, now: now) else { return nil }
        try save(edit.session)
        session = edit.session
        return edit.operation
    }

    private func save(_ newSession: WhiteboardSession) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(newSession)
        try data.write(to: url, options: .atomic)
    }

    private static func load(url: URL, spaceID: UUID, title: String) throws -> WhiteboardSession {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .empty(spaceID: spaceID, title: title)
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WhiteboardSession.self, from: data)
    }
}