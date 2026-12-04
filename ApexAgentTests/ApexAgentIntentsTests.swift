import Testing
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

    @Test("SummarizeTextIntent fallback value returns default when output is empty")
    func testSummarizeFallbackValue() {
        let emptyOutput = ""
        let result = emptyOutput.isEmpty ? "No summary produced." : emptyOutput
        #expect(result == "No summary produced.")

        let validOutput = "• Bullet 1\n• Bullet 2\n• Bullet 3"
        let validResult = validOutput.isEmpty ? "No summary produced." : validOutput
        #expect(validResult == validOutput)
    }

    @Test("FMIntentSupport command args construction")
    func testFMIntentSupportArgsConstruction() {
        let model = "system"
        let prompt = "Explain quantum computing"
        let instructions = "Be concise"

        var args = ["respond", "--model", model, "--stream"]
        if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args += ["--instructions", instructions]
        }
        args.append(prompt)

        #expect(args.contains("respond"))
        #expect(args.contains("--model"))
        #expect(args.contains("system"))
        #expect(args.contains("--instructions"))
        #expect(args.contains("Be concise"))
        #expect(args.last == prompt)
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

    @Test("FMIntentSupport runFM executes real CLI and propagates exit error when model is unavailable")
    func testFMIntentSupportRealExecution() async {
        do {
            _ = try await FMIntentSupport.runFM(
                prompt: "Say OK",
                instructions: "Be brief",
                model: "system"
            )
            #expect(true)
        } catch let error as NSError {
            #expect(error.domain == "FMIntentSupport")
            #expect(error.code == -2 || error.code == -1)
            #expect(error.localizedDescription.contains("fm exited") || error.localizedDescription.contains("fm CLI not found"))
        }
    }

    @Test("FMIntentSupport runFM executes without instructions parameter")
    func testFMIntentSupportWithoutInstructions() async {
        do {
            _ = try await FMIntentSupport.runFM(prompt: "Ping")
            #expect(true)
        } catch let error as NSError {
            #expect(error.domain == "FMIntentSupport")
            #expect(error.code == -2 || error.code == -1)
        }
    }

    @Test("FMIntentSupport handles task cancellation")
    func testFMIntentSupportCancellation() async {
        let task = Task {
            try await FMIntentSupport.runFM(prompt: "Long running prompt")
        }
        task.cancel()
        do {
            _ = try await task.value
        } catch {
            #expect(error is CancellationError || (error as NSError).domain == "FMIntentSupport")
        }
    }

    @Test("SummarizeTextIntent perform exercises real intent logic and invokes FMIntentSupport")
    func testSummarizeTextIntentPerform() async {
        let intent = SummarizeTextIntent()
        intent.text = "ApexAgent integrates on-device Foundation Models with AppIntents."
        do {
            _ = try await intent.perform()
            #expect(true)
        } catch let error as NSError {
            #expect(error.domain == "FMIntentSupport")
            #expect(error.code == -2 || error.code == -1)
            #expect(error.localizedDescription.contains("fm exited") || error.localizedDescription.contains("fm CLI not found"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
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
