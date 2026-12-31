import Foundation
import Security

enum GitHubConnectorError: LocalizedError {
    case setup, disabled, notConnected, expired, authorization, refused, unavailable, keychain, keychainDisabled

    var errorDescription: String? {
        switch self {
        case .setup: "Enter a GitHub App client ID and one owner/repository."
        case .disabled: "GitHub is disabled in this Space."
        case .notConnected: "Connect a GitHub App in this Space first."
        case .expired: "Authorization expired. Reconnect the GitHub App."
        case .authorization: "GitHub did not authorize this connection."
        case .refused: "GitHub refused access, or the selected repository or issue changed."
        case .unavailable: "GitHub is unavailable. Check the connection before trying again."
        case .keychain: "This Space’s GitHub credential could not be accessed in Keychain."
        case .keychainDisabled: "Keychain access is off in Settings → API Credentials (Keychain). Enable it to use GitHub."
        }
    }
}

struct GitHubRepository: Codable, Equatable, Sendable {
    let owner: String
    let name: String

    init(_ text: String) throws {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9-]{0,38}/#) != nil,
              parts[1].wholeMatch(of: #/[A-Za-z0-9_.-]{1,100}/#) != nil,
              parts[1] != ".", parts[1] != ".." else { throw GitHubConnectorError.setup }
        owner = String(parts[0]).lowercased()
        name = String(parts[1]).lowercased()
    }

    var fullName: String { owner + "/" + name }
}

struct GitHubIssuePreview: Decodable, Sendable {
    let number: Int
    let title: String
    let state: String
    private let pull_request: PullRequest?
    private struct PullRequest: Decodable {}
    var isPullRequest: Bool { pull_request != nil }
}

private struct GitHubSpaceGrant: Codable {
    let repository: GitHubRepository
    let repositoryID: Int64
    let accessToken: String
    let expiry: Date
    var enabled: Bool
    var revision = UUID()
}

private struct GitHubSpaceKeychain: Sendable {
    static let service = "com.apexagent.connectors.github.workspace.v1"

    let enabledOverride: Bool?

    init(enabledOverride: Bool? = nil) {
        self.enabledOverride = enabledOverride
    }

    /// Production reads the opt-in live so Settings changes apply to both reads and
    /// writes without recreating the shared connector. Tests may inject an override.
    var effectiveEnabled: Bool { enabledOverride ?? KeychainOptIn.effectiveIsEnabled }

    func query(_ spaceID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: spaceID.uuidString.lowercased(),
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]
    }

    func load(_ spaceID: UUID) throws -> GitHubSpaceGrant? {
        guard effectiveEnabled else { throw GitHubConnectorError.keychainDisabled }
        var q = query(spaceID)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let grant = try? JSONDecoder().decode(GitHubSpaceGrant.self, from: data) else {
            throw GitHubConnectorError.keychain
        }
        return grant
    }

    func save(_ grant: GitHubSpaceGrant, for spaceID: UUID) throws {
        guard effectiveEnabled else { throw GitHubConnectorError.keychainDisabled }
        let data = try JSONEncoder().encode(grant)
        let q = query(spaceID)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = q
            item.removeValue(forKey: kSecUseAuthenticationUI as String)
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GitHubConnectorError.keychain }
    }

    func remove(_ spaceID: UUID) throws {
        guard effectiveEnabled else { throw GitHubConnectorError.keychainDisabled }
        let status = SecItemDelete(query(spaceID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GitHubConnectorError.keychain }
    }
}

