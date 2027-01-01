import CryptoKit
import Foundation
import Network
import AppKit

// MARK: - A2A Agent Card
public struct A2AAgentCard: Codable, Sendable {
    public let name: String
    public let description: String
    public let version: String         // e.g. "1.0.0"
    public let url: String             // e.g. "http://localhost:1338"
    public let capabilities: A2ACapabilities
    public let skills: [A2ASkill]
    public let defaultInputModes: [String]   // e.g. ["text"]
    public let defaultOutputModes: [String]  // e.g. ["text"]
    
    public struct A2ACapabilities: Codable, Sendable {
        public let streaming: Bool
        public let pushNotifications: Bool
        public let stateTransitionHistory: Bool
    }
    
    public struct A2ASkill: Codable, Sendable {
        public let id: String
        public let name: String
        public let description: String
        public let tags: [String]
        public let inputModes: [String]
        public let outputModes: [String]
    }
}

// MARK: - Signed LAN A2A Agent Card (Ed25519, domain-separated from CLI offline card)
public enum SignedA2AAgentCard {
    public enum Failure: Error, Equatable, Sendable {
        case keychainOptInDisabled
        case signingKeyUnavailable
        case malformedEnvelope
        case invalidSignature
        case malformedPayload
    }

    public struct Envelope: Codable, Sendable, Equatable {
        public let formatVersion: Int
        public let algorithm: String
        public let keyId: String
        public let payload: Data
        public let signature: Data

        public init(
            formatVersion: Int,
            algorithm: String,
            keyId: String,
            payload: Data,
            signature: Data
        ) {
            self.formatVersion = formatVersion
            self.algorithm = algorithm
            self.keyId = keyId
            self.payload = payload
            self.signature = signature
        }
    }

    public static let formatVersion = 1
    public static let algorithm = "Ed25519"
    public static let wellKnownPath = "/.well-known/agent-card.signed.json"
    private static let domain = Data("ApexAgent.LANAgentCard.v1|".utf8)
    private static let sizeLimit = 16_384

    public static func keyId(for publicKey: Curve25519.Signing.PublicKey) -> String {
        let digest = SHA256.hash(data: publicKey.rawRepresentation)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func sign(_ card: A2AAgentCard, using privateKey: Curve25519.Signing.PrivateKey) throws -> Data {
        let payloadEncoder = JSONEncoder()
        payloadEncoder.outputFormatting = [.sortedKeys]
        let payload = try payloadEncoder.encode(card)
        let signature = try privateKey.signature(for: domain + payload)
        let envelope = Envelope(
            formatVersion: formatVersion,
            algorithm: algorithm,
            keyId: keyId(for: privateKey.publicKey),
            payload: payload,
            signature: signature
        )
        let envelopeEncoder = JSONEncoder()
        envelopeEncoder.outputFormatting = [.sortedKeys]
        return try envelopeEncoder.encode(envelope)
    }

    /// Verifies a signed LAN A2A Agent Card envelope against an independently
    /// trusted Ed25519 public key. The envelope never grants trust by itself.
    public static func verify(_ wire: Data, trustedKey: Curve25519.Signing.PublicKey) throws -> A2AAgentCard {
        guard !wire.isEmpty, wire.count <= sizeLimit else {
            throw Failure.malformedEnvelope
        }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: wire)
        } catch {
            throw Failure.malformedEnvelope
        }
        guard envelope.formatVersion == formatVersion,
              envelope.algorithm == algorithm,
              envelope.signature.count == 64 else {
            throw Failure.malformedEnvelope
        }
        guard envelope.keyId == keyId(for: trustedKey),
              trustedKey.isValidSignature(envelope.signature, for: domain + envelope.payload) else {
            throw Failure.invalidSignature
        }
        do {
            return try JSONDecoder().decode(A2AAgentCard.self, from: envelope.payload)
        } catch {
            throw Failure.malformedPayload
        }
    }
}

