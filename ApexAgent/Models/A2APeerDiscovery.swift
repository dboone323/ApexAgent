import CryptoKit
import Foundation
import Network
import Observation
import os

@Observable
@MainActor
public final class A2APeerDiscovery {
    public static let shared = A2APeerDiscovery()
    
    public struct DiscoveredPeer: Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let endpoint: NWEndpoint
        public let discoveredAt: Date
    }
    
    public private(set) var discoveredPeers: [DiscoveredPeer] = []
    public private(set) var isAdvertising: Bool = false
    public private(set) var isBrowsing: Bool = false
    
    private var browser: NWBrowser?
    private var advertiser: NWListener?
    
    // Start advertising this node and browsing for peers
    public func startDiscovery(serviceName: String) throws {
        guard !isAdvertising && !isBrowsing else { return }
        
        // Start Browsing
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_apex-a2a._tcp", domain: nil)
        browser = NWBrowser(for: descriptor, using: .tcp)
        
        browser?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    self?.isBrowsing = true
                case .failed(let error):
                    AppLog.error(.a2a, "Browser failed with \(error)")
                    self?.isBrowsing = false
                case .cancelled:
                    self?.isBrowsing = false
                default:
                    break
                }
            }
        }
        
        browser?.browseResultsChangedHandler = { [weak self] _, changes in
            Task { @MainActor in
                guard let self = self else { return }
                for change in changes {
                    switch change {
                    case .added(let result):
                        let newPeer = DiscoveredPeer(
                            id: UUID(),
                            name: result.endpoint.debugDescription, // Ideally extract name from endpoint
                            endpoint: result.endpoint,
                            discoveredAt: Date()
                        )
                        self.discoveredPeers.append(newPeer)
                    case .removed(let result):
                        self.discoveredPeers.removeAll { $0.endpoint == result.endpoint }
                    default:
                        break
                    }
                }
            }
        }
        
        browser?.start(queue: .main)
        
        // Start Advertising
        let parameters = NWParameters.tcp
        let name = NWListener.Service(name: serviceName, type: "_apex-a2a._tcp")
            let listener = try NWListener(using: parameters)
            listener.service = name

            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        self?.isAdvertising = true
                    case .failed(let error):
                        AppLog.error(.a2a, "Advertiser failed with \(error)")
                        self?.isAdvertising = false
                    case .cancelled:
                        self?.isAdvertising = false
                    default:
                        break
                    }
                }
            }

            listener.start(queue: .main)
            self.advertiser = listener
    }
    
    // Stop all discovery
    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
        
        advertiser?.cancel()
        advertiser = nil
        isAdvertising = false
        
        discoveredPeers.removeAll()
    }
    
    // Fetch agent card from a discovered peer
    public func fetchAgentCard(from peer: DiscoveredPeer) async -> A2AAgentCard? {
        let endpoint = peer.endpoint
        // Extract host/port if possible, for simplicity use a direct connection
        let connection = NWConnection(to: endpoint, using: .tcp)
        
        return await withCheckedContinuation { continuation in
            let resumedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
            let resumeOnce: @Sendable (A2AAgentCard?) -> Void = { card in
                let alreadyResumed = resumedLock.withLock { isResumed in
                    let prev = isResumed
                    isResumed = true
                    return prev
                }
                if !alreadyResumed {
                    continuation.resume(returning: card)
                }
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let request = "GET /.well-known/agent.json HTTP/1.0\r\n\r\n"
                    connection.send(content: Data(request.utf8), completion: .contentProcessed({ error in
                        if error != nil {
                            connection.cancel()
                            resumeOnce(nil)
                            return
                        }
                        
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                            if let data = data, let responseString = String(data: data, encoding: .utf8) {
                                let components = responseString.components(separatedBy: "\r\n\r\n")
                                if components.count >= 2, let bodyData = components[1].data(using: .utf8) {
                                    let decoder = JSONDecoder()
                                    let card = try? decoder.decode(A2AAgentCard.self, from: bodyData)
                                    resumeOnce(card)
                                } else {
                                    resumeOnce(nil)
                                }
                            } else {
                                resumeOnce(nil)
                            }
                            connection.cancel()
                        }
                    }))
                case .failed, .cancelled:
                    resumeOnce(nil)
                default:
                    break
                }
            }
            
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        }
    }

    /// Fetch and verify a signed LAN A2A Agent Card from a discovered peer.
    /// Requires an independently trusted Ed25519 public key; fails closed on
    /// non-200 responses, malformed envelopes, tampered payloads, or wrong keys.
    public func fetchSignedAgentCard(
        from peer: DiscoveredPeer,
        trustedKey: Curve25519.Signing.PublicKey
    ) async -> Result<A2AAgentCard, SignedA2AAgentCard.Failure> {
        let connection = NWConnection(to: peer.endpoint, using: .tcp)

        return await withCheckedContinuation { continuation in
            let resumedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
            let resumeOnce: @Sendable (Result<A2AAgentCard, SignedA2AAgentCard.Failure>) -> Void = { result in
                let alreadyResumed = resumedLock.withLock { isResumed in
                    let prev = isResumed
                    isResumed = true
                    return prev
                }
                if !alreadyResumed {
                    continuation.resume(returning: result)
                }
            }

            @Sendable func contentLength(from headerText: String) -> Int? {
                for line in headerText.components(separatedBy: "\r\n").dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2,
                       parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                       let length = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
                        return length
                    }
                }
                return nil
            }

            @Sendable func parseAndResume(buffer: Data) {
                guard let separator = buffer.range(of: Data([13, 10, 13, 10])) else {
                    resumeOnce(.failure(.malformedEnvelope))
                    return
                }
                let headerData = buffer.subdata(in: 0..<separator.lowerBound)
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let statusLine = headerText.components(separatedBy: "\r\n").first ?? ""
                if statusLine.contains(" 503 ") {
                    resumeOnce(.failure(.signingKeyUnavailable))
                    return
                }
                guard statusLine.contains(" 200 ") else {
                    resumeOnce(.failure(.malformedEnvelope))
                    return
                }
                var bodyData = buffer.subdata(in: separator.upperBound..<buffer.endIndex)
                if let expectedLength = contentLength(from: headerText), bodyData.count > expectedLength {
                    bodyData = bodyData.prefix(expectedLength)
                }
                do {
                    let card = try SignedA2AAgentCard.verify(bodyData, trustedKey: trustedKey)
                    resumeOnce(.success(card))
                } catch let failure as SignedA2AAgentCard.Failure {
                    resumeOnce(.failure(failure))
                } catch {
                    resumeOnce(.failure(.malformedEnvelope))
                }
            }

            @Sendable func hasCompleteHttpBody(_ buffer: Data) -> Bool {
                guard let separator = buffer.range(of: Data([13, 10, 13, 10])) else {
                    return false
                }
                let headerData = buffer.subdata(in: 0..<separator.lowerBound)
                guard let headerText = String(data: headerData, encoding: .utf8),
                      let length = contentLength(from: headerText) else {
                    return false
                }
                return buffer.count - separator.upperBound >= length
            }

            @Sendable func readAll(accumulated: Data) {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    var buffer = accumulated
                    if let data = data {
                        buffer.append(data)
                    }
                    if hasCompleteHttpBody(buffer) || error != nil || isComplete || buffer.count > 65536 {
                        connection.cancel()
                        parseAndResume(buffer: buffer)
                        return
                    }
                    readAll(accumulated: buffer)
                }
            }

            let fetchQueue = DispatchQueue(label: "com.apexagent.a2a.fetch")
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let request = "GET \(SignedA2AAgentCard.wellKnownPath) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(request.utf8), completion: .contentProcessed({ error in
                        if error != nil {
                            connection.cancel()
                            resumeOnce(.failure(.malformedEnvelope))
                            return
                        }
                        readAll(accumulated: Data())
                    }))
                case .failed, .cancelled:
                    resumeOnce(.failure(.malformedEnvelope))
                default:
                    break
                }
            }

            connection.start(queue: fetchQueue)
        }
    }

    // MARK: - Peer Management & Formatting

    public func clearPeers() {
        discoveredPeers.removeAll()
    }

    public func pruneStalePeers(olderThan seconds: TimeInterval = 300) {
        let cutoff = Date().addingTimeInterval(-seconds)
        discoveredPeers.removeAll { $0.discoveredAt < cutoff }
    }

    public func formatPeersTable() -> String {
        guard !discoveredPeers.isEmpty else {
            return "No active A2A network peers discovered on local Bonjour mesh."
        }

        var md = "### 📡 Discovered A2A Network Peers (\(discoveredPeers.count) online)\n\n"
        md += "| Peer Name | Endpoint | Discovered At |\n"
        md += "|---|---|---|\n"

        for peer in discoveredPeers {
            let safeName = peer.name.replacingOccurrences(of: "|", with: "\\|")
            let safeEndpoint = "\(peer.endpoint)".replacingOccurrences(of: "|", with: "\\|")
            md += "| **\(safeName)** | `\(safeEndpoint)` | `\(peer.discoveredAt)` |\n"
        }
        return md
    }

}

extension A2APeerDiscovery {
    /// Pure duplicate filter: removes exact-duplicate endpoints from any peer
    /// list, keeping the most recent record per endpoint. The caller owns
    /// mutation (`discoveredPeers` is `private(set)`); use with `clearPeers()`
    /// + re-add, or on a snapshot copy.
    public static func deduplicatedPeers(_ peers: [DiscoveredPeer]) -> [DiscoveredPeer] {
        var seen: Set<String> = []
        var unique: [DiscoveredPeer] = []
        for peer in peers.sorted(by: { $0.discoveredAt > $1.discoveredAt }) {
            let key = "\(peer.endpoint)"
            if seen.insert(key).inserted {
                unique.append(peer)
            }
        }
        return unique.sorted(by: { $0.discoveredAt < $1.discoveredAt })
    }
}
