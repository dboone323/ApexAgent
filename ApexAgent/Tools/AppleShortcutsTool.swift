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
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            
            var args = [action.rawValue]
            if action == .run, let name = arguments.shortcutName {
                args.append(name)
                if let input = arguments.input {
                    args.append(contentsOf: ["--input-type", "text", "--input", input])
                }
            }
            process.arguments = args
            
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    return raw.isEmpty ? "(No output)" : raw
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    process.terminate()
                    throw NSError(domain: "AppleShortcutsTool", code: -2, userInfo: [NSLocalizedDescriptionKey: "Command timed out after 60 seconds."])
                }
                
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
        }
    }
}