private final class GitHubConnectorRejectRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Owner-operated, single-repository connector. No model tool, gh CLI, owner-token fallback,
/// refresh token, arbitrary URL, or token-bearing response leaves this service.
actor GitHubSpaceConnector {
    static let shared = GitHubSpaceConnector()
    static let verificationURL = URL(string: "https://github.com/login/device")!

    struct Status: Sendable, Equatable {
        let repository: String
        let enabled: Bool
        let expired: Bool
    }

    struct DeviceCode: Sendable {
        let attempt: UUID
        let userCode: String
    }

    private struct Pending {
        let attempt: UUID
        let code: String
        let clientID: String
        let repository: GitHubRepository
        let deadline: ContinuousClock.Instant
        let interval: Int
    }

    private struct DeviceReply: Decodable {
        let device_code: String
        let user_code: String
        let verification_uri: URL
        let expires_in: Int
        let interval: Int
    }

    private struct TokenReply: Decodable {
        let access_token: String?
        let token_type: String?
        let expires_in: Int?
        let error: String?
    }

    private struct RepositoryReply: Decodable {
        let id: Int64
        let full_name: String
    }

    private struct InstallationList: Decodable {
        struct Installation: Decodable {
            struct Account: Decodable { let login: String }
            let id: Int64
            let account: Account?
            let repository_selection: String
        }
        let installations: [Installation]
    }

    private struct InstallationRepositories: Decodable {
        let total_count: Int
        let repositories: [RepositoryReply]
    }

    private struct CommentReply: Decodable { let id: Int64 }

    private let vault: GitHubSpaceKeychain
    private let session: URLSession
    private let loginBase: URL
    private let apiBase: URL
    private var attempts: [UUID: UUID] = [:]
    private var pending: [UUID: Pending] = [:]

    private init(login: URL = URL(string: "https://github.com")!,
                 api: URL = URL(string: "https://api.github.com")!,
                 keychainEnabled: Bool? = nil) {
        self.vault = GitHubSpaceKeychain(enabledOverride: keychainEnabled)
        loginBase = login
        apiBase = api
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: GitHubConnectorRejectRedirect(), delegateQueue: nil)
    }

    #if DEBUG
    /// A real port-zero loopback HTTP server can exercise the production wire flow with synthetic authorization.
    static func loopbackFixture(port: UInt16, keychainEnabled: Bool? = nil) -> GitHubSpaceConnector {
        let origin = URL(string: "http://127.0.0.1:\(port)")!
        // nil keeps the production live opt-in; tests can inject true/false.
        return GitHubSpaceConnector(login: origin, api: origin, keychainEnabled: keychainEnabled)
    }
    #endif

    func status(in space: UUID) throws -> Status? {
        try vault.load(space).map { Status(repository: $0.repository.fullName, enabled: $0.enabled, expired: $0.expiry <= Date()) }
    }

    func setEnabled(_ enabled: Bool, in space: UUID) throws {
        guard var grant = try vault.load(space) else { throw GitHubConnectorError.notConnected }
        if enabled && grant.expiry <= Date() { throw GitHubConnectorError.expired }
        grant.enabled = enabled
        grant.revision = UUID()
        try vault.save(grant, for: space)
    }

    func forget(in space: UUID) throws {
        attempts.removeValue(forKey: space)
        pending.removeValue(forKey: space)
        try vault.remove(space)
    }

    func begin(in space: UUID, clientID: String, repository: GitHubRepository) async throws -> DeviceCode {
        guard vault.effectiveEnabled else { throw GitHubConnectorError.keychainDisabled }
        // GitHub App IDs include undotted IDs and dotted forms such as Iv1.<id>.
        guard (8...100).contains(clientID.utf8.count),
              clientID.wholeMatch(of: #/[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)?/#) != nil else {
            throw GitHubConnectorError.setup
        }
        let attempt = UUID()
        attempts[space] = attempt
        pending.removeValue(forKey: space)
        do {
            let reply: DeviceReply = try await exchange(
                path: "login/device/code", parameters: [("client_id", clientID)]
            )
            try Task.checkCancellation()
            guard attempts[space] == attempt, reply.verification_uri == Self.verificationURL,
                  (1...1800).contains(reply.expires_in), (1...120).contains(reply.interval),
                  reply.user_code.wholeMatch(of: #/[A-Z0-9-]{4,24}/#) != nil,
                  reply.device_code.wholeMatch(of: #/[A-Za-z0-9_-]{8,256}/#) != nil else {
                throw GitHubConnectorError.authorization
            }
            pending[space] = Pending(attempt: attempt, code: reply.device_code, clientID: clientID,
                                     repository: repository, deadline: .now + .seconds(reply.expires_in),
                                     interval: max(5, reply.interval))
            return DeviceCode(attempt: attempt, userCode: reply.user_code)
        } catch {
            cancel(attempt, in: space)
            throw error
        }
    }

    func cancel(_ attempt: UUID, in space: UUID) {
        guard attempts[space] == attempt else { return }
        attempts.removeValue(forKey: space)
        pending.removeValue(forKey: space)
    }

    func finish(_ attempt: UUID, in space: UUID) async throws {
        guard let p = pending[space], p.attempt == attempt, attempts[space] == attempt else {
            throw GitHubConnectorError.authorization
        }
        pending.removeValue(forKey: space)
        defer { cancel(attempt, in: space) }
        var interval = p.interval
        while ContinuousClock.now + .seconds(interval) < p.deadline {
            try await Task.sleep(for: .seconds(interval))
            guard attempts[space] == attempt else { throw CancellationError() }
            let reply: TokenReply = try await exchange(path: "login/oauth/access_token", parameters: [
                ("client_id", p.clientID), ("device_code", p.code), ("grant_type", "urn:ietf:params:oauth:grant-type:device_code")
            ])
            switch reply.error {
            case "authorization_pending": continue
            case "slow_down": interval += 5; continue
            case nil: break
            default: throw GitHubConnectorError.authorization
            }
            guard let token = reply.access_token, token.wholeMatch(of: #/ghu_[A-Za-z0-9_]{12,256}/#) != nil,
                  reply.token_type?.lowercased() == "bearer", let seconds = reply.expires_in,
                  (1...28800).contains(seconds), ContinuousClock.now < p.deadline else {
                throw GitHubConnectorError.authorization
            }
            let expiry = Date().addingTimeInterval(Double(seconds))
            let repository = try await installedRepository(p.repository, token: token)
            try Task.checkCancellation()
            guard attempts[space] == attempt else { throw CancellationError() }
            try vault.save(.init(repository: p.repository, repositoryID: repository.id,
                                 accessToken: token, expiry: expiry, enabled: false), for: space)
            return
        }
        throw GitHubConnectorError.expired
    }

    func readIssue(_ number: Int, in space: UUID) async throws -> GitHubIssuePreview {
        guard number > 0 else { throw GitHubConnectorError.setup }
        let grant = try await checkedGrant(in: space)
        let preview = try await issue(number, grant: grant)
        try checkStillEnabled(grant, in: space)
        return preview
    }

    /// Only invoked by the operator’s explicit confirmation on the exact Space/repo/issue/comment.
    func postComment(_ body: String, issue number: Int, expectedRepository: String, in space: UUID) async throws {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard number > 0, !text.isEmpty, text.utf8.count <= 4000 else { throw GitHubConnectorError.setup }
        let grant = try await checkedGrant(in: space)
        guard grant.repository.fullName == expectedRepository else { throw GitHubConnectorError.refused }
        _ = try await issue(number, grant: grant)
        try Task.checkCancellation()
        try checkStillEnabled(grant, in: space)
        var request = apiRequest("repos/\(grant.repository.fullName)/issues/\(number)/comments", token: grant.accessToken)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["body": text])
        let reply: CommentReply = try await send(request, success: 201)
        guard reply.id > 0 else { throw GitHubConnectorError.unavailable }
    }

    private func enabledGrant(in space: UUID) throws -> GitHubSpaceGrant {
        guard let grant = try vault.load(space) else { throw GitHubConnectorError.notConnected }
        guard grant.enabled else { throw GitHubConnectorError.disabled }
        guard grant.expiry > Date() else { throw GitHubConnectorError.expired }
        return grant
    }

    private func checkStillEnabled(_ previous: GitHubSpaceGrant, in space: UUID) throws {
        let now = try enabledGrant(in: space)
        guard now.repositoryID == previous.repositoryID, now.repository == previous.repository,
              now.revision == previous.revision else {
            throw GitHubConnectorError.refused
        }
    }

    private func checkedGrant(in space: UUID) async throws -> GitHubSpaceGrant {
        let grant = try enabledGrant(in: space)
        let repository = try await checkedRepository(grant.repository, token: grant.accessToken)
        guard repository.id == grant.repositoryID else { throw GitHubConnectorError.refused }
        try Task.checkCancellation()
        try checkStillEnabled(grant, in: space)
        return grant
    }

    private func installedRepository(_ repo: GitHubRepository, token: String) async throws -> RepositoryReply {
        let list: InstallationList = try await send(
            apiRequest("user/installations", token: token, pageSize: 100), success: 200
        )
        let matches = list.installations.filter {
            $0.account?.login.lowercased() == repo.owner && $0.repository_selection == "selected" && $0.id > 0
        }
        guard matches.count == 1, let install = matches.first else { throw GitHubConnectorError.refused }
        let repos: InstallationRepositories = try await send(
            apiRequest("user/installations/\(install.id)/repositories", token: token, pageSize: 2), success: 200
        )
        guard repos.total_count == 1, repos.repositories.count == 1, let selected = repos.repositories.first,
              selected.id > 0, selected.full_name.lowercased() == repo.fullName else {
            throw GitHubConnectorError.refused
        }
        return selected
    }

    private func checkedRepository(_ repo: GitHubRepository, token: String) async throws -> RepositoryReply {
        let reply: RepositoryReply = try await send(apiRequest("repos/" + repo.fullName, token: token), success: 200)
        guard reply.id > 0, reply.full_name.lowercased() == repo.fullName else { throw GitHubConnectorError.refused }
        return reply
    }

    private func issue(_ number: Int, grant: GitHubSpaceGrant) async throws -> GitHubIssuePreview {
        let reply: GitHubIssuePreview = try await send(
            apiRequest("repos/\(grant.repository.fullName)/issues/\(number)", token: grant.accessToken), success: 200
        )
        guard reply.number == number, !reply.isPullRequest else { throw GitHubConnectorError.refused }
        return reply
    }

    private func apiRequest(_ path: String, token: String, pageSize: Int? = nil) -> URLRequest {
        var url = apiBase.appending(path: path)
        if let pageSize { url.append(queryItems: [URLQueryItem(name: "per_page", value: String(pageSize))]) }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    private func exchange<T: Decodable>(path: String, parameters: [(String, String)]) async throws -> T {
        var request = URLRequest(url: loginBase.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(parameters.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }.joined(separator: "&").utf8)
        return try await send(request, success: 200)
    }

    private func send<T: Decodable>(_ request: URLRequest, success: Int) async throws -> T {
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            try Task.checkCancellation()
            throw GitHubConnectorError.unavailable
        }
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw GitHubConnectorError.refused
        }
        guard http.statusCode == success else {
            if http.statusCode == 401 { throw GitHubConnectorError.expired }
            throw GitHubConnectorError.refused
        }
        guard data.count <= 512_000, let decoded = try? JSONDecoder().decode(T.self, from: data) else {
            throw GitHubConnectorError.unavailable
        }
        return decoded
    }
}
