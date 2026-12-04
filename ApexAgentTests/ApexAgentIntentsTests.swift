import Darwin
import Testing
import FoundationModels
import Foundation
import AppIntents
@testable import ApexAgentCore
@testable import ApexAgentIntents

@Suite("Batch 5: ApexAgentIntents Tests", .serialized)
struct ApexAgentIntentsTests {

    @Test("Summarize separates trusted instructions from arbitrary document data")
    func testSummarizePromptFormatting() throws {
        let text = "Swift 6 strict concurrency provides data race safety at compile time."
        let plain = try SummarizeTextIntent.summaryRequest(for: text)
        let markedText = "--example-label\nA quote: \"hello\" and JSON-like text: {}"
        let marked = try SummarizeTextIntent.summaryRequest(for: markedText)
        #expect(plain.instructions.contains("3 bullet points"))
        #expect(plain.instructions == marked.instructions)
        #expect(!plain.instructions.contains(text))
        #expect(!marked.instructions.contains(markedText))
        for (value, payload) in [(text, plain.payload), (markedText, marked.payload)] {
            let json = try #require(
                JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: String]
            )
            #expect(json == ["sourceText": value])
        }
    }

    private func withExecutable<T>(
        _ program: String,
        _ operation: (URL) async throws -> T
    ) async throws -> T {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("command")
        try ("#!/bin/sh\n" + program).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return try await operation(file)
    }

    @Test("SummarizeTextIntent returns the empty-output fallback through perform")
    func testSummarizeFallbackValue() async throws {
        try await withExecutable("exit 0") { executable in
            try await FMIntentSupport.$executableURL.withValue(executable) {
                let intent = SummarizeTextIntent()
                intent.text = "A real request whose subprocess returns no response."
                let result = try await intent.perform()
                #expect(result.value == "No summary produced.")
            }
        }
    }

    @Test("FMIntentSupport passes literal arguments to the actual subprocess")
    func testFMIntentSupportArgsConstruction() async throws {
        try await withExecutable("printf '%s\\n' \"$@\"") { executable in
            try await FMIntentSupport.$executableURL.withValue(executable) {
                let prompt = "Explain quantum computing"
                let result = try await FMIntentSupport.runFM(prompt: prompt, instructions: "Be concise")
                #expect(result.split(separator: "\n").map(String.init) ==
                        ["respond", "--model", "system", "--stream", "--instructions", "Be concise", prompt])
            }
        }
    }

    // ── Real Framework Integration Tests (Issue #119) ──

    @Test("SummarizeTextIntent metadata matches expected values")
    func testSummarizeTextIntentMetadata() {
        #expect(SummarizeTextIntent.title.key == "Summarize with ApexAgent")
        #expect(String(describing: SummarizeTextIntent.description).contains("Summarize text using the on-device Apple model through ApexAgent."))
    }

    @Test("SummarizeTextIntent parameter initialization and assignment")
    func testSummarizeTextIntentParameter() {
        let intent = SummarizeTextIntent()
        intent.text = "Real input text for summarization."
        #expect(intent.text == "Real input text for summarization.")
    }

    @Test("FMIntentSupport rejects a nonzero exit even after partial output")
    func testFMIntentSupportRealExecution() async throws {
        try await withExecutable("printf 'partial output'; exit 7") { executable in
            await FMIntentSupport.$executableURL.withValue(executable) {
                do {
                    _ = try await FMIntentSupport.runFM(prompt: "Check exit status")
                    Issue.record("A failed process was accepted.")
                } catch let error as FMIntentSupport.Failure {
                    guard case .exited(let status) = error else {
                        Issue.record("Wrong process error: \(error)")
                        return
                    }
                    #expect(status == 7 << 8)
                    #expect((error as NSError).domain == "FMIntentSupport")
                } catch {
                    Issue.record("Unexpected error: \(error)")
                }
            }
        }
    }

    @Test("FMIntentSupport omits the instructions flag for a blank value")
    func testFMIntentSupportWithoutInstructions() async throws {
        try await withExecutable("printf '%s\\n' \"$@\"") { executable in
            try await FMIntentSupport.$executableURL.withValue(executable) {
                let result = try await FMIntentSupport.runFM(prompt: "Ping")
                #expect(result.split(separator: "\n").map(String.init) ==
                        ["respond", "--model", "system", "--stream", "Ping"])
            }
        }
    }

    @Test("FMIntentSupport handles task cancellation")
    func testFMIntentSupportCancellation() async throws {
        try await withExecutable("while :; do :; done") { executable in
            let task = Task {
                try await FMIntentSupport.$executableURL.withValue(executable) {
                    try await FMIntentSupport.runFM(prompt: "Cancel the command")
                }
            }
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Cancellation was ignored.")
            } catch is CancellationError {
                // The actual cancelled call must propagate cancellation, not a model failure.
            }
        }
    }

    @Test("SummarizeTextIntent perform passes the document through the real subprocess boundary")
    func testSummarizeTextIntentPerform() async throws {
        let input = "ApexAgent integrates on-device Foundation Models with AppIntents."
        let intent = SummarizeTextIntent()
        intent.text = input
        let script = """
        [ "$1" = respond ] && [ "$2" = --model ] && [ "$3" = system ] &&
        [ "$4" = --stream ] && [ "$5" = --instructions ] || exit 17
        case "$6" in *"sourceText"*"document data"*) ;; *) exit 18 ;; esac
        printf '%s' "$7"
        """
        try await withExecutable(script) { executable in
            try await FMIntentSupport.$executableURL.withValue(executable) {
                let result = try await intent.perform()
                let value = try #require(result.value)
                let document = try JSONDecoder().decode([String: String].self, from: Data(value.utf8))
                #expect(document == ["sourceText": input])
            }
            let missing = executable.deletingLastPathComponent().appendingPathComponent("absent")
            await FMIntentSupport.$executableURL.withValue(missing) {
                do {
                    _ = try await intent.perform()
                    Issue.record("An unavailable executable was accepted.")
                } catch FMIntentSupport.Failure.unavailable {
                    // This is a real filesystem absence, not a simulated model response.
                } catch {
                    Issue.record("Unexpected unavailable-path error: \(error)")
                }
            }
        }
    }

    @Test("FMIntentSupport force-stops and reaps a real child that ignores termination")
    func testFMIntentSupportKillsHungProcess() async throws {
        try await withExecutable("trap '' TERM; printf '%s' \"$$\" > \"$5\"; while :; do :; done") { executable in
            let pidFile = executable.deletingLastPathComponent().appendingPathComponent("child-pid")
            let clock = ContinuousClock()
            let start = clock.now
            await FMIntentSupport.$executableURL.withValue(executable) {
                do {
                    _ = try await FMIntentSupport.runFM(prompt: pidFile.path, timeoutSeconds: 1)
                    Issue.record("A hung process was accepted.")
                } catch FMIntentSupport.Failure.timeout {
                    #expect(clock.now - start < .seconds(3))
                } catch {
                    Issue.record("Unexpected timeout-path error: \(error)")
                }
            }
            let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
            #expect(pid > 0)
            var status: Int32 = 0
            let reaped = waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD
            #expect(reaped, "The helper must reap the exact child rather than leave it running.")
        }
    }

    @Test("Real on-device fm smoke",
          .enabled("Requires executable /usr/bin/fm and available Apple Intelligence model assets") {
              FileManager.default.isExecutableFile(atPath: "/usr/bin/fm")
                  && SystemLanguageModel.default.availability == .available
          })
    func testFMIntentSupportLiveOnDeviceSmoke() async throws {
        let result = try await FMIntentSupport.runFM(prompt: "Reply with the word READY.", timeoutSeconds: 15)
        #expect(result.localizedCaseInsensitiveContains("ready"))
    }

    @Test("AFMCallSerializer enforces strict mutual exclusion under concurrent contention")
    func testAFMCallSerializerMutualExclusion() async throws {
        let serializer = AFMCallSerializer.shared
        final class ConcurrencyTracker: @unchecked Sendable {
            var activeCount = 0
            var maxActiveCount = 0
            var executedCount = 0
            let lock = NSLock()

            func enter() {
                lock.lock()
                defer { lock.unlock() }
                activeCount += 1
                if activeCount > maxActiveCount {
                    maxActiveCount = activeCount
                }
            }

            func exit() {
                lock.lock()
                defer { lock.unlock() }
                activeCount -= 1
                executedCount += 1
            }
        }

        let tracker = ConcurrencyTracker()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await serializer.withExclusiveLock {
                        tracker.enter()
                        try await Task.sleep(for: .milliseconds(30))
                        tracker.exit()
                    }
                }
            }
            try await group.waitForAll()
        }

        #expect(tracker.executedCount == 5)
        #expect(tracker.maxActiveCount == 1, "AFMCallSerializer must never allow more than 1 concurrent execution")
    }
}
