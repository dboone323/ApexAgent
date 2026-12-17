import Foundation
import Testing
@testable import ApexAgentCore

@Suite("Gate Queue Worker Tests (Issue #138)")
struct GateQueueWorkerTests {

    private func createTempDirectory(prefix: String) throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    @Test("Strict serialization: two jobs submitted together execute in submission order without concurrency")
    func testSerializationOrder() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-test-project")
        let lockDir = try createTempDirectory(prefix: "apex-test-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: projectDir)
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)

        // Script for Job 1: outputs start marker, sleeps 0.2s, outputs end marker
        let job1Cmd = [
            "/bin/sh", "-c",
            "date +%s%N; sleep 0.2; date +%s%N"
        ]
        let job1 = GateJobSpec(
            jobName: "job1",
            targetProject: projectDir.path,
            gateCommand: job1Cmd,
            submittedAt: Date(timeIntervalSince1970: 1000)
        )
        try job1.submit()

        // Script for Job 2: outputs start marker, sleeps 0.2s, outputs end marker
        let job2Cmd = [
            "/bin/sh", "-c",
            "date +%s%N; sleep 0.2; date +%s%N"
        ]
        let job2 = GateJobSpec(
            jobName: "job2",
            targetProject: projectDir.path,
            gateCommand: job2Cmd,
            submittedAt: Date(timeIntervalSince1970: 2000) // Submitted after job1
        )
        try job2.submit()

        // Drain the queue
        let reports = try await worker.drainQueue(lockWaitTimeout: 10)
        #expect(reports.count == 2)
        #expect(reports[0].jobSpec.jobName == "job1")
        #expect(reports[1].jobSpec.jobName == "job2")

        // Read log outputs to verify non-concurrency and strict order
        let log1 = try String(contentsOf: reports[0].logFileURL, encoding: .utf8)
        let log2 = try String(contentsOf: reports[1].logFileURL, encoding: .utf8)

