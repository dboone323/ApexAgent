import Foundation
import Testing
@testable import ApexAgentCore

@Suite("Batch 35 — GitHub Actions CI & xcresult Quality Gate Synchronization Tests")
struct CIPipelineValidatorTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test("Live repository .github/workflows/swift.yml and Makefile pass full CI pipeline synchronization audit")
    func liveRepositoryPipelineAuditPasses() {
        let report = CIPipelineValidator.validateRepositoryPipeline(atRepoRoot: repoRoot)
        #expect(report.passed, "\(report.formatSummary())")
        #expect(report.missingWorkflowSteps.isEmpty)
        #expect(report.missingMakefileTargets.isEmpty)
        #expect(report.formatSummary().hasPrefix("PASS:"))
    }

    @Test("Validator detects missing GitHub Actions workflow steps and missing Makefile targets")
    func detectsPipelineDrift() {
        let incompleteYAML = """
        name: Swift CI
        jobs:
          build:
            steps:
              - run: swift build -c release
        """
        let missingSteps = CIPipelineValidator.validateGitHubWorkflowYAML(incompleteYAML)
        #expect(missingSteps.contains("make hygiene"))
        #expect(missingSteps.contains("make lint"))
        #expect(missingSteps.contains("apexflow"))
        #expect(missingSteps.contains("xcodebuild test"))
        #expect(missingSteps.contains("xcresult-report.sh"))

        let incompleteMakefile = """
        SWIFT ?= xcrun swift
        build:
        \t$(SWIFT) build
        test:
        \t$(SWIFT) test
        """
        let missingTargets = CIPipelineValidator.validateMakefile(incompleteMakefile)
        #expect(missingTargets.contains("hygiene"))
        #expect(missingTargets.contains("lint"))
        #expect(missingTargets.contains("pre-push"))
        #expect(missingTargets.contains("full"))
        #expect(missingTargets.contains("test-deep"))
    }

    @Test("parseXCResultSummaryJSON parses real xcresulttool summary JSON and enforces quality gate")
    func parsesXCResultSummaryAndEvaluatesQualityGate() throws {
        let passingJSON = """
        {
          "devicesAndConfigurations" : [
            {
              "device" : {
                "architecture" : "arm64",
                "deviceName" : "My Mac",
                "osVersion" : "27.2",
                "platform" : "macOS"
              },
              "expectedFailures" : 0,
              "failedTests" : 0,
              "passedTests" : 1072,
              "skippedTests" : 0
            }
          ],
          "environmentDescription" : "ApexAgent-UnitTests · Built with macOS 27.2",
          "expectedFailures" : 0,
          "failedTests" : 0,
          "finishTime" : 1791471400.0,
          "passedTests" : 1072,
          "result" : "Passed",
          "skippedTests" : 0,
          "startTime" : 1791471330.0,
          "title" : "Test - ApexAgent-UnitTests",
          "totalTestCount" : 1072
        }
        """

        let passingReport = try CIPipelineValidator.parseXCResultSummaryJSON(passingJSON)
        #expect(passingReport.result == "Passed")
        #expect(passingReport.totalTestCount == 1072)
        #expect(passingReport.passedTests == 1072)
        #expect(passingReport.failedTests == 0)
        #expect(passingReport.meetsQualityGate)
        #expect(abs(passingReport.passRatePercent - 100.0) < 0.001)

        let failingJSON = """
        {
          "expectedFailures" : 0,
          "failedTests" : 2,
          "passedTests" : 1070,
          "result" : "Failed",
          "skippedTests" : 0,
          "totalTestCount" : 1072
        }
        """
        let failingReport = try CIPipelineValidator.parseXCResultSummaryJSON(failingJSON)
        #expect(!failingReport.meetsQualityGate)
        #expect(failingReport.failedTests == 2)
        #expect(failingReport.passRatePercent < 100.0)
    }
}

/// #285 — macOS editing priority inversion at `NSCondition waitUntilDate:`.
///
/// Root cause (investigated): the Hang Risk is a FRAMEWORK-level `-[NSCondition waitUntilDate:]`
/// wait on the app's main (user-interactive) thread during the real page link check (network fetch
/// of a missing target). There is NO first-party main-thread wait: a grep of the Swift sources finds
/// zero `NSCondition` / `waitUntilDate` / `performWait` in first-party code, and the only first-party
/// `DispatchSemaphore` waits are CLI verification subcommands (`--proactive-verify`,
/// `--personal-context-verify`), not the edit path. The archived evidence (`ui.xcresult`, system log,
/// `full.log`) stores the warning WITHOUT symbolicated stacks, so this guard rests on code inspection:
/// it fails if a first-party version of the wait/block is reintroduced into the link-review path.
/// It does NOT suppress the runtime Hang Risk checker (that still runs in the UI test via
/// Performance Diagnostics). Note: `make test-deep` runs the UNIT plan; the UI test that observes the
/// warning is separate (`make test-ui`, `ApexAgent-UITests` plan).
@Suite("Batch 35b — #285 priority-inversion: no first-party main-thread block in the link-review path")
struct PriorityInversionEditPathGuardTests {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test("Link-review path contains no first-party main-thread blocking primitive")
    func linkReviewPathHasNoFirstPartyMainThreadBlock() throws {
        let files = [
            "ApexAgent/UI/SpacesViews.swift",
            "ApexAgent/UI/ContentView.swift",
            "ApexAgent/Models/SpaceModels.swift",
            "ApexAgent/ApexAgentApp.swift",
            "ApexAgent/WritingToolsSupport.swift",
        ]
        // The exact primitives from the Hang Risk trigger + first-party main-thread blocking.
        let forbidden = ["NSCondition", "waitUntilDate", "performWait", "DispatchQueue.main.sync"]
        for rel in files {
            let url = repoRoot.appendingPathComponent(rel)
            let src = try String(contentsOf: url, encoding: .utf8)
            for token in forbidden {
                #expect(!src.contains(token),
                        "\(rel) must not contain first-party main-thread block '\(token)' (#285)")
            }
        }
    }
}