/// Keychain-opt-in-aware storage for the LAN A2A Ed25519 signing key.
/// Always fails closed when Keychain opt-in is disabled; never falls back to
/// UserDefaults or plaintext files on disk.
public enum A2ASigningKeyStore {
    public static let keychainAccount = "a2aAgentCardSigningKey"

    static func loadExistingKey(
        backend: KeychainBackend? = nil,
        optIn: Bool? = nil
    ) -> Curve25519.Signing.PrivateKey? {
        guard KeychainManager.keychainAccessAllowed(optIn: optIn) else {
            return nil
        }
        guard let encoded = KeychainManager.get(key: keychainAccount, backend: backend, optIn: optIn),
              let raw = Data(base64Encoded: encoded),
              raw.count == 32 else {
            return nil
        }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }

    static func loadOrCreateKey(
        backend: KeychainBackend? = nil,
        optIn: Bool? = nil
    ) -> Result<Curve25519.Signing.PrivateKey, SignedA2AAgentCard.Failure> {
        guard KeychainManager.keychainAccessAllowed(optIn: optIn) else {
            return .failure(.keychainOptInDisabled)
        }
        if let existing = loadExistingKey(backend: backend, optIn: optIn) {
            return .success(existing)
        }
        let generated = Curve25519.Signing.PrivateKey()
        let encoded = generated.rawRepresentation.base64EncodedString()
        guard KeychainManager.save(key: keychainAccount, value: encoded, backend: backend, optIn: optIn) else {
            return .failure(.signingKeyUnavailable)
        }
        return .success(generated)
    }
}

// MARK: - A2A JSON-RPC Request/Response
public struct A2ARequest: Codable, Sendable {
    public let jsonrpc: String      // "2.0"
    public let id: String
    public let method: String       // "tasks/send", "tasks/get", "tasks/cancel"
    public let params: A2ATaskParams?
}

public struct A2ATaskParams: Codable, Sendable {
    public let id: String
    public let message: A2AMessage
    
    public struct A2AMessage: Codable, Sendable {
        public let role: String         // "user"
        public let parts: [A2APart]
        
        public struct A2APart: Codable, Sendable {
            public let type: String     // "text"
            public let text: String?
        }
    }
}

public struct A2AResponse: Codable, Sendable {
    public let jsonrpc: String
    public let id: String
    public let result: A2ATaskResult?
    public let error: A2AError?
    
    public struct A2ATaskResult: Codable, Sendable {
        public let id: String
        public let status: A2ATaskStatus
        public let artifacts: [A2AArtifact]
        
        public struct A2ATaskStatus: Codable, Sendable {
            public let state: String    // "completed", "failed", "working"
        }
        
        public struct A2AArtifact: Codable, Sendable {
            public let parts: [A2ATaskParams.A2AMessage.A2APart]
        }
    }
    
    public struct A2AError: Codable, Sendable {
        public let code: Int
        public let message: String
    }
}

@Observable
@MainActor
public final class A2AServer {
    public static let shared = A2AServer()
    
    public private(set) var port: UInt16
    private var listener: NWListener?
    weak var orchestrator: AgentOrchestrator?
    weak var botManager: BotManager?
    /// Optional explicit signing key provider (used by callers/tests that manage
    /// an Ed25519 key outside Keychain). When nil, falls back to
    /// `A2ASigningKeyStore.loadExistingKey(backend:optIn:)`, which fails closed
    /// when Keychain opt-in is disabled.
    public var signingKeyProvider: (@Sendable () -> Curve25519.Signing.PrivateKey?)?
    /// Optional Keychain backend and opt-in overrides for isolated testing;
    /// both default to nil (real KeychainManager and real KeychainOptIn).
    var keychainBackend: KeychainBackend?
    var keychainOptIn: Bool?
    
    public private(set) var isRunning: Bool = false
    
    public init(port: UInt16 = 1338) {
        self.port = port
    }
    
