import Darwin
import Foundation

/// Minimal Model Context Protocol (MCP) server over stdio, dependency-free.
///
/// Xcode 27 loads this plugin (per `plugin.json`) and communicates via MCP.
/// Only the local Spotlight tool is wired. This executable does not forward
/// task or question requests to the ApexAgent app.
///
/// Wire format: newline-delimited JSON-RPC 2.0 requests on stdin, responses on
/// stdout. This matches the MCP stdio transport Xcode 27 expects.

struct ToolSpec: @unchecked Sendable {
    let name: String
    let description: String
    let inputSchema: [String: Any]
}

enum MCPRegistry {
    static let spotlight = ToolSpec(
        name: "search_spotlight",
        description: "Query the user's Spotlight index for files and content relevant to a query.",
        inputSchema: [
            "type": "object",
            "properties": [
                "query": ["type": "string"]
            ],
            "required": ["query"]
        ]
    )
    static let packagedSpotlight = ToolSpec(
        name: spotlight.name,
        description: "Search Spotlight inside the configured directory or one of its subdirectories.",
        inputSchema: [
            "type": "object",
            "properties": [
                "query": ["type": "string"],
                "directory": ["type": "string", "description": "Optional absolute path within the configured directory."]
            ],
            "required": ["query"]
        ]
    )
    static let tools = [spotlight]
}

/// The packaged distribution requires an owner-selected directory, not an
/// index-wide search. The existing Xcode plugin invocation does not use this mode.
struct PackagedSpotlightScope {
    let root: String

