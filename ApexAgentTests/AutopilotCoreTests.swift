import XCTest
@testable import ApexAgentCore

private actor RecordingRunner: AutopilotAgentRunner {
    private var titles: [String] = []
    private let failedTitles: Set<String>

    init(failedTitles: Set<String> = []) {
        self.failedTitles = failedTitles
    }

    func run(
        _ item: AutopilotWorkItem,
        using session: AutopilotAgentSession
    ) async throws -> String {
        titles.append(item.title)
        if failedTitles.contains(item.title) {
            throw AutopilotError.runnerFailed("boom")
        }
        return "output:\(item.title)"
    }

    func recordedTitles() async -> [String] {
        titles
    }
}

private actor GatedRunner: AutopilotAgentRunner {
    private let gatedTitles: Set<String>
    private let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let releaseStream: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation
    private var titles: [String] = []

    init(gatedTitles: Set<String>) {
        self.gatedTitles = gatedTitles
        (entered, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        (releaseStream, releaseContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    func run(
        _ item: AutopilotWorkItem,
        using session: AutopilotAgentSession
    ) async throws -> String {
        titles.append(item.title)

        if gatedTitles.contains(item.title) {
            enteredContinuation.yield()
            for await _ in releaseStream { break }
        }
        return "released:\(item.title)"
    }

    func waitEntered() async {
        for await _ in entered { return }
    }

    func release() {
        releaseContinuation.yield()
    }

    func recordedTitles() async -> [String] {
        titles
    }
}

final class AutopilotCoreTests: XCTestCase {
    private func makeSession(
        spaceID: UUID = UUID(),
        participantID: UUID = UUID(),
        allowedTools: Set<String> = ["read_file", "file_search"],
        deniedTools: Set<String> = [],
        allowDestructiveTools: Bool = false
    ) throws -> AutopilotAgentSession {
        try AutopilotAgentSession.make(
            spaceID: spaceID,
            participantID: participantID,
            displayName: "Autopilot",
            memoryNamespace: "spaces/\(spaceID.uuidString)",
            allowedTools: allowedTools,
            deniedTools: deniedTools,
            allowDestructiveTools: allowDestructiveTools
        )
    }

    func testToolPolicyIsDefaultDenyAndDestructiveRequiresOptIn() {
        let readOnly = AutopilotToolPolicy(allowedTools: ["read_file", "file_search"])
        XCTAssertTrue(readOnly.permits("read_file"))
        XCTAssertTrue(readOnly.permits("file_search"))
        XCTAssertFalse(readOnly.permits("write_file"))
        XCTAssertFalse(readOnly.permits("run_shell_command"))
        XCTAssertFalse(readOnly.permits("unknown_tool"))

        let destructive = AutopilotToolPolicy(
            allowedTools: ["read_file", "run_shell_command"],
            allowDestructiveTools: true
        )
        XCTAssertTrue(destructive.permits("run_shell_command"))

        let highRisk = AutopilotToolPolicy(
            allowedTools: [
                "read_file", "patch_file", "run_applescript", "computer_use",
                "control_app", "dispatch_swarm"
            ]
        )
        for tool in ["patch_file", "run_applescript", "computer_use", "control_app", "dispatch_swarm"] {
            XCTAssertFalse(highRisk.permits(tool), "\(tool) should require destructive opt-in")
        }
        let highRiskAllowed = AutopilotToolPolicy(
            allowedTools: [
                "read_file", "patch_file", "run_applescript", "computer_use",
                "control_app", "dispatch_swarm"
            ],
            allowDestructiveTools: true
        )
        XCTAssertTrue(highRiskAllowed.permits("patch_file"))
        XCTAssertTrue(highRiskAllowed.permits("dispatch_swarm"))

        let denied = AutopilotToolPolicy(
            allowedTools: ["read_file", "write_file"],
            deniedTools: ["write_file"]
        )
        XCTAssertFalse(denied.permits("write_file"))
    }

    func testSessionCarriesSpaceIdentityAndMemoryNamespace() throws {
        let spaceID = UUID()
        let participantID = UUID()
        let session = try makeSession(spaceID: spaceID, participantID: participantID)
        XCTAssertEqual(session.spaceID, spaceID)
        XCTAssertEqual(session.participantID, participantID)
        XCTAssertEqual(session.memoryNamespace, "spaces/\(spaceID.uuidString)")
        XCTAssertTrue(session.authorizes("read_file"))
        XCTAssertFalse(session.authorizes("write_file"))
    }

    func testRejectsEmptyIdentityAndWorkItem() async throws {
        let spaceID = UUID()
        do {
            _ = try AutopilotAgentSession.make(
                spaceID: spaceID,
                participantID: UUID(),
                displayName: "   ",
                memoryNamespace: "spaces/\(spaceID.uuidString)",
                allowedTools: []
            )
            XCTFail("Expected empty identity rejection")
        } catch let error as AutopilotError {
            XCTAssertEqual(error, .emptyIdentity)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try AutopilotAgentSession.make(
                spaceID: spaceID,
                participantID: UUID(),
                displayName: "Autopilot",
                memoryNamespace: "   ",
                allowedTools: []
            )
            XCTFail("Expected empty memory namespace rejection")
        } catch let error as AutopilotError {
            XCTAssertEqual(error, .emptyIdentity)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let queue = AutopilotQueue(spaceID: spaceID)
        do {
            try await queue.enqueue(AutopilotWorkItem(title: "   ", prompt: "prompt"))
            XCTFail("Expected empty work item rejection")
        } catch let error as AutopilotError {
            XCTAssertEqual(error, .emptyWorkItem)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testQueueDispatchesHighestPriorityFirst() async throws {
        let spaceID = UUID()
        let queue = AutopilotQueue(spaceID: spaceID)
        let session = try makeSession(spaceID: spaceID)
        let runner = RecordingRunner()

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        try await queue.enqueue(AutopilotWorkItem(
            title: "Low", prompt: "low", priority: 1, createdAt: base
        ))
        try await queue.enqueue(AutopilotWorkItem(
            title: "High", prompt: "high", priority: 5, createdAt: base.addingTimeInterval(-100)
        ))
        try await queue.enqueue(AutopilotWorkItem(
            title: "Medium", prompt: "medium", priority: 3, createdAt: base.addingTimeInterval(-50)
        ))

        let summary = try await queue.run(using: runner, session: session)
        XCTAssertEqual(summary.outcome, .completed)
        XCTAssertEqual(summary.processed, 3)
        XCTAssertEqual(summary.pending, 0)
        XCTAssertEqual(summary.completed, 3)
        let recorded = await runner.recordedTitles()
        XCTAssertEqual(recorded, ["High", "Medium", "Low"])
    }

    func testQueuePauseAndResumeStopBetweenDispatchs() async throws {
        let spaceID = UUID()
        let queue = AutopilotQueue(spaceID: spaceID)
        let session = try makeSession(spaceID: spaceID)
        let runner = RecordingRunner()

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let first = AutopilotWorkItem(title: "First", prompt: "first", priority: 2, createdAt: base)
        let second = AutopilotWorkItem(title: "Second", prompt: "second", priority: 1, createdAt: base.addingTimeInterval(1))
        try await queue.enqueue(first)
        try await queue.enqueue(second)

        let bounded = try await queue.run(using: runner, session: session, maxItems: 1)
        XCTAssertEqual(bounded.outcome, .limitReached)
        XCTAssertEqual(bounded.processed, 1)
        XCTAssertEqual(bounded.pending, 1)

        await queue.pause()
        let paused = try await queue.run(using: runner, session: session)
        XCTAssertEqual(paused.outcome, .paused)
        XCTAssertEqual(paused.processed, 0)
        XCTAssertEqual(paused.pending, 1)

        let pausedSnapshot = await queue.snapshot()
        XCTAssertEqual(pausedSnapshot.paused, true)
        XCTAssertNil(pausedSnapshot.running)
        XCTAssertEqual(pausedSnapshot.completed, [first.id])
        XCTAssertEqual(pausedSnapshot.pending, [second.id])

        await queue.resume()
        let resumed = try await queue.run(using: runner, session: session)
        XCTAssertEqual(resumed.outcome, .completed)
        XCTAssertEqual(resumed.processed, 1)
        let resumedSnapshot = await queue.snapshot()
        XCTAssertEqual(resumedSnapshot.completed, [first.id, second.id])
        XCTAssertNil(resumedSnapshot.running)
        let recorded = await runner.recordedTitles()
        XCTAssertEqual(recorded, ["First", "Second"])
    }

    func testQueueFailsWithoutBlindRetryAndStopsDispatch() async throws {
        let spaceID = UUID()
        let queue = AutopilotQueue(spaceID: spaceID)
        let session = try makeSession(spaceID: spaceID)
        let runner = RecordingRunner(failedTitles: ["Bad"])

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let good = AutopilotWorkItem(title: "Good", prompt: "good", priority: 2, createdAt: base)
        let bad = AutopilotWorkItem(title: "Bad", prompt: "bad", priority: 1, createdAt: base.addingTimeInterval(1))
        try await queue.enqueue(good)
        try await queue.enqueue(bad)

        let summary = try await queue.run(using: runner, session: session)
        XCTAssertEqual(summary.outcome, .failed)
        XCTAssertEqual(summary.processed, 1)
        XCTAssertEqual(summary.pending, 0)
        XCTAssertEqual(summary.failed, 1)

        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot.failed, [bad.id])
        XCTAssertNil(snapshot.running)
        XCTAssertTrue(snapshot.pending.isEmpty)

        let again = try await queue.run(using: runner, session: session)
        XCTAssertEqual(again.outcome, .idle)
        XCTAssertEqual(again.processed, 0)
        let recorded = await runner.recordedTitles()
        XCTAssertEqual(recorded, ["Good", "Bad"])
    }

    func testQueueRejectsSessionFromAnotherSpace() async throws {
        let queueSpace = UUID()
        let otherSpace = UUID()
        let queue = AutopilotQueue(spaceID: queueSpace)
        let session = try makeSession(spaceID: otherSpace)
        let runner = RecordingRunner()
        try await queue.enqueue(AutopilotWorkItem(title: "Cross-space", prompt: "no"))

        do {
            _ = try await queue.run(using: runner, session: session)
            XCTFail("Expected cross-space session rejection")
        } catch let error as AutopilotError {
            XCTAssertEqual(
                error,
                .spaceMismatch(spaceID: queueSpace, sessionSpaceID: otherSpace)
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let recorded = await runner.recordedTitles()
        XCTAssertEqual(recorded, [])
    }

    func testOverlappingRunIsRejectedWhileRunnerActive() async throws {
        let spaceID = UUID()
        let queue = AutopilotQueue(spaceID: spaceID)
        let session = try makeSession(spaceID: spaceID)
        let runner = GatedRunner(gatedTitles: ["First"])

        let first = AutopilotWorkItem(title: "First", prompt: "first", priority: 2)
        let second = AutopilotWorkItem(title: "Second", prompt: "second", priority: 1)
        try await queue.enqueue(first)
        try await queue.enqueue(second)

        let runTask = Task {
            try await queue.run(using: runner, session: session, maxItems: 1)
        }
        await runner.waitEntered()

        let busy = try await queue.run(using: runner, session: session, maxItems: 1)
        XCTAssertEqual(busy.outcome, .busy)
        XCTAssertEqual(busy.processed, 0)
        XCTAssertEqual(busy.pending, 1)

        let busySnapshot = await queue.snapshot()
        XCTAssertEqual(busySnapshot.running, first.id)
        XCTAssertEqual(busySnapshot.pending, [second.id])
        XCTAssertEqual(busySnapshot.completed, [])

        await runner.release()
        let completed = try await runTask.value
        XCTAssertEqual(completed.outcome, .limitReached)
        XCTAssertEqual(completed.processed, 1)
        XCTAssertEqual(completed.pending, 1)

        let finalSnapshot = await queue.snapshot()
        XCTAssertEqual(finalSnapshot.running, nil)
        XCTAssertEqual(finalSnapshot.pending, [second.id])
        XCTAssertEqual(finalSnapshot.completed, [first.id])

        let recorded = await runner.recordedTitles()
        XCTAssertEqual(recorded, ["First"])

        let next = try await queue.run(using: runner, session: session, maxItems: 1)
        XCTAssertEqual(next.outcome, .completed)
        XCTAssertEqual(next.processed, 1)
        let nextSnapshot = await queue.snapshot()
        XCTAssertEqual(nextSnapshot.pending, [])
        XCTAssertEqual(nextSnapshot.completed, [first.id, second.id])
        let finalRecorded = await runner.recordedTitles()
        XCTAssertEqual(finalRecorded, ["First", "Second"])
    }

    func testQueueRejectsDuplicateWorkItemIDs() async throws {
        let spaceID = UUID()
        let queue = AutopilotQueue(spaceID: spaceID)
        let session = try makeSession(spaceID: spaceID)
        let runner = RecordingRunner()

        let first = AutopilotWorkItem(title: "First", prompt: "first")
        try await queue.enqueue(first)

        let duplicatePending = AutopilotWorkItem(
            id: first.id,
            title: "Duplicate",
            prompt: "duplicate"
        )
        do {
            try await queue.enqueue(duplicatePending)
            XCTFail("Expected duplicate pending rejection")
        } catch let error as AutopilotError {
            XCTAssertEqual(error, .duplicateWorkItem(first.id))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let pendingSnapshot = await queue.snapshot()
        XCTAssertEqual(pendingSnapshot.pending, [first.id])

        let summary = try await queue.run(using: runner, session: session, maxItems: 1)
        XCTAssertEqual(summary.outcome, .completed)
        XCTAssertEqual(summary.processed, 1)

        let duplicateCompleted = AutopilotWorkItem(
            id: first.id,
            title: "Completed Duplicate",
            prompt: "duplicate"
        )
        do {
            try await queue.enqueue(duplicateCompleted)
            XCTFail("Expected duplicate completed rejection")
        } catch let error as AutopilotError {
            XCTAssertEqual(error, .duplicateWorkItem(first.id))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let finalSnapshot = await queue.snapshot()
        XCTAssertEqual(finalSnapshot.completed, [first.id])
        XCTAssertEqual(finalSnapshot.pending, [])
    }

    func testEmptyQueueReturnsIdleWithoutDispatch() async throws {
        let spaceID = UUID()
        let queue = AutopilotQueue(spaceID: spaceID)
        let session = try makeSession(spaceID: spaceID)
        let runner = RecordingRunner()

        let summary = try await queue.run(using: runner, session: session)
        XCTAssertEqual(summary.outcome, .idle)
        XCTAssertEqual(summary.processed, 0)
        XCTAssertEqual(summary.pending, 0)
        let recorded = await runner.recordedTitles()
        XCTAssertEqual(recorded, [])
    }
}