    // Start the A2A HTTP server on specified port (default 1338)
    public func start(port: UInt16? = nil) throws {
        if let customPort = port {
            self.port = customPort
        }
        guard !isRunning else { return }
        
        let tcpOptions = NWProtocolTCP.Options()
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true
        
        guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
            throw NSError(domain: "A2AServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(self.port)"])
        }
        listener = try NWListener(using: parameters, on: nwPort)
        
        listener?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    self?.isRunning = true
                    AppLog.info(.a2a, "A2AServer running on port \(self?.port ?? 1338)")
                case .failed(let error):
                    AppLog.error(.a2a, "A2AServer failed with error: \(error)")
                    self?.isRunning = false
                case .cancelled:
                    self?.isRunning = false
                default:
                    break
                }
            }
        }
        
        listener?.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        
        listener?.start(queue: .main)
        // Mark running immediately upon successful start call so sync checks pass
        isRunning = true
        // Local enrollment point: if Keychain opt-in is enabled, ensure a signing
        // key exists on start rather than enrolling from an unauthenticated remote
        // HTTP request. When opt-in is off, this fails closed with zero Keychain
        // reads or writes.
        _ = ensureSigningKeyEnrolled()
    }

    /// Local enrollment helper for the LAN A2A Ed25519 signing key.
    /// Fails closed when Keychain opt-in is disabled without reading or writing
    /// the Keychain. Returns the enrolled public key on success.
    @discardableResult
    public func ensureSigningKeyEnrolled() -> Result<Curve25519.Signing.PublicKey, SignedA2AAgentCard.Failure> {
        A2ASigningKeyStore.loadOrCreateKey(backend: keychainBackend, optIn: keychainOptIn).map(\.publicKey)
    }
    
    // Stop the server
    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isRunning = false
    }
    
    // Discovery is public. Only advertise installation-level metadata here;
    // a local bot is not an explicitly published peer capability.
    public func buildAgentCard() -> A2AAgentCard {
        return A2AAgentCard(
            name: "ApexAgent",
            description: "An instance of ApexAgent A2A node",
            version: "1.0.0",
            url: "http://localhost:\(port)",
            capabilities: A2AAgentCard.A2ACapabilities(
                streaming: false,
                pushNotifications: false,
                stateTransitionHistory: false
            ),
            skills: [],
            defaultInputModes: ["text"],
            defaultOutputModes: ["text"]
        )
    }
    
    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        
        // Read headers and body
        @Sendable func readLoop(buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error = error {
                    AppLog.error(.a2a, "A2AServer read error: \(error)")
                    connection.cancel()
                    return
                }
                
                var currentBuffer = buffer
                if let data = data {
                    currentBuffer.append(data)
                }
                
                Task {
                    if let (_, responseData) = await self.processHttpBuffer(currentBuffer) {
                        connection.send(content: responseData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed({ _ in
                            connection.cancel()
                        }))
                    } else if !isComplete {
                        readLoop(buffer: currentBuffer)
                    } else {
                        connection.cancel()
                    }
                }
            }
        }
        
        readLoop(buffer: Data())
    }
    
    nonisolated func processHttpBuffer(_ buffer: Data) async -> (Data, Data)? {
        // Look for \r\n\r\n
        guard let headerEnd = buffer.range(of: Data([13, 10, 13, 10])) else {
            return nil // Incomplete headers
        }
        
        let headerData = buffer.subdata(in: 0..<headerEnd.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return (buffer, Data("HTTP/1.0 400 Bad Request\r\n\r\n".utf8))
        }
        
        let lines = headerString.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            return (buffer, Data("HTTP/1.0 400 Bad Request\r\n\r\n".utf8))
        }
        let requestLine = firstLine.components(separatedBy: .whitespaces)
        guard requestLine.count >= 2 else {
            return (buffer, Data("HTTP/1.0 400 Bad Request\r\n\r\n".utf8))
        }
        let method = requestLine[0]
        let path = requestLine[1]
        
        let bodyStartIndex = headerEnd.upperBound
        var contentLength = 0
        var authHeader: String?
        
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                if name == "content-length" {
                    contentLength = Int(value) ?? 0
                } else if name == "authorization" {
                    authHeader = value
                }
            }
        }
        
        if buffer.count < bodyStartIndex + contentLength {
            return nil // Incomplete body
        }

        // Security check: If an A2A auth token is configured in Keychain, enforce Bearer auth on /a2a
        if path == "/a2a" {
            if let token = KeychainManager.get(key: "a2aAuthToken"), !token.isEmpty {
                let expected = "Bearer \(token)"
                if authHeader != expected {
                    let errBody = Data("{\"error\": \"Unauthorized\"}\n".utf8)
                    let errResponse = """
                    HTTP/1.1 401 Unauthorized\r
                    Content-Length: \(errBody.count)\r
                    Content-Type: application/json\r
                    Connection: close\r
                    \r
                    
                    """
                    var errFull = Data(errResponse.utf8)
                    errFull.append(errBody)
                    return (buffer, errFull)
                }
            }
        }
        
        let bodyData = buffer.subdata(in: bodyStartIndex..<bodyStartIndex + contentLength)
        let httpResponse = await self.handleHttpRequest(method: method, path: path, body: bodyData)

        var headerLines = [
            "HTTP/1.1 \(httpResponse.status)",
            "Content-Length: \(httpResponse.body.count)",
            "Content-Type: application/json"
        ]
        for (name, value) in httpResponse.headers {
            headerLines.append("\(name): \(value)")
        }
        headerLines.append("Connection: close")
        let responseString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"

        var fullResponse = Data(responseString.utf8)
        fullResponse.append(httpResponse.body)

        return (buffer, fullResponse)
    }

    private struct HttpResponse: Sendable {
        let status: String
        let headers: [(String, String)]
        let body: Data

        static func ok(_ body: Data, headers: [(String, String)] = []) -> HttpResponse {
            HttpResponse(status: "200 OK", headers: headers, body: body)
        }
    }

    // Handle incoming A2A requests
    private func handleHttpRequest(method: String, path: String, body: Data) async -> HttpResponse {
        if method == "GET" && (path == "/health" || path == "/api/status") {
            let botCount = botManager?.allBots.count ?? 0
            let payload: [String: Any] = [
                "status": "healthy",
                "service": "ApexAgent A2A Node",
                "port": port,
                "running": isRunning,
                "activeBotsCount": botCount
            ]
            if let d = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                return .ok(d)
            }
            return .ok(Data("{\"status\":\"healthy\"}".utf8))
        }

        if method == "GET" && path == "/.well-known/agent.json" {
            let card = buildAgentCard()
            let encoder = JSONEncoder()
            return .ok((try? encoder.encode(card)) ?? Data())
        }

        if method == "GET" && path == SignedA2AAgentCard.wellKnownPath {
            let signingKey = signingKeyProvider?() ?? A2ASigningKeyStore.loadExistingKey(backend: keychainBackend, optIn: keychainOptIn)
            guard let key = signingKey else {
                let errBody = Data("{\"error\":\"signing_key_unavailable\",\"reason\":\"Keychain opt-in is disabled or no A2A signing key is configured.\"}\n".utf8)
                return HttpResponse(status: "503 Service Unavailable", headers: [], body: errBody)
            }
            let card = buildAgentCard()
            guard let envelope = try? SignedA2AAgentCard.sign(card, using: key) else {
                let errBody = Data("{\"error\":\"signing_failed\"}\n".utf8)
                return HttpResponse(status: "500 Internal Server Error", headers: [], body: errBody)
            }
            return .ok(envelope, headers: [
                ("X-Apex-Card-Algorithm", SignedA2AAgentCard.algorithm),
                ("X-Apex-Card-Key-Id", SignedA2AAgentCard.keyId(for: key.publicKey))
            ])
        }

        if method == "POST" && path == "/a2a" {
            let decoder = JSONDecoder()
            if let req = try? decoder.decode(A2ARequest.self, from: body) {
                let res = await processJsonRpc(req)
                let encoder = JSONEncoder()
                return .ok((try? encoder.encode(res)) ?? Data())
            }
            return .ok(Data())
        }

        return HttpResponse(status: "404 Not Found", headers: [], body: Data("{\"error\":\"not_found\"}\n".utf8))
    }
    
    private func processJsonRpc(_ req: A2ARequest) async -> A2AResponse {
        if req.method == "tasks/send", let params = req.params {
            let result = await handleTaskSend(params)
            return A2AResponse(jsonrpc: "2.0", id: req.id, result: result, error: nil)
        } else if req.method == "tasks/get", let params = req.params {
            let result = A2AResponse.A2ATaskResult(
                id: params.id,
                status: A2AResponse.A2ATaskResult.A2ATaskStatus(state: "completed"),
                artifacts: []
            )
            return A2AResponse(jsonrpc: "2.0", id: req.id, result: result, error: nil)
        } else {
            return A2AResponse(jsonrpc: "2.0", id: req.id, result: nil, error: A2AResponse.A2AError(code: -32601, message: "Method not found"))
        }
    }
    
    // Handle tasks/send — route to a bot and return result
        private func handleTaskSend(_ params: A2ATaskParams) async -> A2AResponse.A2ATaskResult {
        let textParts = params.message.parts.compactMap { $0.text }
        let combinedText = textParts.joined(separator: "\n")
        
        var replyText = "No bot available to handle request."
        
        if let botManager = botManager, let bot = botManager.allBots.first {
            let session = botManager.session(for: bot)
            replyText = await session.executeIsolatedTurn(prompt: combinedText) ?? "No response"
        }
        
        let artifact = A2AResponse.A2ATaskResult.A2AArtifact(parts: [
            A2ATaskParams.A2AMessage.A2APart(type: "text", text: replyText)
        ])
        
        return A2AResponse.A2ATaskResult(
            id: params.id,
            status: A2AResponse.A2ATaskResult.A2ATaskStatus(state: "completed"),
            artifacts: [artifact]
        )
    }
}