        let lines1 = log1.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        let lines2 = log2.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)

        #expect(lines1.count >= 2)
        #expect(lines2.count >= 2)

        if let end1 = Int64(lines1[1]), let start2 = Int64(lines2[0]) {
            // Proves Job 1 finished BEFORE Job 2 started (strict serialization, zero overlap)
            #expect(end1 <= start2)
        }
    }

    @Test("Wait behavior: a job submitted while a slot is held waits and executes upon release")
    func testWaitBehavior() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-wait-project")
        let lockDir = try createTempDirectory(prefix: "apex-wait-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: projectDir)
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)

        // Hold the lock in a background task for 0.4 seconds
        let holderLock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let holderTask = Task.detached {
            try await holderLock.acquire(owner: "synthetic-holder")
            try await Task.sleep(nanoseconds: 400_000_000) // 0.4s
            holderLock.release()
        }

        // Wait slightly so holder definitely creates the lock
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(lock.isLocked)

        let spec = GateJobSpec(
            jobName: "waited-job",
            targetProject: projectDir.path,
            gateCommand: ["/bin/echo", "waited-job-finished"]
        )
        try spec.submit()

        // Execute job with wait-instead-of-stop
        let report = try await worker.processNextPendingJob(lockWaitTimeout: 5.0)
        _ = try await holderTask.value

        #expect(report != nil)
        #expect(report?.exitCode == 0)
        #expect(report?.jobSpec.jobName == "waited-job")

        let logContent = try String(contentsOf: report!.logFileURL, encoding: .utf8)
        #expect(logContent.contains("waited-job-finished"))
    }

    @Test("Sentinel and report shape: passing and failing jobs produce valid logs, .done sentinels, and reports without blocking the queue")
    func testSentinelAndReportShape() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-shape-project")
        let lockDir = try createTempDirectory(prefix: "apex-shape-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: projectDir)
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)

        // 1. Passing Job
        let passCmd = [
            "/bin/sh", "-c",
            "echo '10 total / 10 passed / 0 failed / 0 skipped'; exit 0"
        ]
        let passSpec = GateJobSpec(
            jobName: "passing-gate",
            targetProject: projectDir.path,
            gateCommand: passCmd,
            submittedAt: Date(timeIntervalSince1970: 100)
        )
        try passSpec.submit()

        // 2. Failing Job
        let failCmd = [
            "/bin/sh", "-c",
            "echo 'error: test failed'; echo '10 total / 8 passed / 2 failed / 0 skipped'; exit 2"
        ]
        let failSpec = GateJobSpec(
            jobName: "failing-gate",
            targetProject: projectDir.path,
            gateCommand: failCmd,
            submittedAt: Date(timeIntervalSince1970: 200)
        )
        try failSpec.submit()

        // 3. Subsequent Passing Job (must not be blocked by failing job!)
        let nextCmd = [
            "/bin/sh", "-c",
            "echo '5 total / 5 passed / 0 failed / 0 skipped'; exit 0"
        ]
        let nextSpec = GateJobSpec(
            jobName: "subsequent-gate",
            targetProject: projectDir.path,
            gateCommand: nextCmd,
            submittedAt: Date(timeIntervalSince1970: 300)
        )
        try nextSpec.submit()

        let reports = try await worker.drainQueue(lockWaitTimeout: 10)
        #expect(reports.count == 3)

        // Check passing job
        let rep1 = reports[0]
        #expect(rep1.exitCode == 0)
        #expect(rep1.analysis.totals?.total == 10)
        #expect(rep1.analysis.totals?.passed == 10)
        #expect(rep1.analysis.totals?.failed == 0)

        let sentinel1 = try String(contentsOf: rep1.sentinelFileURL, encoding: .utf8)
        #expect(sentinel1.hasPrefix("0 "))
        #expect(sentinel1.contains("T") && sentinel1.contains("Z"))

        let rep1Markdown = try String(contentsOf: rep1.reportFileURL, encoding: .utf8)
        #expect(rep1Markdown.contains("Exit Code:** `0` (PASS)"))
        #expect(rep1Markdown.contains("Total Tests | 10"))

        // Check failing job
        let rep2 = reports[1]
        #expect(rep2.exitCode == 2)
        #expect(rep2.analysis.totals?.total == 10)
        #expect(rep2.analysis.totals?.passed == 8)
        #expect(rep2.analysis.totals?.failed == 2)

        let sentinel2 = try String(contentsOf: rep2.sentinelFileURL, encoding: .utf8)
        #expect(sentinel2.hasPrefix("2 "))

        let rep2Markdown = try String(contentsOf: rep2.reportFileURL, encoding: .utf8)
        #expect(rep2Markdown.contains("Exit Code:** `2` (FAIL)"))
        #expect(rep2Markdown.contains("NEW Alerts (Action Required)"))

        // Check subsequent job ran successfully (not blocked by failure)
        let rep3 = reports[2]
        #expect(rep3.exitCode == 0)
        #expect(rep3.analysis.totals?.total == 5)
        #expect(rep3.jobSpec.jobName == "subsequent-gate")
    }

    @Test("Sentinel exit-code propagation: ** TEST FAILED ** in log overrides masked exit 0")
    func testSentinelPropagatesTestFailedWhenExitMasked() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-masked-fail-project")
        let lockDir = try createTempDirectory(prefix: "apex-masked-fail-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: projectDir)
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)

        let maskedFailCmd = [
            "/bin/sh", "-c",
            "echo 'Failing tests:'; echo '\tChatProbeTests.mcpInitNotStalled()'; echo '** TEST FAILED **'; exit 0"
        ]
        let spec = GateJobSpec(
            jobName: "masked-fail",
            targetProject: projectDir.path,
            gateCommand: maskedFailCmd
        )
        try spec.submit()

        let report = try await worker.processNextPendingJob(lockWaitTimeout: 10)
        #expect(report != nil)
        #expect(report?.exitCode == 1)

        let sentinel = try String(contentsOf: report!.sentinelFileURL, encoding: .utf8)
        #expect(sentinel.hasPrefix("1 "))
    }

    @Test("Crash recovery: stale in-progress jobs are discovered, reported, and preserved without re-running")
    func testStaleInProgressRecovery() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-stale-project")
        let queueDir = GateJobSpec.queueDirectory(for: projectDir.path)
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: projectDir)
        }

        // Isolate from the machine-wide Mac gate lock: give this fixture a private lock directory.
        let lockDir = try createTempDirectory(prefix: "apex-stale-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        // Simulate a crashed worker leaving an in-progress file
        let staleFileURL = queueDir.appendingPathComponent("crashed-job.in-progress.json")
        let dummySpec = GateJobSpec(
            jobName: "crashed-job",
            targetProject: projectDir.path,
            gateCommand: ["/bin/echo", "crashed"]
        )
        try (try dummySpec.toJSONData()).write(to: staleFileURL)

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)
        let recoveries = await worker.recoverStaleInProgressJobs()

        // Fatal requirement before indexing: a wrong count must fail the test, not trap on [0].
        try #require(recoveries.count == 1)
        let recovery = try #require(recoveries.first)
        #expect(recovery.jobName == "crashed-job")
        #expect(FileManager.default.fileExists(atPath: recovery.recoveredFileURL.path))
        #expect(FileManager.default.fileExists(atPath: recovery.reportURL.path))
        #expect(!FileManager.default.fileExists(atPath: staleFileURL.path))

        // Ensure pending jobs count is zero (not silently re-queued)
        let pending = await worker.findPendingJobs()
        #expect(pending.isEmpty)
    }

    @Test("Baseline alert classification: known noise matches baseline-known while novel warnings and errors are surfaced as NEW")
    func testBaselineAlertClassification() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-baseline-project")
        let lockDir = try createTempDirectory(prefix: "apex-baseline-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: projectDir)
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        // Write baseline file
        let baselineContent = """
        # Gate Baseline
        1893 total / 1878 passed / 0 failed / 15 skipped

        ## Known Noise
        - redundant conformance of 'SpaceModel' to protocol 'Sendable'
        """
        let baselineURL = projectDir.appendingPathComponent("baseline.md")
        try baselineContent.write(to: baselineURL, atomically: true, encoding: .utf8)

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)

        // Gate command that outputs known noise warning, new warning, and an error
        let testCmd = [
            "/bin/sh", "-c",
            """
            echo "warning: redundant conformance of 'SpaceModel' to protocol 'Sendable'"
            echo "warning: unused variable 'unhandledToken'"
            echo "error: symbol not found in flat namespace"
            echo "1893 total / 1878 passed / 0 failed / 15 skipped"
            exit 0
            """
        ]

        let spec = GateJobSpec(
            jobName: "baseline-classification-test",
            targetProject: projectDir.path,
            gateCommand: testCmd,
            baselineFile: baselineURL.path
        )
        try spec.submit()

        let report = try await worker.processNextPendingJob(lockWaitTimeout: 10)
        #expect(report != nil)

        let analysis = report!.analysis
        #expect(analysis.totals?.total == 1893)
        #expect(analysis.totals?.passed == 1878)

        // Warnings count
        let warningCounts = analysis.countsByCategory[.warning]
        #expect(warningCounts?.total == 2)
        #expect(warningCounts?.baselineKnown == 1) // redundant conformance
        #expect(warningCounts?.newAlerts == 1)     // unhandledToken

        // Errors count
        let errorCounts = analysis.countsByCategory[.error]
        #expect(errorCounts?.total == 1)
        #expect(errorCounts?.baselineKnown == 0)
        #expect(errorCounts?.newAlerts == 1)       // symbol not found

        // Report markdown check
        let md = try String(contentsOf: report!.reportFileURL, encoding: .utf8)
        #expect(md.contains("warning: unused variable 'unhandledToken'"))
        #expect(md.contains("error: symbol not found in flat namespace"))
        #expect(md.contains("redundant conformance of 'SpaceModel'"))
    }

    @Test("Direct argv execution: preserves special characters without shell interpolation")
    func testDirectArgvExecutionNoShellInterpolation() async throws {
        let projectDir = try createTempDirectory(prefix: "apex-argv-project")
        let lockDir = try createTempDirectory(prefix: "apex-argv-lock").appendingPathComponent("gate.lock.d")
        defer {
            try? FileManager.default.removeItem(at: projectDir)
            try? FileManager.default.removeItem(at: lockDir.deletingLastPathComponent())
        }

        let lock = GateSlotLock(lockDirectoryURL: lockDir, staleTimeout: 3600, pollInterval: 0.05)
        let worker = GateQueueWorker(registeredProjects: [projectDir], lock: lock)

        let literalArg = "literal $VAR; echo 'injected'; && || \n\t tab"
        let spec = GateJobSpec(
            jobName: "argv-test",
            targetProject: projectDir.path,
            gateCommand: ["/bin/echo", literalArg]
        )
        try spec.submit()

        let report = try await worker.processNextPendingJob(lockWaitTimeout: 10)
        #expect(report != nil)

        let logContent = try String(contentsOf: report!.logFileURL, encoding: .utf8)
        #expect(logContent.contains(literalArg))
    }
}

