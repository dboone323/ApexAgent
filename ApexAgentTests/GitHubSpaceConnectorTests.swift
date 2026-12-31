import Foundation
import Testing
@testable import ApexAgentCore

@Suite struct GitHubSpaceConnectorTests {
    private static func flowFixture() async throws -> ReaderOriginFixture {
        try await ReaderOriginFixture.start { request in
            let first = request.components(separatedBy: "\r\n").first ?? ""
            if first.hasPrefix("POST /login/device/code ") {
                return .ok(#"{"device_code":"fixture-device","user_code":"TEST-ABCD","verification_uri":"https://github.com/login/device","expires_in":90,"interval":5}"#)
            }
            if first.hasPrefix("POST /login/oauth/access_token ") {
                return .ok("""
                    {"access_token":"ghu_localfixtureidentifier","token_type":"bearer","expires_in":1800}
                    """)
            }
            if !request.lowercased().contains("\r\nauthorization: bearer ghu_localfixtureidentifier") {
                return .init(status: "401 Unauthorized", headers: [], body: "")
            }
            if first.hasPrefix("GET /user/installations?per_page=100 ") {
                return .ok(#"{"installations":[{"id":11,"account":{"login":"fixtures"},"repository_selection":"selected"}]}"#)
            }
            if first.hasPrefix("GET /user/installations/11/repositories?per_page=2 ") {
                return .ok(#"{"total_count":1,"repositories":[{"id":42,"full_name":"fixtures/cover"}]}"#)
            }
            if first.hasPrefix("GET /repos/fixtures/cover ") {
                return .ok(#"{"id":42,"full_name":"fixtures/cover"}"#)
            }
            if first.hasPrefix("GET /repos/fixtures/cover/issues/8 ") {
                return .ok(#"{"number":8,"title":"Synthetic issue","state":"open"}"#)
            }
            if first.hasPrefix("GET /repos/fixtures/cover/issues/9 ") {
                return .ok(#"{"number":9,"title":"Synthetic PR","state":"open","pull_request":{}}"#)
            }
            if first.hasPrefix("POST /repos/fixtures/cover/issues/8/comments ") {
                return .init(status: "201 Created", headers: [], body: #"{"id":50}"#)
            }
            return .init(status: "404 Not Found", headers: [], body: "")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func realDeviceFlowRoundTripsScopedKeychainReadAndComment() async throws {
        let sampleCredential = "ghu_" + "local-fixture-identifier".replacingOccurrences(of: "-", with: "")
        let fixture = try await ReaderOriginFixture.start { request in
            let first = request.components(separatedBy: "\r\n").first ?? ""
            if first.hasPrefix("POST /login/device/code ") {
                return .ok(#"{"device_code":"fixture-device","user_code":"TEST-ABCD","verification_uri":"https://github.com/login/device","expires_in":90,"interval":5}"#)
            }
            if first.hasPrefix("POST /login/oauth/access_token ") {
                return .ok("""
                    {"access_token":"\(sampleCredential)","token_type":"bearer","expires_in":1800}
                    """)
            }
            if !request.lowercased().contains("\r\nauthorization: bearer " + sampleCredential.lowercased()) {
                return .init(status: "401 Unauthorized", headers: [], body: "")
            }
            if first.hasPrefix("GET /user/installations?per_page=100 ") {
                return .ok(#"{"installations":[{"id":11,"account":{"login":"fixtures"},"repository_selection":"selected"}]}"#)
            }
            if first.hasPrefix("GET /user/installations/11/repositories?per_page=2 ") {
                return .ok(#"{"total_count":1,"repositories":[{"id":42,"full_name":"fixtures/cover"}]}"#)
            }
            if first.hasPrefix("GET /repos/fixtures/cover ") {
                return .ok(#"{"id":42,"full_name":"fixtures/cover"}"#)
            }
            if first.hasPrefix("GET /repos/fixtures/cover/issues/8 ") {
                return .ok(#"{"number":8,"title":"Synthetic issue","state":"open"}"#)
            }
            if first.hasPrefix("GET /repos/fixtures/cover/issues/9 ") {
                return .ok(#"{"number":9,"title":"Synthetic PR","state":"open","pull_request":{}}"#)
            }
            if first.hasPrefix("POST /repos/fixtures/cover/issues/8/comments ") {
                return .init(status: "201 Created", headers: [], body: #"{"id":50}"#)
            }
            return .init(status: "404 Not Found", headers: [], body: "")
        }
        defer { fixture.stop() }

        let port = try #require(URL(string: fixture.origin)?.port)
        // The real-device flow writes a Keychain item; it requires the explicit opt-in.
        let connector = GitHubSpaceConnector.loopbackFixture(port: UInt16(port), keychainEnabled: true)
        let a = UUID(), b = UUID()
        do {
            let device = try await connector.begin(in: a, clientID: "Iv1.fixtureclient99", repository: GitHubRepository("Fixtures/Cover"))
            #expect(device.userCode == "TEST-ABCD")
            await #expect(throws: GitHubConnectorError.self) { try await connector.finish(device.attempt, in: b) }
            try await connector.finish(device.attempt, in: a)

            // A new service instance reads the persistent record, never the pending device state.
            let reopened = GitHubSpaceConnector.loopbackFixture(port: UInt16(port), keychainEnabled: true)
            #expect(try await reopened.status(in: a) == .init(repository: "fixtures/cover", enabled: false, expired: false))
            #expect(try await reopened.status(in: b) == nil)
            let initial = fixture.requests.count
            await #expect(throws: GitHubConnectorError.self) { try await reopened.readIssue(8, in: a) }
            await #expect(throws: GitHubConnectorError.self) { try await reopened.readIssue(8, in: b) }
            #expect(fixture.requests.count == initial)
            try await reopened.setEnabled(true, in: a)
            #expect(try await reopened.readIssue(8, in: a).title == "Synthetic issue")
            await #expect(throws: GitHubConnectorError.self) {
                try await reopened.postComment("Refuse another repo", issue: 8, expectedRepository: "fixtures/other", in: a)
            }
            await #expect(throws: GitHubConnectorError.self) {
                try await reopened.postComment("Refuse PR", issue: 9, expectedRepository: "fixtures/cover", in: a)
            }
            try await reopened.postComment("Local contract check", issue: 8, expectedRepository: "fixtures/cover", in: a)
            try await reopened.setEnabled(false, in: a)
            let requestCount = fixture.requests.count
            await #expect(throws: GitHubConnectorError.self) {
                try await reopened.postComment("Refuse disabled", issue: 8, expectedRepository: "fixtures/cover", in: a)
            }
            #expect(fixture.requests.count == requestCount)
            let writes = fixture.requests.filter { $0.hasPrefix("POST /repos/") }
            #expect(writes.count == 1)
            #expect(writes.first?.hasPrefix("POST /repos/fixtures/cover/issues/8/comments ") == true)
            #expect(writes.first?.contains(#"{"body":"Local contract check"}"#) == true)
            #expect(fixture.requests.first?.hasSuffix("client_id=Iv1.fixtureclient99") == true)
            #expect(fixture.requests.dropFirst().first?.contains("client_id=Iv1.fixtureclient99&") == true)
            #expect(fixture.requests.dropFirst().first?.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code") == true)
            try await reopened.forget(in: a)
            #expect(try await reopened.status(in: a) == nil)
        } catch {
            try await connector.forget(in: a)
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func liveKeychainOptInAppliesToReadsAndWritesWithoutReset() async throws {
        let fixture = try await Self.flowFixture()
        defer { fixture.stop() }
        let port = try #require(URL(string: fixture.origin)?.port)
        let original = KeychainOptIn.isEnabled(in: .standard)
        defer { KeychainOptIn.setEnabled(original, in: .standard) }

        let space = UUID()
        let connector = GitHubSpaceConnector.loopbackFixture(port: UInt16(port)) // nil override = live
        KeychainOptIn.setEnabled(true, in: .standard)
        do {
            let device = try await connector.begin(in: space, clientID: "Iv1.livefixture01",
                                                   repository: GitHubRepository("Fixtures/Cover"))
            #expect(device.userCode == "TEST-ABCD")
            let other = UUID()
            await #expect(throws: GitHubConnectorError.self) { try await connector.finish(device.attempt, in: other) }
            try await connector.finish(device.attempt, in: space)

            // Live opt-in ON: capture, status, and reads/writes use the stored grant.
            #expect(try await connector.status(in: space)?.repository == "fixtures/cover")
            try await connector.setEnabled(true, in: space)
            #expect(try await connector.readIssue(8, in: space).title == "Synthetic issue")

            // Live opt-in OFF: reads and writes fail closed before keychain/network,
            // and the stored grant must survive the off period (no reset).
            KeychainOptIn.setEnabled(false, in: .standard)
            let beforeOff = fixture.requests.count
            await #expect(throws: GitHubConnectorError.keychainDisabled) { try await connector.status(in: space) }
            await #expect(throws: GitHubConnectorError.keychainDisabled) { try await connector.readIssue(8, in: space) }
            await #expect(throws: GitHubConnectorError.keychainDisabled) { try await connector.setEnabled(true, in: space) }
            #expect(fixture.requests.count == beforeOff)

            let overrideOn = GitHubSpaceConnector.loopbackFixture(port: UInt16(port), keychainEnabled: true)
            let preserved = try await overrideOn.status(in: space)
            #expect(preserved?.repository == "fixtures/cover")
            #expect(preserved?.expired == false)

            // Live opt-in ON again: the same grant is writable and readable.
            KeychainOptIn.setEnabled(true, in: .standard)
            #expect(try await connector.status(in: space)?.repository == "fixtures/cover")
            try await connector.setEnabled(true, in: space)
            #expect(try await connector.readIssue(8, in: space).title == "Synthetic issue")
            try await connector.forget(in: space)
            #expect(try await connector.status(in: space) == nil)
        } catch {
            KeychainOptIn.setEnabled(true, in: .standard)
            try? await connector.forget(in: space)
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func enrollmentRefusesRedirectAndCannotAddressAnArbitraryRepository() async throws {
        let destination = try await ReaderOriginFixture.start { _ in .ok("should not be contacted") }
        defer { destination.stop() }
        let origin = try await ReaderOriginFixture.start { _ in
            .init(status: "302 Found", headers: ["Location: " + destination.origin + "/unexpected"], body: "")
        }
        defer { origin.stop() }
        let port = try #require(URL(string: origin.origin)?.port)
        let connector = GitHubSpaceConnector.loopbackFixture(port: UInt16(port), keychainEnabled: true)
        let space = UUID()
        for value in ["../repo", "owner/..", "owner/repo?next=other", "owner/repo/nested", "owner/%2e%2e"] {
            #expect(throws: GitHubConnectorError.self) { try GitHubRepository(value) }
        }
        for malformed in ["Iv1..fixture99", "Iv1.fixture&client=oops", "Iv1.fixture/next"] {
            await #expect(throws: GitHubConnectorError.setup) {
                try await connector.begin(in: space, clientID: malformed, repository: GitHubRepository("owner/repo"))
            }
        }
        #expect(origin.requests.isEmpty)
        await #expect(throws: GitHubConnectorError.self) {
            try await connector.begin(in: space, clientID: "FixtureApp01", repository: GitHubRepository("owner/repo"))
        }
        #expect(origin.requests.count == 1)
        #expect(destination.requests.isEmpty)
        #expect(try await connector.status(in: space) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func githubConnectorOffPathFailsClosedWithoutTouchingKeychainOrNetwork() async throws {
        let fixture = try await ReaderOriginFixture.start { _ in
            .init(status: "590 Broken", headers: [], body: "must not be contacted")
        }
        defer { fixture.stop() }
        let port = try #require(URL(string: fixture.origin)?.port)
        let connector = GitHubSpaceConnector.loopbackFixture(port: UInt16(port), keychainEnabled: false)
        let space = UUID()
        await #expect(throws: GitHubConnectorError.keychainDisabled) {
            try await connector.status(in: space)
        }
        await #expect(throws: GitHubConnectorError.keychainDisabled) {
            try await connector.begin(in: space, clientID: "Iv1.fixtureclient99", repository: GitHubRepository("owner/repo"))
        }
        #expect(fixture.requests.isEmpty)
    }
}
