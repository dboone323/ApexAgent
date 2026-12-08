import CryptoKit
import Foundation
import Testing
@testable import ApexAgentCore

@Suite struct GoogleSpaceConnectorTests {
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func realCallbackAndTokenExchangeKeepCalendarReadsScopedToOneSpace() async throws {
        let authorization = try GoogleSpaceConnector.Authorization()
        let listener = try GoogleOAuthLoopback(state: authorization.state)
        defer { listener.stop() }
        var events = listener.events.makeAsyncIterator()
        let first = try await events.next()
        guard case .ready(let redirect) = first else { Issue.record("No loopback redirect"); return }
        #expect(redirect.host == "127.0.0.1")
        let client = try GoogleSpaceConnector.Client(id: "123-fixture.apps.googleusercontent.com", secret: "synthetic-id")
        let consent = authorization.url(client: client, loopback: redirect)
        let consentQuery = try #require(URLComponents(url: consent, resolvingAgainstBaseURL: false)?.queryItems)
        let challenge = Data(SHA256.hash(data: Data(authorization.verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(consent.host == "accounts.google.com")
        #expect(consentQuery.contains(.init(name: "scope", value: GoogleSpaceConnector.scope)))
        #expect(consentQuery.contains(.init(name: "code_challenge", value: challenge)))
        #expect(consentQuery.contains(.init(name: "code_challenge_method", value: "S256")))
        #expect(!consent.absoluteString.contains(client.secret))
        #expect(!consent.absoluteString.contains(authorization.verifier))

        func reply(_ states: [String]) async throws -> Int? {
            var url = try #require(URLComponents(url: redirect, resolvingAgainstBaseURL: false))
            url.queryItems = states.map { .init(name: "state", value: $0) } + [.init(name: "code", value: "local-code")]
            let (_, response) = try await URLSession.shared.data(from: try #require(url.url))
            return (response as? HTTPURLResponse)?.statusCode
        }
        #expect(try await reply(["wrong"]) == 400)
        #expect(try await reply([authorization.state, authorization.state]) == 400)
        #expect(try await reply([authorization.state]) == 200)
        let accepted = try await events.next()
        guard case .code(let code) = accepted else { Issue.record("No verified OAuth code"); return }

        let fixture = try await ReaderOriginFixture.start { request in
            if request.hasPrefix("POST /token "), request.contains("code=local-code"),
               request.contains("code_verifier=" + authorization.verifier),
               request.contains("client_id=" + client.id), request.contains("client_secret=" + client.secret),
               request.contains("grant_type=authorization_code") {
                return .ok("""
                    {"access_token":"local-fixture","token_type":"Bearer","expires_in":1800,"scope":"\(GoogleSpaceConnector.scope)"}
                    """)
            }
            if request.hasPrefix("GET /calendar/v3/users/me/calendarList?"), request.contains("maxResults=25"),
               request.lowercased().contains("\r\nauthorization: bearer local-fixture") {
                return .ok(#"{"items":[{"id":"synthetic","summary":"Fixture calendar"}]}"#)
            }
            return .init(status: "404 Not Found", headers: [], body: "")
        }
        defer { fixture.stop() }
        let port = try #require(URL(string: fixture.origin)?.port)
        let connector = GoogleSpaceConnector.loopbackFixture(port: port)
        let a = UUID(), b = UUID()
        do {
            try await connector.connect(code, authorization: authorization, client: client, redirect: redirect, in: a)
            let reopened = GoogleSpaceConnector.loopbackFixture(port: port)
            #expect(try await reopened.status(in: a) == .init(enabled: false, expired: false))
            #expect(try await reopened.status(in: b) == nil)
            await #expect(throws: GoogleConnectorError.disabled) { try await reopened.calendars(in: a) }
            await #expect(throws: GoogleConnectorError.disabled) { try await reopened.calendars(in: b) }
            #expect(fixture.requests.count == 1)
            try await reopened.setEnabled(true, in: a)
            #expect(try await reopened.calendars(in: a).map(\.summary) == ["Fixture calendar"])
            try await reopened.setEnabled(false, in: a)
            await #expect(throws: GoogleConnectorError.disabled) { try await reopened.calendars(in: a) }
            #expect(fixture.requests.count == 2)
            try await reopened.forget(in: a)
            #expect(try await connector.status(in: a) == nil)
        } catch {
            try await connector.forget(in: a)
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func rejectsBroaderScopeAndNeverFollowsTokenRedirect() async throws {
        let authorization = try GoogleSpaceConnector.Authorization()
        let client = try GoogleSpaceConnector.Client(id: "123-fixture.apps.googleusercontent.com", secret: "synthetic-id")
        let space = UUID()
        let redirect = try #require(URL(string: "http://127.0.0.1:5678/oauth/google"))
        let token = try await ReaderOriginFixture.start { _ in
            .ok("""
                {"access_token":"local-fixture","token_type":"Bearer","expires_in":1800,"scope":"\(GoogleSpaceConnector.scope) https://www.googleapis.com/auth/calendar"}
                """)
        }
        defer { token.stop() }
        let forwarding = try await ReaderOriginFixture.start { _ in
            .init(status: "307 Temporary Redirect", headers: ["Location: " + token.origin + "/unexpected"], body: "")
        }
        defer { forwarding.stop() }
        for origin in [token, forwarding] {
            let port = try #require(URL(string: origin.origin)?.port)
            let connector = GoogleSpaceConnector.loopbackFixture(port: port)
            do {
                await #expect(throws: GoogleConnectorError.authorization) {
                    try await connector.connect("local-code", authorization: authorization, client: client, redirect: redirect, in: space)
                }
                #expect(try await connector.status(in: space) == nil)
            } catch {
                try await connector.forget(in: space)
                throw error
            }
        }
        #expect(token.requests.count == 1)
        #expect(forwarding.requests.count == 1)
    }
}