    init?(path: String) {
        guard let root = Self.canonicalDirectory(path), root != "/" else { return nil }
        self.root = root
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    private static func canonicalDirectory(_ path: String) -> String? {
        guard let canonical = canonicalPath(path) else { return nil }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &directory),
              directory.boolValue else { return nil }
        return canonical
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    private static func contains(_ path: String, in directory: String) -> Bool {
        // Compare actual canonical path bytes and a separator, not display
        // equality or an ambiguous string prefix.
        samePath(path, directory) || path.utf8.starts(with: (directory + "/").utf8)
    }

    func directory(for arguments: [String: Any]) -> String? {
        guard let currentRoot = Self.canonicalDirectory(root), Self.samePath(currentRoot, root),
              arguments["directory"] == nil || arguments["scope"] == nil else { return nil }
        guard let requested = arguments["directory"] ?? arguments["scope"] else { return root }
        guard let path = requested as? String, let directory = Self.canonicalDirectory(path),
              Self.contains(directory, in: root) else { return nil }
        return directory
    }

    func matches(_ output: Data, in directory: String) -> [String]? {
        // Checked again before disclosure. mdfind's index may contain stale
        // paths; only extant canonical results inside the effective directory
        // count. NUL delimiters preserve filenames containing newlines.
        guard let currentDirectory = Self.canonicalDirectory(directory),
              Self.samePath(currentDirectory, directory),
              let currentRoot = Self.canonicalDirectory(root), Self.samePath(currentRoot, root) else { return nil }
        var seen: Set<Data> = []
        return output.split(separator: 0).compactMap { entry in
            guard let reported = String(data: entry, encoding: .utf8),
                  let canonical = Self.canonicalPath(reported),
                  Self.contains(canonical, in: directory),
                  seen.insert(Data(canonical.utf8)).inserted else { return nil }
            return canonical
        }
    }
}

func jsonData(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

func send(_ response: [String: Any]) {
    let data = jsonData(response)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

func sendToolError(_ message: String, id: Any?) {
    send([
        "jsonrpc": "2.0", "id": id ?? NSNull(),
        "result": ["content": [["type": "text", "text": message]], "isError": true]
    ])
}

func handle(_ request: [String: Any], packagedScope: PackagedSpotlightScope?) {
    let id = request["id"]
    guard let method = request["method"] as? String else { return }

    switch method {
    case "initialize":
        send([
            "jsonrpc": "2.0", "id": id ?? NSNull(),
            "result": [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "ApexAgent", "version": "1.0.0"]
            ]
        ])
    case "notifications/initialized", "initialized":
        // No response required for notifications.
        break
    case "tools/list":
        let tools = packagedScope == nil ? MCPRegistry.tools : [MCPRegistry.packagedSpotlight]
        let list = tools.map { t -> [String: Any] in
            [
                "name": t.name,
                "description": t.description,
                "inputSchema": t.inputSchema
            ]
        }
        send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": ["tools": list]])
    case "tools/call":
        guard let params = request["params"] as? [String: Any],
              let name = params["name"] as? String else {
            send([
                "jsonrpc": "2.0", "id": id ?? NSNull(),
                "error": ["code": -32602, "message": "Invalid params: missing tool name"]
            ])
            return
        }
        guard name == MCPRegistry.spotlight.name else {
            send([
                "jsonrpc": "2.0", "id": id ?? NSNull(),
                "error": ["code": -32602, "message": "Tool not available in this plugin: '\(name)'"]
            ])
            return
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else {
            send([
                "jsonrpc": "2.0", "id": id ?? NSNull(),
                "result": [
                    "content": [["type": "text", "text": "Error: 'query' argument is required for search_spotlight."]],
                    "isError": true
                ]
            ])
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        let packagedDirectory: String?
        if let packagedScope {
            // The query must remain an operand, never an mdfind option.
            guard !query.hasPrefix("-"), !query.utf8.contains(0) else {
                sendToolError("Invalid Spotlight query.", id: id)
                return
            }
            guard let directory = packagedScope.directory(for: arguments) else {
                sendToolError("Search directory is invalid or outside the configured directory.", id: id)
                return
            }
            packagedDirectory = directory
            process.arguments = ["-0", "-onlyin", directory, query]
        } else {
            packagedDirectory = nil
            if let scope = (arguments["directory"] as? String) ?? (arguments["scope"] as? String),
               !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                process.arguments = ["-onlyin", scope, query]
            } else {
                process.arguments = [query]
            }
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        // Packaged failures do not return local paths from native stderr.
        process.standardError = packagedScope == nil ? errPipe : FileHandle.nullDevice

        do {
            try process.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = packagedScope == nil ? errPipe.fileHandleForReading.readDataToEndOfFile() : Data()
            process.waitUntilExit()

            if process.terminationStatus == 0 {
                let matches: [String]
                if let packagedScope, let packagedDirectory {
                    guard let scoped = packagedScope.matches(outData, in: packagedDirectory) else {
                        sendToolError("Search directory is no longer available.", id: id)
                        return
                    }
                    matches = scoped
                } else {
                    let output = String(data: outData, encoding: .utf8) ?? ""
                    matches = output.split(whereSeparator: \.isNewline).map(String.init)
                }
                let capped = Array(matches.prefix(50))
                let resultText: String
                if capped.isEmpty {
                    resultText = packagedScope == nil
                        ? "No Spotlight matches found for query '\(query)'."
                        : "No Spotlight matches found."
                } else {
                    let header = packagedScope == nil
                        ? "Found \(matches.count) Spotlight match(es) for '\(query)' (showing \(capped.count)):"
                        : "Found \(matches.count) Spotlight match(es) (showing \(capped.count)):"
                    resultText = ([header] + capped).joined(separator: "\n")
                }
                send([
                    "jsonrpc": "2.0", "id": id ?? NSNull(),
                    "result": [
                        "content": [["type": "text", "text": resultText]],
                        "isError": false
                    ]
                ])
            } else {
                if packagedScope != nil {
                    sendToolError("Spotlight query failed.", id: id)
                    return
                }
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "mdfind exited with status \(process.terminationStatus)"
                send([
                    "jsonrpc": "2.0", "id": id ?? NSNull(),
                    "result": [
                        "content": [["type": "text", "text": "Spotlight query failed: \(errText)"]],
                        "isError": true
                    ]
                ])
            }
        } catch {
            if packagedScope != nil {
                sendToolError("Failed to launch Spotlight search.", id: id)
                return
            }
            send([
                "jsonrpc": "2.0", "id": id ?? NSNull(),
                "result": [
                    "content": [["type": "text", "text": "Failed to launch mdfind: \(error.localizedDescription)"]],
                    "isError": true
                ]
            ])
        }
    case "ping":
        send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [:]])
    default:
        send([
            "jsonrpc": "2.0", "id": id ?? NSNull(),
            "error": ["code": -32601, "message": "Method not found: \(method)"]
        ])
    }
}

let args = CommandLine.arguments
let packagedScope: PackagedSpotlightScope?
if args.dropFirst().first == "--packaged-spotlight-root" {
    guard args.count == 3, args[1] == "--packaged-spotlight-root",
          let selected = PackagedSpotlightScope(path: args[2]) else {
        fputs("Packaged Spotlight requires one existing absolute directory other than the filesystem root.\n", stderr)
        exit(78) // EX_CONFIG
    }
    packagedScope = selected
} else {
    packagedScope = nil
}

if args.count > 1 {
    let first = args[1]
    switch first {
    case "--help", "-h":
        print("""
        ⚡ ApexAgent Spotlight MCP Server
        Usage:
          ApexAgentMCPServer                   # Run as MCP stdio server
          ApexAgentMCPServer --packaged-spotlight-root "<directory>"  # Scoped MCP stdio
          ApexAgentMCPServer --tools           # List available tools
        """)
        exit(0)
    case "--tools", "--list":
        print("⚡ ApexAgent Registered Tools:")
        for tool in MCPRegistry.tools {
            print("  • \(tool.name): \(tool.description)")
        }
        exit(0)
    case "--ask":
        let query = args.dropFirst(2).joined(separator: " ")
        if query.isEmpty {
            fputs("Error: Please provide a question after --ask\n", stderr)
            exit(1)
        }
        // Honesty (AUDIT_2026-09-28 §3.3.14): this bridge only serves MCP over
        // stdio. Do not print fabricated success — report that dispatch is not
        // wired and exit non-zero so callers can detect it.
        fputs("""
        [ApexAgentMCPServer] '--ask' is not implemented: this tool only exposes the MCP stdio server.
        Query "\(query)" was NOT executed. Run the ApexAgent app or `apexflow` to execute queries.

        """, stderr)
        exit(78) // EX_CONFIG: capability intentionally not wired in this binary
    case "--task":
        let task = args.dropFirst(2).joined(separator: " ")
        if task.isEmpty {
            fputs("Error: Please provide a task description after --task\n", stderr)
            exit(1)
        }
        fputs("""
        [ApexAgentMCPServer] '--task' is not implemented: this tool only exposes the MCP stdio server.
        Task "\(task)" was NOT executed. Run the ApexAgent app or `apexflow` to execute tasks.

        """, stderr)
        exit(78) // EX_CONFIG: capability intentionally not wired in this binary
    default:
        break
    }
}

let stdin = FileHandle.standardInput
let lines = stdin.bytes.lines
do {
    for try await line in lines {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        handle(obj, packagedScope: packagedScope)
    }
} catch {
    // stdin closed; exit cleanly.
}
