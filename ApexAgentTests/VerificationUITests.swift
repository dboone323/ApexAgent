import XCTest
import Foundation
import AppKit
@testable import ApexAgentCore

final class VerificationUITests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        RunTraceManager.shared.reset()
    }

    override func tearDown() async throws {
        RunTraceManager.shared.reset()
        try await super.tearDown()
    }

    @MainActor
    func testLocalCSVPreviewReadsRealFileAndRendersWithoutWritingIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("local.csv")
        let contents = Data(("\u{FEFF}" + [
            "Name,Value,Extra",
            "\"A, B\",=1+2,",
            "\"line 1\nline 2\",\"She said \"\"hi\"\"\"",
            ""
        ].joined(separator: "\r\n")).utf8)
        try contents.write(to: file)
        let preview = try await LocalCSVPreview.loadOffMain(from: file)
        XCTAssertEqual(preview.fileName, "local.csv")
        XCTAssertEqual(preview.columns, 3)
        XCTAssertEqual(preview.rows, [
            ["Name", "Value", "Extra"], ["A, B", "=1+2", ""], ["line 1\nline 2", "She said \"hi\""]
        ])
        let handle = ViewHost.hostWithHandle(LocalCSVPreviewSheet(preview: preview))
        defer { handle.window.close() }
        XCTAssertTrue(handle.hosting.window === handle.window)
        XCTAssertGreaterThanOrEqual(handle.hosting.fittingSize.width, 640)
        XCTAssertEqual(try Data(contentsOf: file), contents)
    }

    func testLocalCSVPreviewRejectsInvalidInputsAndLimitsWithoutTruncation() async throws {
        let cases: [(Data, LocalCSVPreview.PreviewError)] = [
            (Data(), .empty),
            (Data([255]), .encoding),
            (Data("\"unclosed".utf8), .malformed),
            (Data("\"a\" after the closing quote".utf8), .malformed),
            (Data(repeating: 97, count: LocalCSVPreview.byteLimit + 1), .limits),
            (Data(repeating: 97, count: LocalCSVPreview.cellLimit + 1), .limits),
            (Data(String(repeating: "x,", count: LocalCSVPreview.columnLimit).utf8), .limits),
            (Data(String(repeating: "row\n", count: LocalCSVPreview.rowLimit + 1).utf8), .limits)
        ]
        for (data, expected) in cases {
            XCTAssertThrowsError(try LocalCSVPreview.parse(data)) {
                XCTAssertEqual($0 as? LocalCSVPreview.PreviewError, expected)
            }
        }
        let remote = try XCTUnwrap(URL(string: "https://example.com/table.csv"))
        do {
            _ = try await LocalCSVPreview.loadOffMain(from: remote)
            XCTFail("Expected the local-only reader to reject a network URL.")
        } catch {
            XCTAssertEqual(error as? LocalCSVPreview.PreviewError, .unsupportedFile)
        }
    }

    func testLocalMeetingNotesExtractExplicitActionItemsInOrder() throws {
        let notes = """
        The team discussed release readiness.
        - Action: Jamie will write the release notes.
        Ignore narrative references to a TODO: they are not commitments.
        * TODO: Check color contrast.
        • Action item: Confirm the local test receipt.
        Action:
        """
        XCTAssertEqual(try LocalMeetingNotes.actionItems(in: notes), [
            "Jamie will write the release notes.",
            "Check color contrast.",
            "Confirm the local test receipt."
        ])
        XCTAssertTrue(try LocalMeetingNotes.actionItems(in: "No commitments were made.").isEmpty)
    }

    func testLocalMeetingNotesRejectsOverLimitInputRatherThanReturningPartialItems() throws {
        XCTAssertThrowsError(try LocalMeetingNotes.actionItems(in: String(repeating: "é", count: 32_769))) {
            XCTAssertEqual($0 as? LocalMeetingNotes.ParseError, .tooLong)
        }
        let oversizedList = String(repeating: "Action: Check the result.\n", count: 101)
        XCTAssertThrowsError(try LocalMeetingNotes.actionItems(in: oversizedList)) {
            XCTAssertEqual($0 as? LocalMeetingNotes.ParseError, .tooManyItems)
        }
    }

    @MainActor
    func testLocalMeetingNotesImportsReadOnlyTranscriptWithBOMAndPreviewsActions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.TXT")
        let transcript = "Release discussion.\r\n- Action: Review café signage.\r\nTODO: Confirm the date.\r\n"
        let bytes = Data(("\u{FEFF}" + transcript).utf8)
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        let imported = try await LocalMeetingNotes.importTranscript(from: file)
        XCTAssertEqual(imported, transcript)
        XCTAssertEqual(try LocalMeetingNotes.actionItems(in: imported), ["Review café signage.", "Confirm the date."])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["notes.TXT"])

        let handle = ViewHost.hostWithHandle(LocalMeetingNotesView())
        defer { handle.window.close() }
        XCTAssertTrue(handle.hosting.window === handle.window)
        XCTAssertGreaterThanOrEqual(handle.hosting.fittingSize.width, 540)
    }

    func testLocalMeetingNotesRejectsInvalidAndOversizedTranscriptFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        let limit = LocalMeetingNotes.maximumBytes
        let accepted = String(repeating: "é", count: limit / 2)
        try Data(accepted.utf8).write(to: file)
        let imported = try await LocalMeetingNotes.importTranscript(from: file)
        XCTAssertEqual(imported, accepted)
        let cases: [(Data, LocalMeetingNotes.ImportError)] = [
            (Data(String(repeating: "é", count: limit / 2 + 1).utf8), .tooLong),
            (Data([255]), .encoding),
            (Data([65, 0, 66]), .encoding),
            (Data("\u{FEFF} \n".utf8), .empty)
        ]
        for (bytes, expected) in cases {
            try bytes.write(to: file)
            do {
                _ = try await LocalMeetingNotes.importTranscript(from: file)
                XCTFail("Expected \(expected).")
            } catch {
                XCTAssertEqual(error as? LocalMeetingNotes.ImportError, expected)
            }
        }
    }

    func testLocalMeetingNotesRejectsNonregularAndNonLocalTranscriptSelections() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        try Data("Action: Review".utf8).write(to: file)
        let link = directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let folder = directory.appendingPathComponent("folder.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let other = directory.appendingPathComponent("notes.md")
        try Data("Action: Review".utf8).write(to: other)
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/notes.txt"))
        for url in [link, folder, other, remote] {
            do {
                _ = try await LocalMeetingNotes.importTranscript(from: url)
                XCTFail("Expected \(url.lastPathComponent) to be rejected.")
            } catch {
                XCTAssertEqual(error as? LocalMeetingNotes.ImportError, .unsupportedFile)
            }
        }
    }

    // MARK: - Test 1: Artifact List Rendering from Real Run Trace

    func test_artifactList_rendersEveryArtifactFromRealRunTrace_withCorrectState() throws {
        let runId = "test-run-artifacts-\(UUID().uuidString.prefix(8))"
        let traceEvents: [RunTraceEvent] = [
            RunTraceEvent.modelCall(
                sequence: 1,
                model: "appleOnDevice",
                prompt: "Execute plan to fix compilation errors in Package.swift"
            ),
            RunTraceEvent.toolCall(
                sequence: 2,
                toolName: "apply_patch",
                arguments: "Package.swift patch",
                result: "1 hunk applied"
            ),
            RunTraceEvent.approval(
                sequence: 3,
                toolName: "apply_patch",
                approved: true,
                source: .autoReview,
                rule: "safe_patch"
            )
        ]

        let trace = RunTrace(
            id: runId,
            status: "completed",
            events: traceEvents,
            metadata: [
                "plan": "Step 1: Check dependencies\nStep 2: Apply patch\nStep 3: Verify build",
                "diff": "--- a/Package.swift\n+++ b/Package.swift\n+ // fixed",
                "checklist": "✓ Dependencies checked\n✓ Patch applied\n✓ Build clean"
            ]
        )

        let artifacts = VerificationArtifactExtractor.extractArtifacts(from: trace)

        // Must produce plan, diff, and checklist
        XCTAssertEqual(artifacts.count, 3, "Expected 3 extracted artifacts for plan, diff, and checklist")

        let planArtifact = try XCTUnwrap(artifacts.first { $0.kind == .plan })
        XCTAssertEqual(planArtifact.effectiveStatus, .passed)
        XCTAssertTrue(planArtifact.content?.contains("Step 1") == true)

        let diffArtifact = try XCTUnwrap(artifacts.first { $0.kind == .diff })
        XCTAssertEqual(diffArtifact.effectiveStatus, .passed)
        XCTAssertTrue(diffArtifact.content?.contains("Package.swift") == true)

        let checklistArtifact = try XCTUnwrap(artifacts.first { $0.kind == .checklist })
        XCTAssertEqual(checklistArtifact.effectiveStatus, .passed)
        XCTAssertTrue(checklistArtifact.content?.contains("Build clean") == true)
    }

    // MARK: - Test 2: Comment Attachment & Disk Reload Persistence

    func test_commentAttachesToRightArtifact_andSurvivesReloadFromDiskTrace() throws {
        let tempWS = FileManager.default.temporaryDirectory.appendingPathComponent("ApexAgent-CommentTest-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tempWS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWS) }

        let runId = "run-comment-persist-\(UUID().uuidString.prefix(8))"
        let initialPlan = VerificationArtifact(
            id: "\(runId)-plan",
            runId: runId,
            kind: .plan,
            status: .passed,
            content: "Initial plan content"
        )
        let initialDiff = VerificationArtifact(
            id: "\(runId)-diff",
            runId: runId,
            kind: .diff,
            status: .passed,
            content: "Initial diff content"
        )

        var trace = RunTrace(id: runId, status: "completed")
        trace.artifacts = [initialPlan, initialDiff]
        try RunTraceStorage.saveTrace(trace, workspacePath: tempWS.path)

        // Attach comment to diff artifact
        let commentText = "LGTM: verified hunk applies cleanly."
        let commentAuthor = "Daniel"
        let comment = VerificationComment(author: commentAuthor, text: commentText)

        let updatedArtifact = try RunTraceManager.shared.attachComment(
            to: initialDiff.id,
            runId: runId,
            comment: comment,
            workspacePath: tempWS.path
        )
        XCTAssertEqual(updatedArtifact.comments.count, 1)
        XCTAssertEqual(updatedArtifact.comments.first?.text, commentText)
        XCTAssertEqual(updatedArtifact.comments.first?.author, commentAuthor)

        // Cold reload from disk
        guard let reloadedTrace = try RunTraceStorage.loadTrace(for: runId, workspacePath: tempWS.path) else {
            XCTFail("Failed to reload trace from disk")
            return
        }

        let reloadedDiff = try XCTUnwrap(reloadedTrace.artifacts.first { $0.id == initialDiff.id })
        XCTAssertEqual(reloadedDiff.comments.count, 1)
        XCTAssertEqual(reloadedDiff.comments.first?.text, commentText)
        XCTAssertEqual(reloadedDiff.comments.first?.author, commentAuthor)

        let reloadedPlan = try XCTUnwrap(reloadedTrace.artifacts.first { $0.id == initialPlan.id })
        XCTAssertEqual(reloadedPlan.comments.count, 0, "Plan artifact should have 0 comments")
    }

    // MARK: - Test 3: Artifact with No Content is Missing, Not Passed

    func test_artifactWithNoContent_isShownAsMissing_notAsPassed() {
        // Case 1: nil content and nil path
        let emptyArtifact = VerificationArtifact(
            id: "art-empty-1",
            runId: "run-1",
            kind: .plan,
            status: .passed, // Intentionally request passed
            content: nil,
            path: nil
        )
        XCTAssertEqual(emptyArtifact.status, .missing, "Artifact with nil content and path must be missing")
        XCTAssertEqual(emptyArtifact.effectiveStatus, .missing)

        // Case 2: empty string content
        let whitespaceArtifact = VerificationArtifact(
            id: "art-empty-2",
            runId: "run-1",
            kind: .diff,
            status: .passed,
            content: "    \n\t   ",
            path: ""
        )
        XCTAssertEqual(whitespaceArtifact.status, .missing, "Artifact with whitespace content must be missing")
        XCTAssertEqual(whitespaceArtifact.effectiveStatus, .missing)

        // Case 3: non-existent file path
        let nonexistentFileArtifact = VerificationArtifact(
            id: "art-empty-3",
            runId: "run-1",
            kind: .screenshot,
            status: .passed,
            content: nil,
            path: "/tmp/nonexistent-file-\(UUID().uuidString).png"
        )
        XCTAssertEqual(nonexistentFileArtifact.status, .missing, "Artifact with missing file must be missing")
        XCTAssertEqual(nonexistentFileArtifact.effectiveStatus, .missing)

        // Case 4: Valid content should keep passed status
        let validArtifact = VerificationArtifact(
            id: "art-valid",
            runId: "run-1",
            kind: .checklist,
            status: .passed,
            content: "✓ All checks passed"
        )
        XCTAssertEqual(validArtifact.status, .passed)
        XCTAssertEqual(validArtifact.effectiveStatus, .passed)
    }

    // MARK: - Test 4: Extraction from Real EvalTrialExecution

    func test_extractArtifactsFromRealEvalTrialExecution_producesPlanDiffAndChecklist() {
        let taskId = "task-eval-extraction-001"
        let task = EvalTask(
            id: taskId,
            title: "Generate greeting module",
            prompt: "Write a greeting python script hello.py that outputs hello world",
            expectedOutcome: EvalExpectedOutcome(
                description: "Script hello.py exists and returns exit code 0",
                expectedExitCode: 0,
                requiredFilePaths: ["hello.py"]
            ),
            graderType: .deterministicExact
        )

        let trial = EvalTrialExecution(
            trialId: "trial-abc-123",
            taskId: taskId,
            trialIndex: 1,
            containerId: "cnt-456",
            stdout: "Hello world\n",
            exitCode: 0,
            duration: 0.42,
            workspaceFiles: ["hello.py": "print('Hello world')\n"]
        )

        let verdict = EvalGradeVerdict.pass(reason: "Exact output match")
        let artifacts = VerificationArtifactExtractor.extractArtifacts(from: trial, task: task, verdict: verdict)

        XCTAssertEqual(artifacts.count, 3)

        let plan = try? XCTUnwrap(artifacts.first { $0.kind == .plan })
        XCTAssertTrue(plan?.content?.contains("Generate greeting module") == true)
        XCTAssertEqual(plan?.effectiveStatus, .passed)

        let diff = try? XCTUnwrap(artifacts.first { $0.kind == .diff })
        XCTAssertTrue(diff?.content?.contains("hello.py") == true)
        XCTAssertEqual(diff?.effectiveStatus, .passed)

        let checklist = try? XCTUnwrap(artifacts.first { $0.kind == .checklist })
        XCTAssertTrue(checklist?.content?.contains("Exit Code 0 == 0") == true)
        XCTAssertEqual(checklist?.effectiveStatus, .passed)
    }

    // MARK: - Test 5: UI ViewModel Selects Run, Attaches Comment, and Reloads

    @MainActor
    func test_verificationUIViewModel_selectsRun_attachesComment_andReloadsFromDisk() throws {
        let tempWS = FileManager.default.temporaryDirectory.appendingPathComponent("ApexAgent-UIModelTest-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tempWS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWS) }

        let runId = "run-vm-test-\(UUID().uuidString.prefix(8))"
        let artifact = VerificationArtifact(
            id: "\(runId)-checklist",
            runId: runId,
            kind: .checklist,
            status: .passed,
            content: "✓ 100% tests passing"
        )
        var trace = RunTrace(id: runId, status: "completed")
        trace.artifacts = [artifact]
        try RunTraceStorage.saveTrace(trace, workspacePath: tempWS.path)

        let viewModel = RunVerificationViewModel(workspacePath: tempWS.path, initialRunId: runId)
        XCTAssertEqual(viewModel.selectedRunId, runId)
        XCTAssertEqual(viewModel.artifacts.count, 1)

        // Attach comment through ViewModel
        let commentText = "ViewModel comment test passed."
        viewModel.newCommentTexts[artifact.id] = commentText
        viewModel.commentAuthor = "VerifierUI"
        viewModel.attachComment(to: artifact.id)

        XCTAssertEqual(viewModel.artifacts.first?.comments.count, 1)
        XCTAssertEqual(viewModel.artifacts.first?.comments.first?.text, commentText)

        // Reload
        viewModel.reload()
        XCTAssertEqual(viewModel.artifacts.first?.comments.count, 1)
        XCTAssertEqual(viewModel.artifacts.first?.comments.first?.text, commentText)
    }

    @MainActor
    func testEvalFeedbackFromSavedTraceStoresOnlyLocalCategoricalShape() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let destination = workspace.appendingPathComponent("local-feedback")
        let store = LocalEvalFeedbackDataset(directory: destination)
        let privateText = "private synthetic document text"
        let trace = RunTrace(id: "private-run-marker", conversationId: UUID(), finishedAt: Date(), status: "failed",
                             events: [
                                RunTraceEvent(sequence: 1, kind: .modelCall, model: "private model identifier",
                                              promptSummary: privateText, modelCallOrigin: .routingDecision),
                                RunTraceEvent(sequence: 2, kind: .toolCall, toolName: "private tool identifier",
                                              argumentsSummary: privateText, resultSummary: privateText),
                                RunTraceEvent(sequence: 3, kind: .reviewCheckpoint, findingsSummary: privateText)
                             ], metadata: ["private-key-name": privateText])
        let traceURL = RunTraceStorage.traceFileURL(for: trace.id, workspacePath: workspace.path)
        try FileManager.default.createDirectory(at: traceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try encoder.encode(trace)
        try original.write(to: traceURL)

        let viewModel = RunVerificationViewModel(workspacePath: workspace.path, initialRunId: trace.id,
                                                evalFeedbackDataset: store)
        XCTAssertTrue(viewModel.canSaveEvalFeedback(.failedRun))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        await viewModel.saveEvalFeedback(.negativeFeedback)
        await viewModel.saveEvalFeedback(.failedRun)
        await viewModel.saveEvalFeedback(.negativeFeedback)
        XCTAssertEqual(viewModel.statusMessage, "An equivalent candidate is already in the local eval dataset.")
        let reopened = LocalEvalFeedbackDataset(directory: destination)
        let rows = try await reopened.candidates()
        let expectedSources: [EvalFeedbackCandidate.Source] = [.failedRun, .negativeFeedback]
        XCTAssertEqual(rows.map { $0.source }, expectedSources)
        XCTAssertTrue(rows.allSatisfy { $0.outcome == .failed && !$0.hasConfirmedModelCall && $0.hasToolCall && $0.hasReviewCheckpoint })
        let data = try Data(contentsOf: destination.appendingPathComponent("candidates-v1.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertTrue(json.allSatisfy { Set($0.keys) == ["source", "outcome", "hasConfirmedModelCall", "hasToolCall", "hasReviewCheckpoint"] })
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
        XCTAssertEqual(try Data(contentsOf: traceURL), original)
    }

    func testEvalFeedbackRejectsNonFailedFailureCaptureAndUntrustedDatasetFile() async throws {
        let running = RunTrace(status: "running")
        let completed = RunTrace(status: "completed")
        XCTAssertNil(EvalFeedbackCandidate(trace: running, source: .negativeFeedback))
        XCTAssertNil(EvalFeedbackCandidate(trace: completed, source: .failedRun))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("existing.txt")
        let linked = directory.appendingPathComponent("candidates-v1.json")
        try Data("do not replace".utf8).write(to: existing)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: existing)
        let store = LocalEvalFeedbackDataset(directory: directory)
        let candidate = try XCTUnwrap(EvalFeedbackCandidate(trace: completed, source: .negativeFeedback))
        do {
            _ = try await store.insert(candidate)
            XCTFail("The intake must reject a symlink in place of its dataset.")
        } catch LocalEvalFeedbackDataset.DatasetError.unsafeLocation {
            XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "do not replace")
        }
    }

}
