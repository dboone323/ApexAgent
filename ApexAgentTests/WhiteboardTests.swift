import XCTest
@testable import ApexAgentCore

private func frame(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> WhiteboardFrame {
    WhiteboardFrame(x: x, y: y, width: width, height: height)
}

private func textItem(
    id: UUID = UUID(),
    text: String = "hello",
    x: Double = 10,
    y: Double = 20,
    width: Double = 120,
    height: Double = 40
) -> WhiteboardItem {
    WhiteboardItem(kind: .text, text: text, frame: frame(x, y, width, height))
}

final class WhiteboardTests: XCTestCase {
    private var temporaryURL: URL!
    private var spaceID: UUID!

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryURL = directory.appendingPathComponent("board.json")
        spaceID = UUID()
    }

    override func tearDownWithError() throws {
        if let temporaryURL {
            try? FileManager.default.removeItem(at: temporaryURL.deletingLastPathComponent())
        }
    }

    func testAddMoveResizeDeleteRestoreIsAttributedAndUndoRedoWorks() throws {
        let user = WhiteboardActor(id: "user-1", name: "Daniel", kind: .user)
        let agent = WhiteboardActor(id: "agent-1", name: "Researcher", kind: .agent)
        var session = WhiteboardSession.empty(spaceID: spaceID, title: "Design")

        let added = try session.adding(textItem(), actor: user, now: Date(timeIntervalSince1970: 1_800_000_000))
        session = added.session
        XCTAssertEqual(added.operation.kind, .add)
        XCTAssertEqual(added.operation.actor.name, "Daniel")
        XCTAssertEqual(session.items.count, 1)
        XCTAssertEqual(session.visibleItems.count, 1)
        XCTAssertEqual(session.undoCount, 1)

        let moved = try session.moving(
            id: added.operation.itemID,
            to: frame(100, 200, 120, 40),
            actor: agent,
            now: Date(timeIntervalSince1970: 1_800_000_100)
        )
        session = moved.session
        XCTAssertEqual(moved.operation.kind, .move)
        XCTAssertEqual(moved.operation.actor.name, "Researcher")
        XCTAssertEqual(session.items.first?.frame.x, 100)
        XCTAssertEqual(session.undoCount, 2)

        let resized = try session.resizing(
            id: added.operation.itemID,
            frame: frame(100, 200, 240, 80),
            actor: user,
            now: Date(timeIntervalSince1970: 1_800_000_200)
        )
        session = resized.session
        XCTAssertEqual(resized.operation.kind, .resize)
        XCTAssertEqual(session.items.first?.frame.width, 240)
        XCTAssertEqual(session.undoCount, 3)

        let deleted = try session.deleting(
            id: added.operation.itemID,
            actor: agent,
            now: Date(timeIntervalSince1970: 1_800_000_300)
        )
        session = deleted.session
        XCTAssertEqual(deleted.operation.kind, .delete)
        XCTAssertEqual(session.visibleItems.count, 0)
        XCTAssertEqual(session.items.count, 1)
        XCTAssertTrue(session.items.first?.isDeleted ?? false)
        XCTAssertEqual(session.undoCount, 4)

        let undone = try XCTUnwrap(session.undoing(actor: agent, now: Date(timeIntervalSince1970: 1_800_000_400)))
        session = undone.session
        XCTAssertEqual(undone.operation.kind, .undo)
        XCTAssertEqual(undone.operation.actor.name, "Researcher")
        XCTAssertEqual(session.visibleItems.count, 1)
        XCTAssertEqual(session.items.first?.frame.x, 100)
        XCTAssertFalse(session.items.first?.isDeleted ?? true)
        XCTAssertEqual(session.redoCount, 1)
        XCTAssertEqual(session.undoCount, 3)

        let redone = try XCTUnwrap(session.redoing(actor: user, now: Date(timeIntervalSince1970: 1_800_000_500)))
        session = redone.session
        XCTAssertEqual(redone.operation.kind, .delete)
        XCTAssertEqual(session.visibleItems.count, 0)
        XCTAssertEqual(session.undoCount, 4)
        XCTAssertEqual(session.redoCount, 0)
        XCTAssertEqual(session.history.count, 6) 
    }

    func testDuplicateAddFailsAndNewEditClearsRedo() throws {
        let actor = WhiteboardActor(id: "user-1", name: "Daniel")
        var session = WhiteboardSession.empty(spaceID: spaceID, title: "Redo Safety")
        let item = textItem()
        let added = try session.adding(item, actor: actor, now: Date(timeIntervalSince1970: 1_800_000_000))
        session = added.session
        let originalHistory = session.history

        XCTAssertThrowsError(try session.adding(item, actor: actor)) { error in
            XCTAssertEqual(error as? WhiteboardError, .duplicateItem(item.id))
        }
        XCTAssertEqual(session.history, originalHistory)

        let undone = try XCTUnwrap(session.undoing(actor: actor, now: Date(timeIntervalSince1970: 1_800_000_100)))
        session = undone.session
        XCTAssertEqual(session.redoCount, 1)

        let fresh = textItem(id: UUID(), text: "new")
        let appended = try session.adding(fresh, actor: actor, now: Date(timeIntervalSince1970: 1_800_000_200))
        session = appended.session
        XCTAssertEqual(session.redoCount, 0)
        XCTAssertNil(try session.redoing(actor: actor))

        let moved = try session.moving(
            id: fresh.id,
            to: frame(30, 40, 50, 50),
            actor: actor,
            now: Date(timeIntervalSince1970: 1_800_000_300)
        )
        session = moved.session
        let undoneMove = try XCTUnwrap(session.undoing(actor: actor, now: Date(timeIntervalSince1970: 1_800_000_400)))
        session = undoneMove.session
        let redoID = try XCTUnwrap(session.redoStack.last?.id)
        let redone = try XCTUnwrap(session.redoing(actor: actor, now: Date(timeIntervalSince1970: 1_800_000_500)))
        XCTAssertEqual(redone.operation.id != redoID, true)
        XCTAssertEqual(redone.operation.kind, .move)
    }

    func testInvalidItemsAndMissingOperationsFailWithoutMutation() throws {
        let actor = WhiteboardActor(id: "user-1", name: "Daniel")
        var session = WhiteboardSession.empty(spaceID: spaceID, title: "Validation")
        let originalHistory = session.history

        let emptyText = WhiteboardItem(kind: .text, text: "   ", frame: frame(0, 0, 10, 10))
        XCTAssertThrowsError(try session.adding(emptyText, actor: actor)) { error in
            XCTAssertEqual(error as? WhiteboardError, .emptyText)
        }
        let zeroFrame = WhiteboardItem(kind: .shape, text: "", frame: frame(0, 0, 0, 10))
        XCTAssertThrowsError(try session.adding(zeroFrame, actor: actor)) { error in
            XCTAssertEqual(error as? WhiteboardError, .invalidFrame)
        }
        XCTAssertEqual(session.history, originalHistory)
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertThrowsError(try session.moving(id: UUID(), to: frame(0, 0, 10, 10), actor: actor)) { error in
            guard case WhiteboardError.notFound = error else {
                return XCTFail("Expected notFound, got \(error)")
            }
        }
    }

    func testStorePersistsHistoryUndoStackAndReloads() async throws {
        let user = WhiteboardActor(id: "user-1", name: "Daniel")
        let store = try WhiteboardStore(url: temporaryURL, spaceID: spaceID, title: "Persisted")
        let added = try await store.add(textItem(), actor: user, now: Date(timeIntervalSince1970: 1_800_000_000))
        try await store.move(
            id: added.itemID,
            to: frame(50, 60, 140, 50),
            actor: user,
            now: Date(timeIntervalSince1970: 1_800_000_100)
        )

        let reloaded = try WhiteboardStore(url: temporaryURL, spaceID: spaceID, title: "Persisted")
        let snapshot = await reloaded.snapshot()
        XCTAssertEqual(snapshot.history.count, 2)
        XCTAssertEqual(snapshot.undoCount, 2)
        XCTAssertEqual(snapshot.items.first?.frame.x, 50)

        let undoneOperation = try await reloaded.undo(actor: user, now: Date(timeIntervalSince1970: 1_800_000_200))
        let undone = try XCTUnwrap(undoneOperation)
        XCTAssertEqual(undone.kind, .undo)
        let afterUndo = await reloaded.snapshot()
        XCTAssertEqual(afterUndo.items.first?.frame.x, 10)
        XCTAssertEqual(afterUndo.undoCount, 1)

        let redoOperation = try await reloaded.redo(actor: user, now: Date(timeIntervalSince1970: 1_800_000_300))
        let redone = try XCTUnwrap(redoOperation)
        XCTAssertEqual(redone.kind, .move)
        let afterRedo = await reloaded.snapshot()
        XCTAssertEqual(afterRedo.items.first?.frame.x, 50)
        XCTAssertEqual(added.itemID, snapshot.items.first?.id)
    }

    func testStoreCorruptFileFailsClosed() throws {
        try Data("not a whiteboard".utf8).write(to: temporaryURL)
        XCTAssertThrowsError(try WhiteboardStore(url: temporaryURL, spaceID: spaceID, title: "Corrupt"))
    }

    func testStoreSaveFailureLeavesSnapshotUnchanged() async throws {
        let blocker = temporaryURL.deletingLastPathComponent().appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let store = try WhiteboardStore(url: blocker.appendingPathComponent("board.json"), spaceID: spaceID, title: "Rollback")

        do {
            try await store.add(textItem(), actor: WhiteboardActor(id: "user-1", name: "Daniel"))
            XCTFail("Expected save failure")
        } catch {
            // Expected: the parent path is a file, so the atomic write cannot run.
        }
        let snapshot = await store.snapshot()
        XCTAssertTrue(snapshot.items.isEmpty)
        XCTAssertTrue(snapshot.history.isEmpty)
    }
}