extension A2AAgentCard {
    public func formatAsMarkdown() -> String {
        var md = "### 📡 A2A Agent Card: \(name)\n\n"
        md += "- **Description**: \(description)\n"
        md += "- **Version**: `\(version)`\n"
        md += "- **Endpoint**: `\(url)`\n"
        md += "- **Capabilities**: streaming=\(capabilities.streaming ? "✅" : "⚪️"), push=\(capabilities.pushNotifications ? "✅" : "⚪️"), history=\(capabilities.stateTransitionHistory ? "✅" : "⚪️")\n"
        md += "- **Default Modes**: in=[\(defaultInputModes.joined(separator: ", "))], out=[\(defaultOutputModes.joined(separator: ", "))]\n"
        if skills.isEmpty {
            md += "\nNo skills advertised.\n"
        } else {
            md += "\n| Skill ID | Name | Description | Tags |\n"
            md += "|---|---|---|---|\n"
            for s in skills {
                let safeDesc = s.description.replacingOccurrences(of: "|", with: "\\|")
                md += "| `\(s.id)` | **\(s.name)** | \(safeDesc) | \(s.tags.joined(separator: ", ")) |\n"
            }
        }
        return md
    }
}

extension A2AResponse {
    public func formatAsMarkdown() -> String {
        var md = "### 📨 A2A JSON-RPC Response: `\(id)`\n\n"
        md += "| Field | Value |\n"
        md += "|---|---|\n"
        md += "| JSON-RPC | `\(jsonrpc)` |\n"
        if let result {
            md += "| Task ID | `\(result.id)` |\n"
            md += "| State | `\(result.status.state)` |\n"
            md += "| Artifacts | `\(result.artifacts.count)` |\n"
            for (i, art) in result.artifacts.enumerated() {
                let text = art.parts.compactMap { $0.text }.joined(separator: " / ").prefix(160)
                md += "| Artifact \(i + 1) | \(text) |\n"
            }
        }
        if let error {
            md += "| Error | `\(error.code)` \(error.message.replacingOccurrences(of: "|", with: "\\|")) |\n"
        }
        return md
    }
}
