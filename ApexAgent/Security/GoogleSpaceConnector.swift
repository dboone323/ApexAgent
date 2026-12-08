import CryptoKit
import Foundation
import Network
import Security

enum GoogleConnectorError: LocalizedError, Equatable {
    case configuration, authorization, unavailable, disabled, expired, keychain

    var errorDescription: String? {
        switch self {
        case .configuration: "Enter a Google Desktop OAuth client ID and client secret."
        case .authorization: "Google authorization was not completed or did not grant just calendar-list access."
        case .unavailable: "The Google connection is unavailable."
        case .disabled: "Google Calendar reads are disabled in this Space."
        case .expired: "Google authorization expired. Reconnect Google in this Space."
        case .keychain: "The Google credential for this Space could not be accessed in Keychain."
        }
    }
}

/// Fixed Google destinations, one read-only scope, no refresh or model tools.
actor GoogleSpaceConnector {
    static let shared = GoogleSpaceConnector()
    static let scope = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"

    struct Client: Sendable {
        let id: String
        let secret: String

        init(id: String, secret: String) throws {
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedID.wholeMatch(of: #/[A-Za-z0-9_-]{1,128}\.apps\.googleusercontent\.com/#) != nil,
                  trimmedSecret.wholeMatch(of: #/[A-Za-z0-9_-]{1,256}/#) != nil else {
                throw GoogleConnectorError.configuration
            }
            self.id = trimmedID
            self.secret = trimmedSecret
        }
    }

    struct Authorization: Sendable {
        let state: String
        let verifier: String

        init() throws {
            state = try Self.random()
            verifier = try Self.random()
        }

        private static func random() throws -> String {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw GoogleConnectorError.authorization
            }
            return Self.base64URL(Data(bytes))
        }

        private static func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }

        func url(client: Client, loopback: URL) -> URL {
            var parts = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
            parts.queryItems = [
                .init(name: "client_id", value: client.id), .init(name: "redirect_uri", value: loopback.absoluteString),
                .init(name: "response_type", value: "code"), .init(name: "scope", value: GoogleSpaceConnector.scope),
                .init(name: "state", value: state), .init(name: "code_challenge", value: challenge),
                .init(name: "code_challenge_method", value: "S256")
            ]
            return parts.url!
        }
    }

    struct Status: Equatable, Sendable {
        let enabled: Bool
        let expired: Bool
    }

    struct Calendar: Decodable, Sendable, Identifiable {
        let id: String
        let summary: String
    }

    private struct CalendarList: Decodable {
        let items: [Calendar]?
    }

    private struct Token: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let scope: String
    }

    private struct Grant: Codable {
        let token: String
        let expiry: Date
        var enabled = false
        var revision = UUID()
    }

    private let tokenURL: URL
    private let calendarURL: URL
    private let session: URLSession
    private var enrollment = [UUID: UUID]()

    private init(tokenURL: URL = URL(string: "https://oauth2.googleapis.com/token")!,
                 calendarURL: URL = URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")!) {
        self.tokenURL = tokenURL
        self.calendarURL = calendarURL
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: GoogleConnectorNoRedirect(), delegateQueue: nil)
    }

    #if DEBUG
    static func loopbackFixture(port: Int) -> GoogleSpaceConnector {
        let origin = URL(string: "http://127.0.0.1:\(port)")!
        return GoogleSpaceConnector(tokenURL: origin.appendingPathComponent("token"),
                                    calendarURL: origin.appendingPathComponent("calendar/v3/users/me/calendarList"))
    }
    #endif

    func status(in space: UUID) throws -> Status? {
        try load(space).map { Status(enabled: $0.enabled, expired: $0.expiry <= Date()) }
    }

    func setEnabled(_ enabled: Bool, in space: UUID) throws {
        guard var grant = try load(space) else { throw GoogleConnectorError.disabled }
        if enabled && grant.expiry <= Date() { throw GoogleConnectorError.expired }
        grant.enabled = enabled
        grant.revision = UUID()
        try save(grant, in: space)
    }

    func forget(in space: UUID) throws {
        enrollment.removeValue(forKey: space)
        let status = SecItemDelete(query(space) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GoogleConnectorError.keychain }
    }

    func connect(_ code: String, authorization: Authorization, client: Client, redirect: URL, in space: UUID) async throws {
        let attempt = UUID()
        enrollment[space] = attempt
        defer { if enrollment[space] == attempt { enrollment.removeValue(forKey: space) } }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = [
            ("code", code), ("client_id", client.id), ("client_secret", client.secret),
            ("redirect_uri", redirect.absoluteString), ("grant_type", "authorization_code"),
            ("code_verifier", authorization.verifier)
        ]
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.map {
            $0.0 + "=" + ($0.1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }.joined(separator: "&").utf8)
        let token: Token = try await send(request)
        guard token.scope.split(whereSeparator: \.isWhitespace).map(String.init) == [Self.scope],
              token.token_type.lowercased() == "bearer", (1...86_400).contains(token.expires_in),
              token.access_token.wholeMatch(of: #/[A-Za-z0-9._~+\/=\-]{1,8192}/#) != nil,
              enrollment[space] == attempt else { throw GoogleConnectorError.authorization }
        try Task.checkCancellation()
        try save(Grant(token: token.access_token, expiry: Date().addingTimeInterval(Double(token.expires_in))), in: space)
    }

    func calendars(in space: UUID) async throws -> [Calendar] {
        guard let grant = try load(space), grant.enabled else { throw GoogleConnectorError.disabled }
        guard grant.expiry > Date() else { throw GoogleConnectorError.expired }
        var parts = URLComponents(url: calendarURL, resolvingAgainstBaseURL: false)!
        parts.queryItems = [.init(name: "maxResults", value: "25"), .init(name: "fields", value: "items(id,summary)")]
        var request = URLRequest(url: parts.url!)
        request.setValue("Bearer " + grant.token, forHTTPHeaderField: "Authorization")
        let reply: CalendarList = try await send(request)
        try Task.checkCancellation()
        guard let current = try load(space), current.enabled, current.revision == grant.revision else {
            throw GoogleConnectorError.disabled
        }
        guard current.expiry > Date() else { throw GoogleConnectorError.expired }
        return Array((reply.items ?? []).prefix(25))
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch { try Task.checkCancellation(); throw GoogleConnectorError.unavailable }
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw GoogleConnectorError.unavailable }
        if http.statusCode == 401 && request.httpMethod != "POST" { throw GoogleConnectorError.expired }
        guard http.statusCode == 200, data.count <= 128_000,
              let reply = try? JSONDecoder().decode(T.self, from: data) else { throw GoogleConnectorError.authorization }
        return reply
    }

    private func query(_ space: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.apexagent.connectors.google-calendar.workspace.v1",
            kSecAttrAccount as String: space.uuidString.lowercased(),
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]
    }

    private func load(_ space: UUID) throws -> Grant? {
        var q = query(space)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let grant = try? JSONDecoder().decode(Grant.self, from: data) else { throw GoogleConnectorError.keychain }
        return grant
    }

    private func save(_ grant: Grant, in space: UUID) throws {
        let data = try JSONEncoder().encode(grant)
        var q = query(space)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            q.removeValue(forKey: kSecUseAuthenticationUI as String)
            q[kSecValueData as String] = data
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GoogleConnectorError.keychain }
    }
}

