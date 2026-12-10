import Foundation
import FoundationModels

/// Read-only system adapter. No model or UI argument can select an action.
enum AppleShortcutInventory {
    enum InventoryError: LocalizedError, Equatable {
        case unavailable, invalidOutput
        var errorDescription: String? {
            switch self {
            case .unavailable: "macOS Shortcuts inventory is unavailable."
            case .invalidOutput: "macOS Shortcuts returned an invalid inventory."
            }
        }
    }

    struct Snapshot: Sendable, Equatable {
        let names: [String]
        var count: Int { names.count }
    }

    static func load() async throws -> Snapshot {
        let result = await ProcessRunner.runProcessSafely(
            executableURL: URL(fileURLWithPath: "/usr/bin/shortcuts"),
            arguments: ["list"], timeoutSeconds: 8
        )
        return try decode(exitCode: result.exitCode, stdout: result.stdout)
    }

    static func decode(exitCode: Int32, stdout: String) throws -> Snapshot {
        guard exitCode == 0 else { throw InventoryError.unavailable }
        guard stdout.utf8.count <= 256_000, !stdout.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t"
        }) else { throw InventoryError.invalidOutput }
        return Snapshot(names: stdout.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
    }
}

struct AppleShortcutsTool: Tool {
    let orchestrator: OrchestratorProvider

    init(orchestrator: OrchestratorProvider) {
        self.orchestrator = orchestrator
    }

    let name = "run_shortcut"
    let description = "Wraps the macOS shortcuts CLI to list or run Apple Shortcuts."

    @Generable
    struct Arguments: Decodable {
        @Guide(description: "Action to perform: 'list' or 'run'")
        var action: String
        
        @Guide(description: "Name of the shortcut to run")
        var shortcutName: String?
        
        @Guide(description: "Optional text input to pass to the shortcut")
        var input: String?
    }

    private enum Action: String {
        case list
        case run
    }

    func call(arguments: Arguments) async throws -> String {
        guard let action = Action(rawValue: arguments.action) else {
            return "ERROR: Unknown Shortcuts action. Use 'list' or 'run'."
        }
        if action == .run {
            guard let name = arguments.shortcutName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "ERROR: shortcutName is required for 'run' action."
            }
        }
        let riskDesc: String? = action == .run ? "Running Apple Shortcut '\(arguments.shortcutName ?? "")'" : nil

        return try await executeWithLogging(arguments: arguments, orchestrator: orchestrator, riskDescription: riskDesc) {
            if action == .list {
                let inventory = try await AppleShortcutInventory.load()
                return inventory.names.isEmpty ? "No shortcuts installed or shortcuts service is empty."
                    : inventory.names.joined(separator: "\n")
            }
            var args = [action.rawValue]
            if let name = arguments.shortcutName {
                args.append(name)
                if let input = arguments.input {
                    args.append(contentsOf: ["--input-type", "text", "--input", input])
                }
            }
            return try await Self.runCommand(executableURL: URL(fileURLWithPath: "/usr/bin/shortcuts"), arguments: args)
        }
    }

    enum RunError: LocalizedError, Equatable {
        case timedOut, failed(Int32)

        var errorDescription: String? {
            switch self {
            case .timedOut: "Apple Shortcut timed out."
            case .failed(-1): "Apple Shortcuts could not be launched."
            case .failed(let code): "Apple Shortcut failed (exit \(code))."
            }
        }
    }

    // Runtime supplies only the fixed system executable. Native contract tests
    // use this same result path with harmless local processes.
    static func runCommand(executableURL: URL, arguments: [String], timeoutSeconds: TimeInterval = 60) async throws -> String {
        let result = await ProcessRunner.runProcessWithDeadline(
            executableURL: executableURL, arguments: arguments, timeoutSeconds: timeoutSeconds
        )
        if result.didTimeOut { throw RunError.timedOut }
        guard result.exitCode == 0 else { throw RunError.failed(result.exitCode) }
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? "(No output)" : output
    }
}