extension GateQueueWorkerTests {
    @Test("New and baseline warnings each retain five examples in source order")
    func independentDiagnosticLimits() async throws {
        let project = try createTempDirectory(prefix: "diagnostics")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let known = (1...6).map { "warning: old noise \($0)" }
        let fresh = (1...6).map { "warning: new diagnostic \($0)" }
        for (index, lines) in [known + fresh, fresh + known].enumerated() {
            let baseline = index == 0 ? "## Known Noise\n- old noise" : "- noise: old noise"
            try baseline.write(to: project.appendingPathComponent("base.md"), atomically: true, encoding: .utf8)
            let spec = GateJobSpec(jobName: "diagnostics-\(index)", targetProject: project.path,
                                   gateCommand: ["/usr/bin/printf", "%s\\n"] + lines, baselineFile: "base.md")
            try spec.submit()
            let report = try #require(try await worker.processNextPendingJob(lockWaitTimeout: 2))
            let counts = try #require(report.analysis.countsByCategory[.warning])
            #expect(counts.total == 12)
            #expect(counts.baselineKnown == 6)
            #expect(counts.newAlerts == 6)
            let text = try String(contentsOf: report.reportFileURL, encoding: .utf8)
            for (offset, line) in lines.enumerated() {
                let suffix = line.contains("old noise") ? " (matched `old noise`)" : ""
                let example = "Line \(offset + 1)\(suffix): `\(line)`"
                #expect(text.contains(example) == (offset % 6 < 5))
            }
        }
    }