private final class GoogleConnectorNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One ephemeral IPv4 loopback listener per user-initiated attempt. A request
/// without the matching state cannot end the attempt or provide an OAuth code.
@MainActor
final class GoogleOAuthLoopback {
    enum Event {
        case ready(URL), code(String)
    }

    let events: AsyncThrowingStream<Event, Error>
    private let output: AsyncThrowingStream<Event, Error>.Continuation
    private let listener: NWListener
    private let expectedState: String
    private var endpoint: URL?
    private var active: NWConnection?
    private var expiry: Task<Void, Never>?
    private var requestTimeout: Task<Void, Never>?

    init(state: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        expectedState = state
        (events, output) = AsyncThrowingStream.makeStream(of: Event.self, bufferingPolicy: .bufferingOldest(2))
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    guard self.endpoint == nil, let port = self.listener.port, port.rawValue > 0 else { return }
                    let url = URL(string: "http://127.0.0.1:\(port.rawValue)/oauth/google")!
                    self.endpoint = url
                    self.output.yield(.ready(url))
                case .failed, .cancelled:
                    self.stop()
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.endpoint != nil, self.active == nil else { connection.cancel(); return }
                self.active = connection
                connection.start(queue: .main)
                self.requestTimeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    self?.close(connection)
                }
                self.receive(connection, accumulated: Data())
            }
        }
        listener.start(queue: .main)
        expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.stop()
        }
    }

    func stop() {
        listener.cancel()
        endpoint = nil
        expiry?.cancel()
        requestTimeout?.cancel()
        active?.cancel()
        active = nil
        output.finish(throwing: GoogleConnectorError.authorization)
    }

    private func close(_ connection: NWConnection) {
        connection.cancel()
        if active === connection {
            active = nil
            requestTimeout?.cancel()
            requestTimeout = nil
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.active === connection else { connection.cancel(); return }
                var request = accumulated
                if let data { request.append(data) }
                if request.count > 8192 || error != nil {
                    self.close(connection)
                } else if request.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.respond(connection, request: String(decoding: request, as: UTF8.self))
                } else if complete {
                    self.close(connection)
                } else {
                    self.receive(connection, accumulated: request)
                }
            }
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        let header = request.components(separatedBy: "\r\n\r\n")[0].components(separatedBy: "\r\n")
        let words = header[0].split(separator: " ")
        let hosts = header.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        let target = words.count == 3 && words[0] == "GET" && words[1].hasPrefix("/oauth/google?")
            ? URLComponents(string: String(words[1])) : nil
        let items = target?.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        let codes = items.filter { $0.name == "code" }
        let host = endpoint?.port.map { "127.0.0.1:\($0)" }
        let matched = target?.path == "/oauth/google" && hosts.count == 1 && host != nil &&
            hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == host &&
            states.count == 1 && states[0].value == expectedState
        let code = matched && codes.count == 1 && !items.contains(where: { $0.name == "error" })
            ? codes[0].value.flatMap { $0.isEmpty ? nil : $0 } : nil
        let status = code == nil ? "400 Bad Request" : "200 OK"
        let body = code == nil ? "Google authorization was not accepted." : "Authorization received. Return to ApexAgent."
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        if matched {
            active = nil
            requestTimeout?.cancel()
            if let code {
                output.yield(.code(code))
                output.finish()
            }
            stop()
        }
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in
                if let self { self.close(connection) } else { connection.cancel() }
            }
        })
    }
}
