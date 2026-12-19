import Testing
import Foundation
@testable import ApexAgentCore

@MainActor
struct ActionApprovalQueueTests {
    @Test func deduplicatesPendingRequests() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))

        let request = makeRequest(dedupeKey: "routine:occ-1")
        let first = try await queue.enqueue(request)
        let second = try await queue.enqueue(request)

        #expect(first.id == second.id)
        #expect(queue.pending.count == 1)
        #expect(queue.requests.count == 1)
    }

    @Test func persistsAndReloadsDecisions() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let firstQueue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        let request = try await firstQueue.enqueue(makeRequest(dedupeKey: "routine:occ-2"))
        #expect(firstQueue.pending.count == 1)

        let reloaded = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        #expect(reloaded.pending.count == 1)
        let approved = try await reloaded.approve(request.id)
        #expect(approved.status == .approved)
        #expect(approved.resolvedAt != nil)

        let afterReload = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        #expect(afterReload.pending.isEmpty)
        #expect(afterReload.requests.first?.status == .approved)
        #expect(afterReload.requests.first?.resolutionNote == "Approved")
    }

    @Test func rejectsAndRefusesSecondDecision() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        let request = try await queue.enqueue(makeRequest(dedupeKey: "routine:occ-3"))

        let rejected = try await queue.reject(request.id, note: "Do not send")
        #expect(rejected.status == .rejected)
        #expect(rejected.resolutionNote == "Do not send")

        var threw = false
        do {
            try await queue.approve(request.id)
        } catch let queueError as ApprovalQueueError {
            threw = true
            #expect(queueError == .alreadyResolved("Do not send"))
        } catch {
            threw = true
            #expect(String(describing: error).contains("already resolved"))
        }
        #expect(threw)
        #expect(queue.pending.isEmpty)
    }

    @Test func editSupersedesAndRequeuesRevision() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        let original = try await queue.enqueue(makeRequest(dedupeKey: "routine:occ-4"))

        let revised = try await queue.edit(original.id, note: "Send to #ops instead")

        #expect(revised.id != original.id)
        #expect(revised.revision == 2)
        #expect(revised.status == .pending)
        #expect(revised.rationale.contains("Edit: Send to #ops instead"))

        let originalAfter = try #require(queue.requests.first { $0.id == original.id })
        #expect(originalAfter.status == .edited)
        #expect(originalAfter.resolutionNote == "Superseded by revision 2")
        #expect(queue.pending.count == 1)
        #expect(queue.pending.first?.id == revised.id)

        let approved = try await queue.approve(revised.id)
        #expect(approved.status == .approved)
        #expect(queue.pending.isEmpty)
    }

    @Test func editOnFullQueueRetainsRevisionAndPersists() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))

        for index in 0..<200 {
            try await queue.enqueue(makeRequest(dedupeKey: "fill:\(index)"))
        }
        #expect(queue.requests.count == 200)
        let first = try #require(queue.requests.first)
        let revised = try await queue.edit(first.id, note: "Send to #ops instead")

        #expect(queue.requests.count == 200)
        #expect(queue.pending.contains { $0.id == revised.id && $0.status == .pending })

        let reloaded = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        #expect(reloaded.requests.contains { $0.id == revised.id && $0.status == .pending })
        #expect(reloaded.pending.contains { $0.id == revised.id })
    }

    @Test func rejectsNewRequestWhenOnlyPendingFillCapacity() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        for index in 0..<200 {
            try await queue.enqueue(makeRequest(dedupeKey: "full:\(index)"))
        }
        #expect(queue.requests.count == 200)
        #expect(queue.pending.count == 200)

        do {
            try await queue.enqueue(makeRequest(dedupeKey: "overflow:1"))
            Issue.record("Expected capacity rejection")
        } catch let error as ApprovalQueueError {
            #expect(error == .capacityExceeded)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(queue.requests.count == 200)
        #expect(queue.pending.count == 200)
    }

    @Test func failedPersistenceLeavesQueueUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let queue = try await ActionApprovalQueue(
            store: ActionApprovalQueueStore(url: blocker.appendingPathComponent("queue.json"))
        )

        do {
            try await queue.enqueue(makeRequest(dedupeKey: "rollback:1"))
            Issue.record("Expected persistence failure")
        } catch {
            // Expected: the parent path is a file, so the atomic write cannot run.
        }
        #expect(queue.requests.isEmpty)
        #expect(queue.pending.isEmpty)
    }

    @Test func validatesAmountsAndTouches() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))

        var missingCurrency = makeRequest(dedupeKey: "bad:currency")
        missingCurrency.amountMinor = 1_250
        missingCurrency.currency = nil
        await #expect(throws: ApprovalQueueError.invalidRequest("Currency is required when an amount is present.")) {
            try await queue.enqueue(missingCurrency)
        }

        var negativeAmount = makeRequest(dedupeKey: "bad:amount")
        negativeAmount.amountMinor = -1
        negativeAmount.currency = "USD"
        await #expect(throws: ApprovalQueueError.invalidRequest("Amount cannot be negative.")) {
            try await queue.enqueue(negativeAmount)
        }

        var noTouches = makeRequest(dedupeKey: "bad:touches")
        noTouches.touches = []
        await #expect(throws: ApprovalQueueError.invalidRequest("Approval must list what the action touches.")) {
            try await queue.enqueue(noTouches)
        }

        #expect(ActionApprovalPolicy.requiresExplicitApproval(makeRequest(dedupeKey: "risk:low", risk: .low)) == false)
        #expect(ActionApprovalPolicy.requiresExplicitApproval(makeRequest(dedupeKey: "risk:high", risk: .high)) == true)
        #expect(ActionApprovalPolicy.requiresExplicitApproval(
            makeRequest(dedupeKey: "amount:low", risk: .low, amountMinor: 100, currency: "USD")
        ) == true)
    }

    @Test func missingFileStartsEmpty() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        let queue = try await ActionApprovalQueue(store: ActionApprovalQueueStore(url: url))
        #expect(queue.requests.isEmpty)
        #expect(queue.pending.isEmpty)
    }

    @Test func keepsLatestDecisionAtCapacityAndAcrossReload() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("approvals-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ActionApprovalQueueStore(url: url)
        let initial = (0..<200).map { index -> ActionApprovalRequest in
            var request = makeRequest(dedupeKey: "old:\(index)")
            request.status = .approved
            request.resolvedAt = Date(timeIntervalSince1970: TimeInterval(index + 1))
            return request
        }
        try store.save(initial)
        let queue = try await ActionApprovalQueue(store: store)
        let pending = try await queue.enqueue(makeRequest(dedupeKey: "incoming"))
        let reloaded = try await ActionApprovalQueue(store: store)
        #expect(reloaded.requests.count == 200)
        #expect(!reloaded.requests.contains { $0.id == initial[0].id })
        #expect(reloaded.pending.map(\.id) == [pending.id])
        let retained = try await reloaded.enqueue(makeRequest(dedupeKey: "old:199"))
        #expect(retained.id == initial[199].id)
        #expect(retained.status == .approved)
    }

    @Test func formatsZeroTwoAndThreeDecimalCurrenciesExactly() {
        #expect(makeRequest(dedupeKey: "j", amountMinor: 10_000, currency: "JPY").amountText == "JPY 10000")
        #expect(makeRequest(dedupeKey: "u", amountMinor: 1_250, currency: "USD").amountText == "USD 12.50")
        #expect(makeRequest(dedupeKey: "k", amountMinor: 1_250, currency: "KWD").amountText == "KWD 1.250")
        #expect(ActionApprovalPolicy.validate(makeRequest(dedupeKey: "x", amountMinor: 1, currency: "XYZ")) != nil)
    }

    @Test func approvalErrorsExposeActionableMessages() {
        let saveError: any Error = ApprovalQueueError.saveFailed("disk unavailable")
        let decisionError: any Error = ApprovalQueueError.alreadyResolved("Rejected by reviewer")
        #expect(saveError.localizedDescription == "Could not save approval queue: disk unavailable")
        #expect(decisionError.localizedDescription == "Approval request is already resolved: Rejected by reviewer")
    }

    private func makeRequest(
        dedupeKey: String,
        title: String = "Send weekly report",
        risk: ApprovalRisk = .high,
        amountMinor: Int? = nil,
        currency: String? = nil
    ) -> ActionApprovalRequest {
        ActionApprovalRequest(
            dedupeKey: dedupeKey,
            source: "routine",
            title: title,
            rationale: "Why this action is needed",
            touches: ["Slack #team"],
            risk: risk,
            amountMinor: amountMinor,
            currency: currency
        )
    }
}