    @Test("Clean summaries do not suppress diagnostics on mixed lines")
    func mixedDiagnosticLines() {
        let baseline = GateBaseline.parse(text: "Noise: familiar\n- noise: known issue")
        let analysis = GateLogAnalyzer().analyze(log: """
        Passed: 7, Failed: 0, Skipped: 0
        0 warnings, 0 errors
        warning: 0 errors but obsolete API
        warning: familiar
        warning: known issue
        error: 10 failures
        Passed: 7, Failed: 2, Skipped: 0
        """, baseline: baseline)
        #expect(analysis.alerts.map(\.lineNumber) == [3, 4, 5, 6, 7])
        #expect(analysis.countsByCategory[.warning]?.baselineKnown == 2)
        #expect(analysis.countsByCategory[.warning]?.newAlerts == 1)
        #expect(analysis.countsByCategory[.error]?.newAlerts == 1)
        #expect(analysis.countsByCategory[.failed]?.newAlerts == 1)
    }

    @Test("Only an abandoned claim can be recovered, including while waiting for a slot")
    func activeClaim() async throws {
        let project = try createTempDirectory(prefix: "claim")
        defer { try? FileManager.default.removeItem(at: project) }
        let slot = project.appendingPathComponent("slot")
        let holder = GateSlotLock(lockDirectoryURL: slot)
        let observer = GateQueueWorker(registeredProjects: [project], lock: GateSlotLock(lockDirectoryURL: slot))
        let spec = GateJobSpec(jobName: "job with spaces", targetProject: project.path, gateCommand: ["/bin/date"])
        try spec.submit()
        var owner: GateQueueWorker? = GateQueueWorker(registeredProjects: [project], lock: GateSlotLock(lockDirectoryURL: slot))
        let pending = try #require(await owner?.findPendingJobs().first)
        let claim = try #require(await owner?.claim(pendingItem: pending))
        #expect(await observer.recoverStaleInProgressJobs().isEmpty)
        try await holder.acquire(owner: "other job with spaces", maxWaitTime: 1)
        #expect(holder.readCurrentOwner()?.owner == "other job with spaces")
        do {
            _ = try await owner?.executeJob(spec: pending.spec, inProgressURL: claim, lockWaitTimeout: 0)
            Issue.record("Occupied slot was acquired")
        } catch GateLockError.timedOut { }
        holder.release()
        #expect(await observer.recoverStaleInProgressJobs().isEmpty)
        #expect(FileManager.default.fileExists(atPath: claim.path))
        owner = nil
        let recovered = await observer.recoverStaleInProgressJobs()
        #expect(recovered.count == 1)
        #expect(await observer.recoverStaleInProgressJobs().isEmpty)
    }

    @Test("Unknown metadata waits and a dated expired owner remains detectable")
    func metadataAge() async throws {
        let project = try createTempDirectory(prefix: "age")
        defer { try? FileManager.default.removeItem(at: project) }
        let slot = project.appendingPathComponent("slot")
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
        let lock = GateSlotLock(lockDirectoryURL: slot)
        for content in [nil, "broken metadata"] as [String?] {
            try content?.write(to: lock.ownerFileURL, atomically: true, encoding: .utf8)
            #expect(lock.readCurrentOwner() == nil)
            do {
                try await lock.acquire(owner: "waiter", maxWaitTime: 0)
                Issue.record("Unknown owner was replaced")
            } catch GateLockError.timedOut { }
        }
        try "old job 2001-01-01T00:00:00Z\n".write(to: lock.ownerFileURL, atomically: true, encoding: .utf8)
        do {
            try await lock.acquire(owner: "waiter", maxWaitTime: 0)
            Issue.record("Stale lock was silently acquired")
        } catch GateLockError.staleLock(let name, _) {
            #expect(name == "old job")
        }
    }

