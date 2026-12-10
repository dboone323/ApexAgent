import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// Opt-in child-process endpoint, independent of app initialization and user data.
public enum LocalMCPStdioServer {
    static let launchArgument = "--mcp-stdio"
    static let uri = "apexagent://public/capabilities"
    private static let protocolVersion = "2024-11-05"
    private static let maxFrameBytes = 32_768

    /// Stdio carries newline-delimited JSON-RPC only. Overlong frames close
    /// the connection rather than accumulating an unbounded line.
    public static func serve(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) throws {
        var session = Session()
        var frame = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { return }
            for byte in chunk {
                if byte == 10 {
                    if let response = session.receive(frame) {
                        try write(response, to: output)
                    }
                    frame.removeAll(keepingCapacity: true)
                } else {
                    guard frame.count < maxFrameBytes else {
                        try write(Session.error(id: NSNull(), code: -32700, message: "Frame exceeds size limit."), to: output)
                        return
                    }
                    frame.append(byte)
                }
            }
        }
    }

    private static func write(_ message: [String: Any], to output: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        data.append(10)
        try output.write(contentsOf: data)
    }

    private struct Session {
        private var initialized = false
        private var ready = false

        mutating func receive(_ data: Data) -> [String: Any]? {
            let decoded: Any
            do { decoded = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
            catch { return Self.error(id: NSNull(), code: -32700, message: "Invalid JSON.") }
            guard let request = decoded as? [String: Any], request["jsonrpc"] as? String == "2.0",
                  let method = request["method"] as? String, !method.isEmpty else {
                return Self.error(id: NSNull(), code: -32600, message: "Invalid request.")
            }
            guard let id = request["id"] else {
                if initialized && method == "notifications/initialized" { ready = true }
                return nil
            }
            guard Self.validID(id) else {
                return Self.error(id: NSNull(), code: -32600, message: "Invalid request ID.")
            }
            if method == "ping" { return result(id, [:]) }
            if method == "initialize" {
                guard !initialized, let params = request["params"] as? [String: Any],
                      let version = params["protocolVersion"] as? String, !version.isEmpty,
                      params["capabilities"] is [String: Any],
                      let client = params["clientInfo"] as? [String: Any],
                      client["name"] is String, client["version"] is String else {
                    return Self.error(id: id, code: -32602, message: "Invalid initialization.")
                }
                initialized = true
                return result(id, [
                    "protocolVersion": protocolVersion,
                    "serverInfo": ["name": "ApexAgent", "version": ApexCLIRouter.appVersion],
                    "capabilities": ["resources": ["subscribe": false, "listChanged": false]]
                ])
            }
            guard ready else { return Self.error(id: id, code: -32000, message: "Initialize the connection first.") }
            switch method {
            case "resources/list":
                let params = request["params"] as? [String: Any]
                guard request["params"] == nil || (params != nil && params?["cursor"] == nil) else {
                    return Self.error(id: id, code: -32602, message: "Invalid list parameters.")
                }
                return result(id, ["resources": [[
                    "uri": uri, "name": "ApexAgent local capabilities", "mimeType": "application/json"
                ]]])
            case "resources/read":
                guard let params = request["params"] as? [String: Any], let target = params["uri"] as? String else {
                    return Self.error(id: id, code: -32602, message: "A resource URI is required.")
                }
                guard target == uri else { return Self.error(id: id, code: -32002, message: "Resource not found.") }
                return result(id, ["contents": [[
                    "uri": uri, "mimeType": "application/json", "text": capabilityDocument
                ]]])
            default:
                return Self.error(id: id, code: -32601, message: "Method not available.")
            }
        }

        private static func validID(_ value: Any) -> Bool {
            if value is String { return true }
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
            return Int64(n.stringValue) != nil
        }

        private func result(_ id: Any, _ payload: [String: Any]) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "result": payload]
        }

        static func error(id: Any, code: Int, message: String) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        }
    }

    fileprivate static let capabilityDocument = """
    {"privateWorkspaceAccess":false,"protocol":"2024-11-05","readOnly":true,"resource":"public-capabilities","server":"ApexAgent","tools":false,"transport":"stdio"}
    """

    /// UI's local connection check opens the installed app executable on pipes
    /// with fixed arguments and fixed synthetic client metadata.
    static func verifyConnection(executable: URL) async -> Bool {
        await Task.detached(priority: .utility) { probe(executable: executable) }.value
    }

    private static func probe(executable: URL) -> Bool {
        let input = Pipe()
        let output = Pipe()
        let process = Process()
        let done = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = [launchArgument]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        let requests = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\(protocolVersion)","capabilities":{},"clientInfo":{"name":"ApexAgent local check","version":"1"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"resources/list"}
        {"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"\(uri)"}}
        """ + "\n"
        do {
            // Fixed sub-kilobyte input fits in the pipe before the child is
            // spawned, so a child launch failure cannot break the writer.
            try input.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
            try input.fileHandleForWriting.close()
            try process.run()
        } catch { return false }
        try? output.fileHandleForWriting.close()
        guard done.wait(timeout: .now() + .seconds(8)) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            return false
        }
        guard process.terminationStatus == 0 else { return false }
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        let lines = bytes.split(separator: 10)
        guard bytes.count <= 8_192, lines.count == 3,
              let replies = try? lines.map({ try JSONSerialization.jsonObject(with: Data($0)) }),
              let frames = replies as? [[String: Any]], frames.allSatisfy({ $0["jsonrpc"] as? String == "2.0" }),
              frames.compactMap({ $0["id"] as? Int }) == [1, 2, 3],
              let initialize = frames[0]["result"] as? [String: Any],
              let info = initialize["serverInfo"] as? [String: Any],
              info["name"] as? String == "ApexAgent", initialize["protocolVersion"] as? String == protocolVersion,
              let list = frames[1]["result"] as? [String: Any],
              let entries = list["resources"] as? [[String: Any]], entries.count == 1, entries[0]["uri"] as? String == uri,
              let result = frames[2]["result"] as? [String: Any],
              let contents = result["contents"] as? [[String: Any]], contents.count == 1,
              contents[0]["uri"] as? String == uri, contents[0]["text"] as? String == capabilityDocument else { return false }
        return true
    }
}


// First signed discovery artifact. Export is explicit and offline; no
// listener, key storage, installation identity or peer trust is provisioned.
public enum SignedPublicAgentCard {
    enum Failure: Error, Equatable {
        case invalidKeyInput, malformedEnvelope, invalidSignature, unsupportedCard
    }

    struct Envelope: Codable {
        let formatVersion: Int
        let payload: Data
        let signature: Data
    }

    private static let domain = Data("ApexAgent.PublicAgentCard.v1|".utf8)
    private static let publicPayload = Data(LocalMCPStdioServer.capabilityDocument.utf8)
    private static let sizeLimit = 4096

    public static func export(
        input: FileHandle = .standardInput, output: FileHandle = .standardOutput
    ) throws {
        // Read exactly one externally supplied raw Ed25519 private key;
        // a terminal or trailing bytes are not accepted.
        guard isatty(input.fileDescriptor) == 0 else { throw Failure.invalidKeyInput }
        var bytes = Data()
        while bytes.count < 33, let chunk = try input.read(upToCount: 33 - bytes.count), !chunk.isEmpty {
            bytes.append(chunk)
        }
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        guard bytes.count == 32 else { throw Failure.invalidKeyInput }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
        let envelope = Envelope(
            formatVersion: 1, payload: publicPayload, signature: try key.signature(for: domain + publicPayload)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var wire = try encoder.encode(envelope)
        wire.append(10)
        try output.write(contentsOf: wire)
    }

    /// The verifier must already trust this key. The envelope carries no key
    /// or authority, and this slice accepts only the fixed public document.
    public static func verifiedPayload(from wire: Data, trustedKey: Curve25519.Signing.PublicKey) throws -> Data {
        guard !wire.isEmpty, wire.count <= sizeLimit else { throw Failure.malformedEnvelope }
        let envelope = try JSONDecoder().decode(Envelope.self, from: wire)
        guard envelope.formatVersion == 1, envelope.signature.count == 64 else {
            throw Failure.malformedEnvelope
        }
        guard trustedKey.isValidSignature(envelope.signature, for: domain + envelope.payload) else {
            throw Failure.invalidSignature
        }
        guard envelope.payload == publicPayload else { throw Failure.unsupportedCard }
        return envelope.payload
    }
}
