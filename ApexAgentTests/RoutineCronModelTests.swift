import Testing
import Foundation
@testable import ApexAgentCore

@Suite("RoutineCronModelTests")
struct RoutineCronModelTests {
    @Test func oneShotLocalScheduleRecoversClaimAndBindsDecisionsToRevision() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("local-ledger")
        let firstStore = ScheduledLocalNoteStore(directory: directory)
        let due = Date(timeIntervalSinceReferenceDate: 8_400)
        let initial = try #require(firstStore.schedule(at: due).first)
        #expect(initial.phase == .scheduled)
        #expect(initial.publishedNote == nil)
        #expect(try firstStore.prepareDue(now: due.addingTimeInterval(-1)).first?.phase == .scheduled)
        #expect(throws: ScheduledLocalNoteStore.StoreError.active) { try firstStore.schedule(at: due) }

        // Recreate the persisted intermediate state left if the app closes
        // after claiming but before writing its deterministic proposal.
        let ledger = directory.appendingPathComponent("scheduled-local-notes-v1.json")
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: ledger)) as? [String: Any])
        var entries = try #require(saved["entries"] as? [[String: Any]])
        entries[0]["phase"] = "claimed"
        entries[0]["claimedAt"] = due.timeIntervalSinceReferenceDate
        saved["entries"] = entries
        try JSONSerialization.data(withJSONObject: saved).write(to: ledger, options: .atomic)

        let restarted = ScheduledLocalNoteStore(directory: directory)
        let pending = try #require(restarted.prepareDue(now: due).first)
        #expect(pending.id == initial.id)
        #expect(pending.scheduleID == initial.scheduleID)
        #expect(pending.claimedAt == due && pending.phase == .pending)
        #expect(pending.publishedNote == nil)
        #expect(try restarted.prepareDue(now: due.addingTimeInterval(30)) == [pending])
        let oldRevision = try #require(pending.revision)

        let edited = try #require(restarted.edit(id: pending.id, revision: oldRevision, note: "Local verified edit").first)
        #expect(edited.revision != oldRevision)
        #expect(edited.phase == .pending && edited.publishedNote == nil)
        #expect(throws: ScheduledLocalNoteStore.StoreError.stale) {
            try restarted.approve(id: pending.id, revision: oldRevision)
        }
        let revised = try #require(edited.revision)
        let approved = try #require(restarted.approve(id: edited.id, revision: revised, now: due).first)
        #expect(approved.publishedNote == "Local verified edit")
        #expect(approved.decidedAt == due)
        #expect(throws: ScheduledLocalNoteStore.StoreError.stale) {
            try firstStore.approve(id: edited.id, revision: revised)
        }
        #expect(try firstStore.prepareDue(now: due) == [approved])

        _ = try restarted.schedule(at: due)
        let next = try #require(restarted.prepareDue(now: due).last)
        let rejectedRevision = try #require(next.revision)
        let rejected = try #require(restarted.reject(id: next.id, revision: rejectedRevision, now: due).last)
        #expect(rejected.phase == .skipped && rejected.note == nil && rejected.publishedNote == nil)
        #expect(rejected.skipReason == "Rejected by owner; nothing was published.")
        #expect(try firstStore.prepareDue(now: due).compactMap(\.publishedNote) == ["Local verified edit"])
    }

    @MainActor @Test func scheduledNoteTestModeNeverFallsBackToHomeLedger() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".apex-local-scheduled-notes")
        let production = ScheduledLocalNoteStore(directory: directory)
        let due = Date(timeIntervalSinceReferenceDate: 8_400)
        _ = try production.schedule(at: due)
        let ledger = directory.appendingPathComponent("scheduled-local-notes-v1.json")
        let before = try Data(contentsOf: ledger)
        for workspace in [nil, "relative", home.path] {
            var environment = ["APEX_TEST_MODE": "1"]
            environment["APEX_WORKSPACE"] = workspace
            let notes = ScheduledLocalNotes(environment: environment, home: home)
            await notes.tick()?.value
            await notes.schedule(at: due)?.value
            #expect(notes.entries.isEmpty)
            #expect(notes.errorMessage == ScheduledLocalNoteStore.StoreError.storage.localizedDescription)
            #expect(try Data(contentsOf: ledger) == before)
        }
    }

    @MainActor @Test func queuedLocalNoteDecisionsPublishInOrderInExplicitTestWorkspace() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let notes = ScheduledLocalNotes(environment: ["APEX_TEST_MODE": "1", "APEX_WORKSPACE": workspace.path],
                                        home: workspace.appendingPathComponent("not-the-workspace"))
        await notes.schedule(at: Date(timeIntervalSinceReferenceDate: 8_400))?.value
        let first = try #require(notes.pending)
        let edit = notes.edit(first, note: "Queued revision")
        let stale = notes.approve(first)
        await stale?.value
        #expect(notes.errorMessage == ScheduledLocalNoteStore.StoreError.stale.localizedDescription)
        let updated = try #require(notes.pending)
        #expect(updated.note == "Queued revision")
        await edit?.value
        await notes.approve(updated)?.value
        #expect(notes.history.compactMap(\.publishedNote) == ["Queued revision"])
        #expect(notes.errorMessage == nil)
    }

    @Test("Routine model initialization with .cron trigger and cronExpression")
    func testRoutineCronModel() {
        let routine = Routine(
            name: "Daily Sync",
            descriptionText: "Sync git repo daily",
            trigger: .cron,
            cronExpression: "0 12 * * *"
        )
        
        #expect(routine.trigger == .cron)
        #expect(routine.cronExpression == "0 12 * * *")
    }
    
    @Test("routine.effectiveScheduleDescription returns the cron description")
    func testEffectiveScheduleDescription() {
        let routine = Routine(
            name: "Nightly Build",
            descriptionText: "Run nightly build",
            trigger: .cron,
            cronExpression: "0 0 * * *"
        )
        
        #expect(routine.effectiveScheduleDescription.contains("0 0 * * *") || routine.effectiveScheduleDescription.contains("midnight") || routine.effectiveScheduleDescription.contains("Cron"))
    }
}