    @Test("An occupied metadata path fails publication and preserves the worker claim")
    func failedMetadataWrite() async throws {
        let project = try createTempDirectory(prefix: "owner-write")
        defer { try? FileManager.default.removeItem(at: project) }
        let slot = project.appendingPathComponent("slot")
        let lock = GateSlotLock(lockDirectoryURL: slot)
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let other = GateQueueWorker(registeredProjects: [project], lock: GateSlotLock(lockDirectoryURL: slot))
        let spec = GateJobSpec(jobName: "metadata", targetProject: project.path, gateCommand: ["/usr/bin/touch", "ran"])
        try spec.submit()
        let pending = try #require(await worker.findPendingJobs().first)
        let claim = try #require(await worker.claim(pendingItem: pending))
        // Force the real owner write to encounter a nonempty directory.
        try FileManager.default.createDirectory(at: lock.ownerFileURL, withIntermediateDirectories: true)
        let marker = lock.ownerFileURL.appendingPathComponent("existing")
        try Data("preserve".utf8).write(to: marker)
        do {
            try lock.recordOwner("metadata")
            Issue.record("Owner write failure did not propagate")
        } catch GateLockError.cannotCreateLockDirectory(let description) {
            #expect(description.contains("Owner metadata"))
        }
        #expect(try Data(contentsOf: marker) == Data("preserve".utf8))
        do {
            _ = try await worker.executeJob(spec: pending.spec, inProgressURL: claim, lockWaitTimeout: 0)
            Issue.record("Unverified slot admitted execution")
        } catch GateLockError.timedOut { }
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("ran").path))
        try FileManager.default.removeItem(at: slot)
        #expect(await other.recoverStaleInProgressJobs().isEmpty)
        withExtendedLifetime(worker) {}
    }

    @Test("Same-name jobs keep separate evidence and a repeated ID cannot overwrite the log")
    func uniqueReceipts() async throws {
        let project = try createTempDirectory(prefix: "receipt")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let submitted = Date(timeIntervalSince1970: 1_700_000_000)
        for id in ["first", "second"] {
            let spec = GateJobSpec(id: id, jobName: "same name", targetProject: project.path,
                                   gateCommand: ["/bin/echo", id], submittedAt: submitted)
            try spec.submit()
        }
        let reports = try await worker.drainQueue(lockWaitTimeout: 2)
        try #require(reports.count == 2)
        for report in reports {
            let id = report.jobSpec.id
            for url in [report.logFileURL, report.sentinelFileURL, report.reportFileURL] {
                #expect(url.lastPathComponent.contains(id))
            }
            let log = try String(contentsOf: report.logFileURL, encoding: .utf8)
            #expect(log == id + "\n")
            let markdown = try String(contentsOf: report.reportFileURL, encoding: .utf8)
            #expect(markdown.contains("Job ID:** `\(id)`"))
        }
        let prior = reports[0]
        try GateJobSpec(id: prior.jobSpec.id, jobName: "different", targetProject: project.path,
                        gateCommand: ["/bin/echo", "replacement"]).submit()
        do {
            _ = try await worker.processNextPendingJob(lockWaitTimeout: 2)
            Issue.record("Duplicate job ID was accepted")
        } catch let error as GateEvidenceError {
            #expect(error.stage == "reserve")
            #expect(error.processExitCode == nil)
        }
        let original = try String(contentsOf: prior.logFileURL, encoding: .utf8)
        #expect(original == prior.jobSpec.id + "\n")
        #expect(!lock.isLocked)
    }

    @Test("Incomplete evidence keeps the claim and the actual process status")
    func evidenceFailures() async throws {
        let cases: [(String, String, Int32)] = [
            ("log", "printf '\\377'", 0),
            ("log", "echo lost; unlink gate-receipt.log", 0),
            ("log", "echo first; mv gate-receipt.log original; echo other > gate-receipt.log", 0),
            ("claim", "echo ok; cp ../other-spec job-receipt.in-progress.json", 0),
            ("report", "echo ok; echo preserved > gate-receipt-report.md", 0),
            ("sentinel", "echo failed; echo preserved > gate-receipt.log.done; exit 7", 7),
            ("completion", "echo ok; echo preserved > job-receipt.completed.json", 0)
        ]
        for (stage, script, status) in cases {
            let project = try createTempDirectory(prefix: "partial")
            defer { try? FileManager.default.removeItem(at: project) }
            let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
            let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
            let spec = GateJobSpec(id: "receipt", jobName: "job", targetProject: project.path,
                                   gateCommand: ["/bin/sh", "-ec", "cd runs/gate-queue; " + script])
            let queue = try spec.submit().deletingLastPathComponent()
            let other = GateJobSpec(jobName: "other", targetProject: project.path, gateCommand: ["/bin/date"])
            try other.toJSONData().write(to: queue.deletingLastPathComponent().appendingPathComponent("other-spec"))
            do {
                _ = try await worker.processNextPendingJob(lockWaitTimeout: 2)
                Issue.record("Accepted incomplete evidence at \(stage)")
            } catch let error as GateEvidenceError {
                #expect(error.jobID == spec.id)
                #expect(error.stage == stage)
                #expect(error.processExitCode == status)
            }
            #expect(!lock.isLocked)
            let claim = queue.appendingPathComponent("job-receipt.in-progress.json")
            #expect(FileManager.default.fileExists(atPath: claim.path))
            let completed = queue.appendingPathComponent("job-receipt.completed.json")
            if stage != "completion" {
                #expect(!FileManager.default.fileExists(atPath: completed.path))
            }
            if stage != "sentinel" {
                let sentinel = queue.appendingPathComponent("gate-receipt.log.done")
                #expect(!FileManager.default.fileExists(atPath: sentinel.path))
            }
            let occupied = ["report": "gate-receipt-report.md", "sentinel": "gate-receipt.log.done",
                            "completion": "job-receipt.completed.json"]
            if let name = occupied[stage] {
                let contents = try String(contentsOf: queue.appendingPathComponent(name), encoding: .utf8)
                #expect(contents == "preserved\n")
            }
        }
    }

    // MARK: - Affirmative abandonment classification (#340)

    private func deadPID() -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.01"]
        try! process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    private func installClaim(
        in project: URL,
        jobID: String,
        jobName: String,
        metadata: ClaimMetadata
    ) throws -> URL {
        let queueDir = GateJobSpec.queueDirectory(for: project.path)
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        let spec = GateJobSpec(
            id: jobID,
            jobName: jobName,
            targetProject: project.path,
            gateCommand: ["/bin/echo", "should-not-run"]
        )
        let inProgressURL = queueDir.appendingPathComponent("\(jobName)-\(jobID).in-progress.json")
        try spec.toJSONData().write(to: inProgressURL, options: .atomic)
        let metadataURL = inProgressURL.deletingPathExtension().appendingPathExtension("claim.json")
        try metadata.write(to: metadataURL)
        return inProgressURL
    }

    private func makeMetadata(
        pid: Int32,
        state: ClaimState,
        startedAt: Date,
        heartbeatAt: Date,
        jobID: String = "classified-job",
        jobName: String = "classified job"
    ) -> ClaimMetadata {
        ClaimMetadata(
            host: ProcessInfo.processInfo.hostName,
            pid: pid,
            state: state,
            jobID: jobID,
            jobName: jobName,
            startedAt: startedAt,
            heartbeatAt: heartbeatAt
        )
    }

    @Test("Dead owner PID is an affirmative abandonment and the claim is recovered, not re-run")
    func deadProcessClaimIsRecovered() async throws {
        let project = try createTempDirectory(prefix: "dead-owner")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let now = Date()
        let metadata = makeMetadata(
            pid: deadPID(),
            state: .running,
            startedAt: now.addingTimeInterval(-120),
            heartbeatAt: now
        )
        let claim = try installClaim(in: project, jobID: "dead-job", jobName: "dead job", metadata: metadata)

        let recovered = await worker.recoverStaleInProgressJobs()

        #expect(recovered.count == 1)
        #expect(recovered.first?.classification == .deadProcess)
        #expect(!FileManager.default.fileExists(atPath: claim.path))
        #expect(FileManager.default.fileExists(atPath: recovered.first?.recoveredFileURL.path ?? ""))

        // The recovered claim is preserved, never silently executed.
        let queueDir = GateJobSpec.queueDirectory(for: project.path)
        let leftovers = try FileManager.default.contentsOfDirectory(at: queueDir, includingPropertiesForKeys: nil)
        #expect(!leftovers.contains { $0.lastPathComponent == "gate-dead-job.log" })
        #expect(!leftovers.contains { $0.lastPathComponent == "gate-dead-job.log.done" })
        let report = try String(contentsOf: recovered.first!.reportURL, encoding: .utf8)
        #expect(report.contains("deadProcess"))
        #expect(report.contains("Owner PID"))
    }

    @Test("Stale heartbeat is an affirmative abandonment and the claim is recovered")
    func staleHeartbeatClaimIsRecovered() async throws {
        let project = try createTempDirectory(prefix: "stale-heartbeat")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let now = Date()
        let metadata = makeMetadata(
            pid: getpid(),
            state: .running,
            startedAt: now.addingTimeInterval(-60),
            heartbeatAt: now.addingTimeInterval(-600)
        )
        let claim = try installClaim(in: project, jobID: "heartbeat-job", jobName: "heartbeat job", metadata: metadata)

        let recovered = await worker.recoverStaleInProgressJobs()

        #expect(recovered.count == 1)
        #expect(recovered.first?.classification == .staleHeartbeat)
        #expect(!FileManager.default.fileExists(atPath: claim.path))
        #expect(FileManager.default.fileExists(atPath: recovered.first?.recoveredFileURL.path ?? ""))
    }

    @Test("Expired claim is an affirmative abandonment and the claim is recovered")
    func expiredClaimIsRecovered() async throws {
        let project = try createTempDirectory(prefix: "expired-claim")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(
            registeredProjects: [project],
            lock: lock,
            maxClaimLifetime: 120
        )
        let now = Date()
        let metadata = makeMetadata(
            pid: getpid(),
            state: .running,
            startedAt: now.addingTimeInterval(-1000),
            heartbeatAt: now
        )
        let claim = try installClaim(in: project, jobID: "expired-job", jobName: "expired job", metadata: metadata)

        let recovered = await worker.recoverStaleInProgressJobs()

        #expect(recovered.count == 1)
        #expect(recovered.first?.classification == .expiredClaim)
        #expect(!FileManager.default.fileExists(atPath: claim.path))
        #expect(FileManager.default.fileExists(atPath: recovered.first?.recoveredFileURL.path ?? ""))
    }

    @Test("Live owner with a fresh heartbeat is not recovered")
    func liveOwnerClaimIsNotRecovered() async throws {
        let project = try createTempDirectory(prefix: "live-owner")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let now = Date()
        let metadata = makeMetadata(
            pid: getpid(),
            state: .running,
            startedAt: now.addingTimeInterval(-10),
            heartbeatAt: now
        )
        let claim = try installClaim(in: project, jobID: "live-job", jobName: "live job", metadata: metadata)

        let recovered = await worker.recoverStaleInProgressJobs()

        #expect(recovered.isEmpty)
        #expect(FileManager.default.fileExists(atPath: claim.path))
        let metadataURL = claim.deletingPathExtension().appendingPathExtension("claim.json")
        #expect(ClaimMetadata.load(from: metadataURL) != nil)
    }

    @Test("A claim metadata write failure before execution preserves the claim and releases the slot")
    func claimMetadataWriteFailurePreservesClaim() async throws {
        let project = try createTempDirectory(prefix: "claim-meta-write")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let spec = GateJobSpec(
            id: "metafail",
            jobName: "meta fail",
            targetProject: project.path,
            gateCommand: ["/usr/bin/touch", project.appendingPathComponent("ran").path]
        )
        try spec.submit()
        let pending = try #require(await worker.findPendingJobs().first)
        let claim = try #require(await worker.claim(pendingItem: pending))
        let metadataURL = claim.deletingPathExtension().appendingPathExtension("claim.json")

        // Immutable: readable, but the running-state refresh cannot rewrite it.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: metadataURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: metadataURL.path)
        }

        do {
            _ = try await worker.executeJob(spec: spec, inProgressURL: claim, lockWaitTimeout: 5)
            Issue.record("Execution started without writable claim metadata")
        } catch let error as GateEvidenceError {
            #expect(error.stage == "claim-metadata")
        }

        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("ran").path))
        #expect(FileManager.default.fileExists(atPath: claim.path))
        #expect(!lock.isLocked)
    }

    @Test("A failed slot owner metadata write preserves the reservation and never transfers the slot")
    func failedOwnerMetadataWritePreservesReservation() async throws {
        let project = try createTempDirectory(prefix: "owner-preserve")
        defer { try? FileManager.default.removeItem(at: project) }
        let slot = project.appendingPathComponent("slot")
        let lock = GateSlotLock(lockDirectoryURL: slot)

        // The owner path is a directory, so the atomic owner write cannot complete.
        try FileManager.default.createDirectory(at: lock.ownerFileURL, withIntermediateDirectories: true)
        let marker = lock.ownerFileURL.appendingPathComponent("existing")
        try Data("preserve".utf8).write(to: marker)

        do {
            try lock.recordOwner("metadata")
            Issue.record("Owner write failure did not propagate")
        } catch GateLockError.cannotCreateLockDirectory(let detail) {
            #expect(detail.contains("Owner metadata"))
        }

        // The reservation must still be held: nobody may take the slot, and nothing dropped.
        #expect(lock.isLocked)
        do {
            try await lock.acquire(owner: "intruder", maxWaitTime: 0)
            Issue.record("Slot was transferred after a metadata write failure")
        } catch GateLockError.timedOut { }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "preserve")
    }

    // MARK: - Codex review fixes (#344 follow-up)

    @Test("Malformed claim metadata is ambiguous and is not recovered")
    func malformedClaimMetadataIsNotRecovered() async throws {
        let project = try createTempDirectory(prefix: "malformed-meta")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let now = Date()
        let metadata = makeMetadata(
            pid: getpid(),
            state: .running,
            startedAt: now.addingTimeInterval(-10),
            heartbeatAt: now
        )
        let claim = try installClaim(in: project, jobID: "malformed-job", jobName: "malformed job", metadata: metadata)
        let metadataURL = claim.deletingPathExtension().appendingPathExtension("claim.json")
        try Data("not json".utf8).write(to: metadataURL, options: .atomic)

        let recovered = await worker.recoverStaleInProgressJobs()

        #expect(recovered.isEmpty)
        #expect(FileManager.default.fileExists(atPath: claim.path))
        #expect(try String(contentsOf: metadataURL, encoding: .utf8) == "not json")
    }

    @Test("Failed metadata promotion retains the claim lease until the owner is gone")
    func failedMetadataPromotionRetainsClaimLease() async throws {
        let project = try createTempDirectory(prefix: "promotion-lease")
        defer { try? FileManager.default.removeItem(at: project) }
        let slot = project.appendingPathComponent("slot")
        let lock = GateSlotLock(lockDirectoryURL: slot)
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let other = GateQueueWorker(registeredProjects: [project], lock: GateSlotLock(lockDirectoryURL: slot))
        let spec = GateJobSpec(
            id: "promote",
            jobName: "promote job",
            targetProject: project.path,
            gateCommand: ["/usr/bin/touch", project.appendingPathComponent("ran").path]
        )
        try spec.submit()
        let pending = try #require(await worker.findPendingJobs().first)
        let claim = try #require(await worker.claim(pendingItem: pending))
        let metadataURL = claim.deletingPathExtension().appendingPathExtension("claim.json")

        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: metadataURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: metadataURL.path)
        }

        do {
            _ = try await worker.executeJob(spec: spec, inProgressURL: claim, lockWaitTimeout: 5)
            Issue.record("Execution started without writable claim metadata")
        } catch let error as GateEvidenceError {
            #expect(error.stage == "claim-metadata")
        }

        // The inode lease must still be held by this worker: recovery must not move it.
        #expect(await other.recoverStaleInProgressJobs().isEmpty)
        #expect(FileManager.default.fileExists(atPath: claim.path))
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("ran").path))

        // The retained lease is the only thing blocking recovery: the slot itself
        // was released, but this worker still owns the claim inode.
    }

    @Test("An existing sidecar is never deleted or overwritten by a claim attempt")
    func existingSidecarIsNotDeletedByClaim() async throws {
        let project = try createTempDirectory(prefix: "existing-sidecar")
        defer { try? FileManager.default.removeItem(at: project) }
        let lock = GateSlotLock(lockDirectoryURL: project.appendingPathComponent("slot"))
        let worker = GateQueueWorker(registeredProjects: [project], lock: lock)
        let spec = GateJobSpec(
            id: "sidecar",
            jobName: "sidecar job",
            targetProject: project.path,
            gateCommand: ["/bin/date"]
        )
        try spec.submit()
        let pending = try #require(await worker.findPendingJobs().first)
        let pendingURL = pending.fileURL
        // Mirror the in-progress/sidecar names claim() uses exactly.
        let inProgressURL = pendingURL.deletingPathExtension().appendingPathExtension("in-progress.json")
        let sidecar = inProgressURL.deletingPathExtension().appendingPathExtension("claim.json")
        try Data("preexisting evidence".utf8).write(to: sidecar, options: .atomic)

        let claimed = await worker.claim(pendingItem: pending)

        #expect(claimed == nil)
        #expect(FileManager.default.fileExists(atPath: pendingURL.path))
        #expect(try String(contentsOf: sidecar, encoding: .utf8) == "preexisting evidence")
    }
}
