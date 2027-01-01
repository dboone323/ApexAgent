import XCTest
import SwiftData
import Network
import Security
import os
@testable import ApexAgentCore

@MainActor
final class SpaceManagerTests: XCTestCase {

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema([
            Conversation.self,
            Message.self,
            AgentMemory.self,
            AppPermissions.self,
            BotProfile.self,
            SpaceModel.self,
            SpaceParticipant.self,
            SpaceChannel.self,
            SpaceMessage.self,
            SpacePage.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    func testWorkspaceReadProjectionAuthenticatesActualTLSAndRefusesOtherWorkspacesAndMembers() async throws {
        let fixture = try await Self.makeWorkspaceTLSFixture()
        let (listener, client, inbound) = try await connectedWorkspacePair(
            serverOptions: fixture.server, clientOptions: fixture.client
        )
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: "Shared Fixture", summary: "Synthetic private summary")
        let other = SpaceModel(name: "Unshared Fixture")
        let guest = SpaceParticipant(displayName: "Fixture guest", kind: .humanRemote, role: .guest)
        let owner = SpaceParticipant(displayName: "Fixture owner", kind: .humanLocal, role: .owner)
        let context = container.mainContext
        context.insert(workspace)
        context.insert(other)
        workspace.participants = [guest, owner]
        other.participants = [SpaceParticipant(displayName: "Other member", kind: .humanRemote, role: .member)]

        let channel = SpaceChannel(name: "general")
        context.insert(channel)
        channel.space = workspace

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let message = SpaceMessage(
            senderParticipantId: guest.id, senderName: "Fixture guest", senderHandle: "guest",
            senderKind: .human, content: "Shared context", timestamp: start, isStreaming: false
        )
        context.insert(message)
        message.channel = channel
        let streaming = SpaceMessage(
            senderParticipantId: guest.id, senderName: "Fixture streaming", senderHandle: "guest",
            senderKind: .human, content: "Draft not visible", timestamp: start.addingTimeInterval(60), isStreaming: true
        )
        context.insert(streaming)
        streaming.channel = channel

        let page = SpacePage(title: "Runbook", markdownBody: "Private body", lastEditedByName: "Fixture editor")
        context.insert(page)
        page.space = workspace
        page.updatedAt = start.addingTimeInterval(3)

        let proposal = SpacePageProposal(
            pageId: page.id, pageTitle: page.title, authorName: "Fixture proposer",
            summary: "Pending", originalContent: "", proposedContent: "Proposed body"
        )
        context.insert(proposal)
        proposal.space = workspace
        proposal.createdAt = start.addingTimeInterval(4)

        try context.save()

        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        let received = try await exchangeWorkspaceCredential(membership.credential, client: client, inbound: inbound)
        let projection = try await WorkspaceReadProjection.read(
            workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
            credential: received, over: inbound
        )
        XCTAssertEqual(projection.workspaceID, workspace.id)
        XCTAssertEqual(projection.workspaceName, workspace.name)
        XCTAssertEqual(projection.readerParticipantID, guest.id)
        XCTAssertNotEqual(projection.readerParticipantID, owner.id)
        XCTAssertEqual(projection.pages.map(\.title), ["Runbook"])
        XCTAssertEqual(projection.pages.first?.content, "Private body")
        XCTAssertEqual(projection.messages.map(\.content), ["Shared context"])
        XCTAssertEqual(projection.pendingProposals.map(\.summary), ["Pending"])
        XCTAssertFalse(projection.messages.contains { $0.id == streaming.id })
        XCTAssertFalse(projection.truncatedContent)
        XCTAssertGreaterThan(projection.contentBytes, 0)
        XCTAssertEqual(projection.contentBytes, (try JSONEncoder().encode(projection)).count)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(projection)) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), [
            "workspaceID", "workspaceName", "channelCount", "pageCount", "readerParticipantID",
            "pages", "messages", "pendingProposals", "truncatedContent", "contentBytes"
        ])

        let wrong = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: owner.id)
        await assertWorkspaceReadDenied(workspace, requested: workspace.id, grant: nil, credential: received, over: inbound)
        await assertWorkspaceReadDenied(workspace, requested: workspace.id, grant: membership.grant, credential: wrong.credential, over: inbound)
        await assertWorkspaceReadDenied(workspace, requested: other.id, grant: membership.grant, credential: received, over: inbound)
        await assertWorkspaceReadDenied(other, requested: workspace.id, grant: membership.grant, credential: received, over: inbound)
        XCTAssertFalse(context.hasChanges)

        workspace.participants.removeAll { $0.id == guest.id }
        try context.save()
        await assertWorkspaceReadDenied(workspace, requested: workspace.id, grant: membership.grant, credential: received, over: inbound)
        XCTAssertFalse(context.hasChanges)
    }

    func testWorkspaceReadProjectionTruncatesLargeContent() async throws {
        let fixture = try await Self.makeWorkspaceTLSFixture()
        let (listener, client, inbound) = try await connectedWorkspacePair(
            serverOptions: fixture.server, clientOptions: fixture.client
        )
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: "Large Content Fixture")
        let guest = SpaceParticipant(displayName: "Large fixture guest", kind: .humanRemote, role: .guest)
        let context = container.mainContext
        context.insert(workspace)
        workspace.participants = [guest]

        let channel = SpaceChannel(name: "general")
        context.insert(channel)
        channel.space = workspace
        let large = String(repeating: "x", count: 300_000)
        let message = SpaceMessage(
            senderParticipantId: guest.id, senderName: "Large fixture", senderHandle: "guest",
            senderKind: .human, content: large, timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isStreaming: false
        )
        context.insert(message)
        message.channel = channel
        try context.save()

        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        let received = try await exchangeWorkspaceCredential(membership.credential, client: client, inbound: inbound)
        let projection = try await WorkspaceReadProjection.read(
            workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
            credential: received, over: inbound
        )
        XCTAssertTrue(projection.truncatedContent)
        XCTAssertLessThanOrEqual(projection.contentBytes, 256 * 1024)
        XCTAssertTrue(projection.messages.isEmpty)
    }

    func testWorkspaceReadProjectionTruncatesAtItemLimits() async throws {
        let fixture = try await Self.makeWorkspaceTLSFixture()
        let (listener, client, inbound) = try await connectedWorkspacePair(
            serverOptions: fixture.server, clientOptions: fixture.client
        )
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: "Item Limits Fixture")
        let guest = SpaceParticipant(displayName: "Item fixture guest", kind: .humanRemote, role: .guest)
        let context = container.mainContext
        context.insert(workspace)
        workspace.participants = [guest]

        let channel = SpaceChannel(name: "general")
        context.insert(channel)
        channel.space = workspace

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var pages: [SpacePage] = []
        for index in 0..<101 {
            let page = SpacePage(
                title: "Page \(index)", markdownBody: "Body \(index)",
                lastEditedByName: "Editor \(index)"
            )
            context.insert(page)
            page.space = workspace
            page.updatedAt = start.addingTimeInterval(TimeInterval(index))
            pages.append(page)
        }

        for index in 0..<201 {
            let message = SpaceMessage(
                senderParticipantId: guest.id, senderName: "Guest \(index)", senderHandle: "guest\(index)",
                senderKind: .human, content: "Message \(index)",
                timestamp: start.addingTimeInterval(TimeInterval(index)), isStreaming: false
            )
            context.insert(message)
            message.channel = channel
        }

        for index in 0..<51 {
            let proposal = SpacePageProposal(
                pageId: pages[0].id, pageTitle: pages[0].title, authorName: "Proposer \(index)",
                summary: "Proposal \(index)", originalContent: "", proposedContent: "Proposed \(index)"
            )
            context.insert(proposal)
            proposal.space = workspace
            proposal.createdAt = start.addingTimeInterval(TimeInterval(index + 200))
        }

        try context.save()

        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        let received = try await exchangeWorkspaceCredential(membership.credential, client: client, inbound: inbound)
        let projection = try await WorkspaceReadProjection.read(
            workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
            credential: received, over: inbound
        )
        XCTAssertEqual(projection.pages.count, 100)
        XCTAssertEqual(projection.messages.count, 200)
        XCTAssertEqual(projection.pendingProposals.count, 50)
        XCTAssertTrue(projection.truncatedContent)
    }

    func testWorkspaceReadProjectionByteBudgetIncludesMetadata() async throws {
        let fixture = try await Self.makeWorkspaceTLSFixture()
        let (listener, client, inbound) = try await connectedWorkspacePair(
            serverOptions: fixture.server, clientOptions: fixture.client
        )
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: "Metadata Budget Fixture")
        let guest = SpaceParticipant(displayName: "Budget fixture guest", kind: .humanRemote, role: .guest)
        let context = container.mainContext
        context.insert(workspace)
        workspace.participants = [guest]

        let longTitle = String(repeating: "T", count: 300_000)
        let page = SpacePage(title: longTitle, markdownBody: "short", lastEditedByName: "Editor")
        context.insert(page)
        page.space = workspace
        page.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try context.save()

        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        let received = try await exchangeWorkspaceCredential(membership.credential, client: client, inbound: inbound)
        let projection = try await WorkspaceReadProjection.read(
            workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
            credential: received, over: inbound
        )
        XCTAssertTrue(projection.truncatedContent)
        XCTAssertTrue(projection.pages.isEmpty)
        XCTAssertLessThanOrEqual(projection.contentBytes, 256 * 1024)
        XCTAssertGreaterThan(projection.contentBytes, 0)
    }

    func testWorkspaceReadProjectionTrimsManyLargePages() async throws {
        let fixture = try await Self.makeWorkspaceTLSFixture()
        let (listener, client, inbound) = try await connectedWorkspacePair(
            serverOptions: fixture.server, clientOptions: fixture.client
        )
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: "Many Large Pages Fixture")
        let guest = SpaceParticipant(displayName: "Many pages guest", kind: .humanRemote, role: .guest)
        let context = container.mainContext
        context.insert(workspace)
        workspace.participants = [guest]

        let content = String(repeating: "x", count: 4_096)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<150 {
            let page = SpacePage(
                title: "Page \(index)",
                markdownBody: content,
                lastEditedByName: "Editor \(index)"
            )
            context.insert(page)
            page.space = workspace
            page.updatedAt = start.addingTimeInterval(TimeInterval(index))
        }
        try context.save()

        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        let received = try await exchangeWorkspaceCredential(membership.credential, client: client, inbound: inbound)
        let projection = try await WorkspaceReadProjection.read(
            workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
            credential: received, over: inbound
        )
        XCTAssertTrue(projection.truncatedContent)
        XCTAssertLessThan(projection.pages.count, 100)
        XCTAssertLessThanOrEqual(projection.contentBytes, 256 * 1024)
        XCTAssertGreaterThan(projection.pages.count, 0)
    }

    func testBoundedProjectionThrowsWhenMetadataExceedsBudget() {
        let oversizedName = String(repeating: "M", count: 300_000)
        do {
            _ = try WorkspaceReadProjection.boundedProjection(
                workspaceID: UUID(),
                workspaceName: oversizedName,
                channelCount: 0,
                pageCount: 0,
                readerParticipantID: UUID(),
                pages: [],
                messages: [],
                pendingProposals: [],
                initialTruncated: false,
                budget: 256 * 1024
            )
            XCTFail("Expected projection to be rejected when metadata alone exceeds the budget")
        } catch let error as WorkspaceReadProjection.ProjectionError {
            XCTAssertEqual(error, .tooLarge)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testWorkspaceReadProjectionRefusesOversizedMetadata() async throws {
        let fixture = try await Self.makeWorkspaceTLSFixture()
        let (listener, client, inbound) = try await connectedWorkspacePair(
            serverOptions: fixture.server, clientOptions: fixture.client
        )
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: String(repeating: "W", count: 300_000))
        let guest = SpaceParticipant(displayName: "Oversized metadata guest", kind: .humanRemote, role: .guest)
        let context = container.mainContext
        context.insert(workspace)
        workspace.participants = [guest]
        try context.save()

        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        let received = try await exchangeWorkspaceCredential(membership.credential, client: client, inbound: inbound)
        do {
            _ = try await WorkspaceReadProjection.read(
                workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
                credential: received, over: inbound
            )
            XCTFail("Expected projection to be rejected as too large")
        } catch let error as WorkspaceReadProjection.ProjectionError {
            XCTAssertEqual(error, .tooLarge)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testWorkspaceReadProjectionRefusesReadyPlaintextTransport() async throws {
        let (listener, client, inbound) = try await connectedWorkspacePair(serverOptions: .tcp, clientOptions: .tcp)
        defer { inbound.cancel(); client.cancel(); listener.cancel() }

        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let workspace = SpaceModel(name: "Plaintext Fixture")
        let guest = SpaceParticipant(displayName: "Fixture guest", kind: .humanRemote, role: .guest)
        container.mainContext.insert(workspace)
        workspace.participants = [guest]
        let membership = WorkspaceReadGrant.issue(workspaceID: workspace.id, participantID: guest.id)
        // Show the connection itself is insufficient, even with a valid local grant.
        // Never send the credential over this plaintext test connection.
        do {
            _ = try await WorkspaceReadProjection.read(
                workspace: workspace, requestedWorkspaceID: workspace.id, grant: membership.grant,
                credential: membership.credential, over: inbound
            )
            XCTFail("Expected insecure transport denial", file: #filePath, line: #line)
        } catch let denial as WorkspaceReadProjection.Denial {
            XCTAssertEqual(denial, .insecureTransport)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func assertWorkspaceReadDenied(
        _ workspace: SpaceModel, requested: UUID, grant: WorkspaceReadGrant?, credential: Data, over connection: NWConnection,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await WorkspaceReadProjection.read(
                workspace: workspace, requestedWorkspaceID: requested, grant: grant,
                credential: credential, over: connection
            )
            XCTFail("Expected denial", file: file, line: line)
        } catch let denial as WorkspaceReadProjection.Denial {
            XCTAssertEqual(denial, .notAuthorized, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    nonisolated private static func makeWorkspaceTLSFixture() async throws -> (server: NWParameters, client: NWParameters) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("key.pem").path
        let cert = directory.appendingPathComponent("cert.pem").path
        let der = directory.appendingPathComponent("cert.der")
        let p12 = directory.appendingPathComponent("fixture.p12")
        let password = UUID().uuidString
        let commands = [
            ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
             "-subj", "/CN=localhost", "-keyout", key, "-out", cert],
            ["x509", "-in", cert, "-outform", "der", "-out", der.path],
            ["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", p12.path, "-passout", "pass:\(password)"]
        ]
        for args in commands {
            let result = await ProcessRunner.runProcessSafely(
                executableURL: URL(fileURLWithPath: "/usr/bin/openssl"), arguments: args, timeoutSeconds: 10
            )
            guard result.exitCode == 0 else { throw NSError(domain: "WorkspaceTLSFixture", code: Int(result.exitCode)) }
        }

        let pinnedCertificate = try Data(contentsOf: der)
        let keyData = try Data(contentsOf: p12)
        let options = [kSecImportExportPassphrase as String: password, kSecImportToMemoryOnly as String: true] as [String: Any]
        var imported: CFArray?
        let status = SecPKCS12Import(keyData as CFData, options as CFDictionary, &imported)
        guard status == errSecSuccess, let record = (imported as? [[String: Any]])?.first,
              let value = record[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID()
        else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let identity = value as! SecIdentity
        let tlsIdentity = try XCTUnwrap(sec_identity_create(identity))
        let server = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(server.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(server.securityProtocolOptions, tlsIdentity)

        let client = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(client.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(client.securityProtocolOptions, { @Sendable _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let anchor = SecCertificateCreateWithData(nil, pinnedCertificate as CFData),
                  SecTrustSetPolicies(secTrust, SecPolicyCreateBasicX509()) == errSecSuccess,
                  SecTrustSetAnchorCertificates(secTrust, [anchor] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(secTrust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(secTrust, nil)
            else { complete(false); return }
            let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]
            complete(chain?.first.map { SecCertificateCopyData($0) as Data == pinnedCertificate } == true)
        }, DispatchQueue(label: "test.workspace-projection.cert-pin"))
        return (NWParameters(tls: server, tcp: NWProtocolTCP.Options()),
                NWParameters(tls: client, tcp: NWProtocolTCP.Options()))
    }

    private func connectedWorkspacePair(
        serverOptions: NWParameters, clientOptions: NWParameters
    ) async throws -> (NWListener, NWConnection, NWConnection) {
        let queue = DispatchQueue(label: "test.workspace-projection.loopback")
        serverOptions.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: serverOptions)
        let listening = expectation(description: "Loopback listener is ready")
        let inboundReady = expectation(description: "Server connection is ready")
        let clientReady = expectation(description: "Client connection is ready")
        let received = OSAllocatedUnfairLock(initialState: Optional<NWConnection>.none)
        listener.stateUpdateHandler = { state in if case .ready = state { listening.fulfill() } }
        listener.newConnectionHandler = { connection in
            received.withLock { $0 = connection }
            connection.stateUpdateHandler = { state in if case .ready = state { inboundReady.fulfill() } }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        let listenResult = await XCTWaiter.fulfillment(of: [listening], timeout: 6)
        guard listenResult == .completed, let port = listener.port else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        let client = NWConnection(host: "127.0.0.1", port: port, using: clientOptions)
        client.stateUpdateHandler = { state in if case .ready = state { clientReady.fulfill() } }
        client.start(queue: queue)
        let connectionResult = await XCTWaiter.fulfillment(of: [inboundReady, clientReady], timeout: 6)
        guard connectionResult == .completed, let inbound = received.withLock({ $0 }) else {
            client.cancel()
            received.withLock { $0?.cancel() }
            listener.cancel()
            throw URLError(.secureConnectionFailed)
        }
        return (listener, client, inbound)
    }

    private func exchangeWorkspaceCredential(
        _ credential: Data, client: NWConnection, inbound: NWConnection
    ) async throws -> Data {
        let exchanged = expectation(description: "Fixture credential delivered on the encrypted connection")
        let received = OSAllocatedUnfairLock(initialState: Optional<Data>.none)
        inbound.receive(minimumIncompleteLength: credential.count, maximumLength: credential.count) { bytes, _, _, _ in
            received.withLock { $0 = bytes }
            exchanged.fulfill()
        }
        client.send(content: credential, completion: .contentProcessed { _ in })
        let result = await XCTWaiter.fulfillment(of: [exchanged], timeout: 6)
        guard result == .completed else { throw URLError(.timedOut) }
        return try XCTUnwrap(received.withLock { $0 })
    }

    func testLocalActivityUsesOnlySavedSpaceRecordsWithoutStreamingOrReviewedItems() throws {
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let container = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let active = SpaceModel(name: "Shipping")
        let other = SpaceModel(name: "Private other Space")
        let channel = SpaceChannel(name: "General")
        let otherChannel = SpaceChannel(name: "Separate")
        for space in [active, other] { context.insert(space) }
        for currentChannel in [channel, otherChannel] { context.insert(currentChannel) }
        channel.space = active
        otherChannel.space = other

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func message(_ name: String, at seconds: TimeInterval, in channel: SpaceChannel,
                     replyingTo parent: UUID? = nil, streaming: Bool = false) -> SpaceMessage {
            let item = SpaceMessage(
                senderParticipantId: UUID(), senderName: name, senderHandle: "member",
                senderKind: parent == nil ? .human : .bot, content: "Not listed in Activity",
                timestamp: start.addingTimeInterval(seconds), threadParentId: parent, isStreaming: streaming
            )
            context.insert(item)
            item.channel = channel
            return item
        }

        let original = message("Recorded human", at: 1, in: channel)
        let reply = message("Recorded agent", at: 2, in: channel, replyingTo: original.id)
        let streaming = message("Still working", at: 60, in: channel, streaming: true)
        let hidden = message("Other Space member", at: 70, in: otherChannel)
        let page = SpacePage(title: "Runbook", markdownBody: "Private body", lastEditedByName: "Recorded editor")
        context.insert(page)
        page.space = active
        page.updatedAt = start.addingTimeInterval(3)
        let pending = SpacePageProposal(
            pageId: page.id, pageTitle: page.title, authorName: "Recorded proposer",
            summary: "Pending", originalContent: "", proposedContent: "Private proposal body"
        )
        let reviewed = SpacePageProposal(
            pageId: page.id, pageTitle: page.title, authorName: "Different proposer",
            summary: "Reviewed", originalContent: "", proposedContent: "", state: .approved
        )
        for proposal in [pending, reviewed] {
            context.insert(proposal)
            proposal.space = active
        }
        pending.createdAt = start.addingTimeInterval(4)
        reviewed.createdAt = start.addingTimeInterval(100)

        try context.save()
        let activeID = active.id
        let readback = ModelContext(container)
        let restored = try XCTUnwrap(
            readback.fetch(FetchDescriptor<SpaceModel>()).first { $0.id == activeID }
        )
        let entries = SpaceActivityEntry.recent(in: restored)
        XCTAssertEqual(entries.map(\.sourceID), [pending.id, page.id, reply.id, original.id])
        XCTAssertEqual(entries.map(\.kind.rawValue), ["Pending proposal", "Latest page edit", "Reply", "Message"])
        XCTAssertEqual(entries.map(\.actor), ["Recorded proposer", "Recorded editor", "Recorded agent", "Recorded human"])
        XCTAssertEqual(entries.map(\.subject), ["Runbook", "Runbook", "#general", "#general"])
        XCTAssertFalse(entries.contains { [streaming.id, hidden.id, reviewed.id].contains($0.sourceID) })
        XCTAssertEqual(SpaceActivityEntry.recent(in: restored, limit: 1).map(\.sourceID), [pending.id])
        XCTAssertTrue(SpaceActivityEntry.recent(in: restored, limit: 0).isEmpty)
        XCTAssertEqual(SpaceActivityEntry.recent(in: other).map(\.sourceID), [hidden.id])

        let host = ViewHost.hostWithHandle(SpaceActivityInspectorView(space: restored))
        defer { host.window.close() }
        XCTAssertTrue(host.hosting.window === host.window)
        XCTAssertGreaterThan(host.hosting.fittingSize.height, 0)
    }

    func testTeammatePresenceRequiresLiveEvidenceForTheExactSpaceParticipant() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let space = SpaceModel(name: "First Space")
        let other = SpaceModel(name: "Second Space")
        let local = SpaceParticipant(displayName: "Reviewer", kind: .botProfile, role: .agentTeammate)
        let remote = SpaceParticipant(displayName: "Remote", kind: .remoteA2AAgent, role: .agentTeammate)
        let current = SpaceChannel(name: "General")
        let elsewhere = SpaceChannel(name: "Other")
        context.insert(space)
        context.insert(other)
        context.insert(local)
        context.insert(remote)
        context.insert(current)
        context.insert(elsewhere)
        current.space = space
        elsewhere.space = other
        local.space = space
        remote.space = space

        XCTAssertEqual(SpaceTeammatePresence.project(local, in: space, runningChannels: [:]), .configured)
        XCTAssertEqual(SpaceTeammatePresence.project(remote, in: space, runningChannels: [:]), .unverified)
        local.presenceState = .offline
        XCTAssertEqual(SpaceTeammatePresence.project(local, in: space, runningChannels: [:]), .offline)

        local.presenceState = .generating
        let message = SpaceMessage(
            senderParticipantId: local.id, senderName: local.displayName, senderHandle: local.handle,
            senderKind: .bot, content: "Draft", isStreaming: true
        )
        context.insert(message)
        message.channel = current
        try context.save()

        XCTAssertEqual(SpaceTeammatePresence.project(local, in: space, runningChannels: [:]), .idle)
        XCTAssertEqual(SpaceTeammatePresence.project(local, in: space, runningChannels: [elsewhere.id: true]), .idle)
        XCTAssertEqual(
            SpaceTeammatePresence.project(local, in: space, runningChannels: [current.id: true]), .responding
        )
        XCTAssertEqual(SpaceTeammatePresence.project(local, in: other, runningChannels: [current.id: true]), .unverified)
        message.isStreaming = false
        XCTAssertEqual(SpaceTeammatePresence.project(local, in: space, runningChannels: [current.id: true]), .idle)
    }

    func testSpaceTeammateDefinitionSurvivesDiskReopenWithoutStartingWork() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let url = folder.appendingPathComponent("spaces.store")
        let spaceID = UUID(), otherSpaceID = UUID(), memberID = UUID(), botID = UUID()
        let initial = SpaceTeammateDefinition(brief: "  Review synthetic notes.  ",
                                              tools: [.searchFiles, .readFile], permission: .draftForReview)

        do {
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
            let context = container.mainContext
            let manager = SpaceManager()
            manager.modelContext = context
            let space = SpaceModel(id: spaceID, name: "Fixture Space", workspacePath: folder.path)
            let other = SpaceModel(id: otherSpaceID, name: "Other Fixture", workspacePath: folder.path)
            context.insert(space)
            context.insert(other)
            let member = SpaceParticipant(id: memberID, displayName: "Fixture Bot", roleTitle: "Existing role",
                                          kind: .botProfile, role: .agentTeammate, presenceState: .idle, botProfileId: botID)
            let otherMember = SpaceParticipant(displayName: "Fixture Bot", kind: .botProfile,
                                               role: .agentTeammate, botProfileId: botID)
            space.participants = [member]
            other.participants = [otherMember]
            try context.save()
            XCTAssertNil(member.teammateDefinition)

            try manager.saveTeammateDefinition(initial, for: memberID, in: space)
            XCTAssertTrue(manager.channelGenerating.isEmpty)
            XCTAssertTrue(space.channels.isEmpty)
            XCTAssertEqual(member.presenceState, .idle)
            XCTAssertEqual(member.roleTitle, "Existing role")
            XCTAssertNil(otherMember.teammateDefinition)
        }

        do {
            let reopened = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
            let spaces = try reopened.mainContext.fetch(FetchDescriptor<SpaceModel>())
            let member = try XCTUnwrap(spaces.first { $0.id == spaceID }?.participants.first)
            let definition = try XCTUnwrap(member.teammateDefinition)
            XCTAssertEqual(member.id, memberID)
            XCTAssertEqual(definition.role, .reviewer)
            XCTAssertEqual(definition.brief, "Review synthetic notes.")
            XCTAssertEqual(definition.tools, [.readFile, .searchFiles])
            XCTAssertEqual(definition.permission, .draftForReview)
            let otherMember = try XCTUnwrap(spaces.first { $0.id == otherSpaceID }?.participants.first)
            XCTAssertEqual(otherMember.botProfileId, botID)
            XCTAssertNil(otherMember.teammateDefinition)
        }
    }

    func testLocalReviewerResumesDiskCheckpointWithoutReadingAnotherSpacesPageCatalog() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("review.store"))
        let firstID = UUID(), otherID = UUID(), profile = UUID()
        let sample = "[[Local target]] and [[Only in Other Space]]"
        var checkpointID: UUID?
        var secondCheckpointID: UUID?

        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            let manager = SpaceManager()
            manager.modelContext = container.mainContext
            let first = SpaceModel(id: firstID, name: "First Fixture", workspacePath: folder.path)
            let other = SpaceModel(id: otherID, name: "Other Fixture", workspacePath: folder.path)
            container.mainContext.insert(first)
            container.mainContext.insert(other)
            manager.spaces = [first, other]
            manager.activeSpaceId = firstID
            let reviewer = SpaceParticipant(displayName: "Fixture Reviewer", kind: .botProfile,
                                            role: .agentTeammate, botProfileId: profile)
            let otherReviewer = SpaceParticipant(displayName: "Same Profile", kind: .botProfile,
                                                 role: .agentTeammate, botProfileId: profile)
            let owner = SpaceParticipant(displayName: "Owner", kind: .humanLocal, role: .owner)
            first.participants = [owner, reviewer]
            other.participants = [otherReviewer]
            let brief = SpaceTeammateDefinition(brief: "Check local links", tools: [], permission: .reviewOnly)
            try manager.saveTeammateDefinition(brief, for: reviewer.id, in: first)
            try manager.saveTeammateDefinition(brief, for: otherReviewer.id, in: other)
            let source = manager.createPage(in: first, title: "Source", markdownBody: sample)
            _ = manager.createPage(in: first, title: "Local target", markdownBody: "fixture")
            let foreign = manager.createPage(in: other, title: "Only in Other Space", markdownBody: "fixture")
            XCTAssertThrowsError(try manager.queueTeammateLinkReview(pageID: foreign.id, memberID: reviewer.id, in: first))
            XCTAssertThrowsError(try manager.queueTeammateLinkReview(pageID: source.id, memberID: otherReviewer.id, in: first))
            try manager.queueTeammateLinkReview(pageID: source.id, memberID: reviewer.id, in: first)
            let checkpoint = try XCTUnwrap(reviewer.teammateLinkReview)
            checkpointID = checkpoint.id
            XCTAssertEqual(checkpoint.phase, .queued)
            XCTAssertNil(checkpoint.linkCount)
            XCTAssertThrowsError(try manager.queueTeammateLinkReview(pageID: source.id, memberID: reviewer.id, in: first))
            XCTAssertNil(otherReviewer.teammateLinkReview)
            reviewer.teammateLinkReviewData = try JSONEncoder().encode(checkpoint)
            try container.mainContext.save() // Simulate the legacy single-receipt store.
            let second = manager.createPage(in: first, title: "Second source", markdownBody: "[[Local target]]")
            try manager.queueTeammateLinkReview(pageID: second.id, memberID: reviewer.id, in: first)
            secondCheckpointID = try XCTUnwrap(reviewer.teammateLinkReview).id
            XCTAssertEqual(reviewer.teammateLinkReviews.map(\.phase), [.queued, .queued])
        }

        do {
            let reopened = try ModelContainer(for: schema, configurations: [config])
            let manager = SpaceManager()
            manager.modelContext = reopened.mainContext
            manager.spaces = try reopened.mainContext.fetch(FetchDescriptor<SpaceModel>())
            await manager.resumeTeammateLinkReviews()
            await manager.resumeTeammateLinkReviews()
        }

        let result = try ModelContainer(for: schema, configurations: [config])
        let spaces = try result.mainContext.fetch(FetchDescriptor<SpaceModel>())
        let first = try XCTUnwrap(spaces.first { $0.id == firstID })
        let other = try XCTUnwrap(spaces.first { $0.id == otherID })
        let receipts = try XCTUnwrap(first.agentParticipants.first?.teammateLinkReviews)
        XCTAssertEqual(receipts.count, 2)
        let secondReceipt = try XCTUnwrap(receipts.last)
        XCTAssertEqual(secondReceipt.id, secondCheckpointID)
        XCTAssertEqual(secondReceipt.phase, .completed)
        XCTAssertEqual(secondReceipt.linkCount, 1)
        XCTAssertEqual(secondReceipt.missingCount, 0)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.id, checkpointID)
        XCTAssertEqual(receipt.spaceID, firstID)
        XCTAssertEqual(receipt.profileID, profile)
        XCTAssertEqual(receipt.phase, .completed)
        XCTAssertEqual(receipt.linkCount, 2)
        XCTAssertEqual(receipt.missingCount, 1)
        let reviewedPage = try XCTUnwrap(first.pages.first { $0.id == receipt.pageID })
        XCTAssertEqual(reviewedPage.markdownBody, sample)
        XCTAssertNil(other.agentParticipants.first?.teammateLinkReview)

        let manager = SpaceManager()
        manager.modelContext = result.mainContext
        manager.spaces = spaces
        manager.activeSpaceId = firstID
        manager.activePageId = reviewedPage.id
        XCTAssertEqual(receipt.phase(for: manager.activePage), .completed)

        let differentPage = try XCTUnwrap(first.pages.first { $0.id != reviewedPage.id })
        differentPage.updatedAt = receipt.pageVersion
        manager.activePageId = differentPage.id
        XCTAssertEqual(manager.activePage?.id, differentPage.id)
        XCTAssertNil(receipt.phase(for: manager.activePage), "Matching timestamps cannot substitute for matching page IDs.")

        manager.activePageId = reviewedPage.id
        XCTAssertEqual(receipt.phase(for: manager.activePage), .completed)
        reviewedPage.updatedAt = receipt.pageVersion.addingTimeInterval(1)
        XCTAssertNil(receipt.phase(for: manager.activePage), "A newer version of the reviewed page requires a new review.")
    }

    func testReviewerQueueFullRejectsBeyondSixteenPendingReviews() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("review-full.store"))
        let spaceID = UUID(), profile = UUID()
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            let manager = SpaceManager()
            manager.modelContext = container.mainContext
            let space = SpaceModel(id: spaceID, name: "Queue Full Fixture", workspacePath: folder.path)
            container.mainContext.insert(space)
            manager.spaces = [space]
            manager.activeSpaceId = spaceID
            let reviewer = SpaceParticipant(displayName: "Queue Reviewer", kind: .botProfile,
                                            role: .agentTeammate, botProfileId: profile)
            let owner = SpaceParticipant(displayName: "Owner", kind: .humanLocal, role: .owner)
            space.participants = [owner, reviewer]
            let brief = SpaceTeammateDefinition(brief: "Check local links", tools: [], permission: .reviewOnly)
            try manager.saveTeammateDefinition(brief, for: reviewer.id, in: space)

            var pageIDs: [UUID] = []
            for index in 0..<17 {
                let page = manager.createPage(in: space, title: "Page \(index)", markdownBody: "Body \(index)")
                pageIDs.append(page.id)
            }
            for index in 0..<16 {
                try manager.queueTeammateLinkReview(pageID: pageIDs[index], memberID: reviewer.id, in: space)
            }
            XCTAssertEqual(reviewer.teammateLinkReviews.filter { $0.phase == .queued }.count, 16)
            XCTAssertThrowsError(try manager.queueTeammateLinkReview(pageID: pageIDs[16], memberID: reviewer.id, in: space)) { error in
                guard let te = error as? SpaceManager.TeammateLinkReviewError else {
                    XCTFail("Expected TeammateLinkReviewError, got \(error)"); return
                }
                XCTAssertEqual(te, .queueFull)
            }
            XCTAssertEqual(reviewer.teammateLinkReviews.filter { $0.phase == .queued }.count, 16)
        }
    }

    func testReviewerRetentionKeepsLastSixteenCompletedReports() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("review-retention.store"))
        let spaceID = UUID(), profile = UUID()
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            let manager = SpaceManager()
            manager.modelContext = container.mainContext
            let space = SpaceModel(id: spaceID, name: "Retention Fixture", workspacePath: folder.path)
            container.mainContext.insert(space)
            manager.spaces = [space]
            manager.activeSpaceId = spaceID
            let reviewer = SpaceParticipant(displayName: "Retention Reviewer", kind: .botProfile,
                                            role: .agentTeammate, botProfileId: profile)
            let owner = SpaceParticipant(displayName: "Owner", kind: .humanLocal, role: .owner)
            space.participants = [owner, reviewer]
            let brief = SpaceTeammateDefinition(brief: "Check local links", tools: [], permission: .reviewOnly)
            try manager.saveTeammateDefinition(brief, for: reviewer.id, in: space)

            // Batch 1: queue 16 (the pending cap), then complete them all.
            var batch1: [UUID] = []
            for index in 0..<16 {
                let page = manager.createPage(in: space, title: "Retention Page \(index)", markdownBody: "Retention body \(index)")
                batch1.append(page.id)
            }
            for pageID in batch1 {
                try manager.queueTeammateLinkReview(pageID: pageID, memberID: reviewer.id, in: space)
            }
            XCTAssertEqual(reviewer.teammateLinkReviews.filter { $0.phase == .queued }.count, 16)
            manager.activePageId = batch1.first
            await manager.resumeTeammateLinkReviews()
            await manager.resumeTeammateLinkReviews()
            XCTAssertEqual(reviewer.teammateLinkReviews.filter { $0.phase != .queued }.count, 16)

            // Batch 2: queue 16 more. Prior batch is completed (not queued), so this is allowed.
            var batch2: [UUID] = []
            for index in 16..<32 {
                let page = manager.createPage(in: space, title: "Retention Page \(index)", markdownBody: "Retention body \(index)")
                batch2.append(page.id)
            }
            for pageID in batch2 {
                try manager.queueTeammateLinkReview(pageID: pageID, memberID: reviewer.id, in: space)
            }
            XCTAssertEqual(reviewer.teammateLinkReviews.filter { $0.phase == .queued }.count, 16)
            manager.activePageId = batch2.first
            await manager.resumeTeammateLinkReviews()
            await manager.resumeTeammateLinkReviews()

            let allPageIDs = batch1 + batch2
            let retained = reviewer.teammateLinkReviews
            XCTAssertEqual(retained.count, 16, "Expected only the last 16 completed reports to be retained")
            XCTAssertTrue(retained.allSatisfy { $0.phase != .queued })
            let retainedPageIDs = Set(retained.map { $0.pageID })
            let lastSixteenPageIDs = Set(allPageIDs.suffix(16).map { $0 })
            XCTAssertEqual(retainedPageIDs, lastSixteenPageIDs)
            let firstSixteenPageIDs = Set(batch1.map { $0 })
            XCTAssertTrue(firstSixteenPageIDs.isDisjoint(with: retainedPageIDs))
        }
    }

    func testReviewerInputChangedWhenPageModifiedBetweenQueueAndComplete() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("review-inputchange.store"))
        let spaceID = UUID(), profile = UUID()
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            let manager = SpaceManager()
            manager.modelContext = container.mainContext
            let space = SpaceModel(id: spaceID, name: "Input Change Fixture", workspacePath: folder.path)
            container.mainContext.insert(space)
            manager.spaces = [space]
            manager.activeSpaceId = spaceID
            let reviewer = SpaceParticipant(displayName: "Input Change Reviewer", kind: .botProfile,
                                            role: .agentTeammate, botProfileId: profile)
            let owner = SpaceParticipant(displayName: "Owner", kind: .humanLocal, role: .owner)
            space.participants = [owner, reviewer]
            let brief = SpaceTeammateDefinition(brief: "Check local links", tools: [], permission: .reviewOnly)
            try manager.saveTeammateDefinition(brief, for: reviewer.id, in: space)

            let page = manager.createPage(in: space, title: "Input Change", markdownBody: "original")
            try manager.queueTeammateLinkReview(pageID: page.id, memberID: reviewer.id, in: space)
            let checkpoint = try XCTUnwrap(reviewer.teammateLinkReview)
            XCTAssertEqual(checkpoint.phase, .queued)
            XCTAssertEqual(checkpoint.pageVersion, page.updatedAt)

            manager.updatePage(page, markdownBody: "modified after queue")
            try container.mainContext.save()

            manager.activePageId = page.id
            await manager.resumeTeammateLinkReviews()

            let reviews = reviewer.teammateLinkReviews
            XCTAssertEqual(reviews.count, 1)
            XCTAssertEqual(reviews.first?.phase, .inputChanged)
            XCTAssertNil(reviews.first?.linkCount)
            XCTAssertNil(reviews.first?.missingCount)
        }
    }

    func testSpaceTeammateDefinitionRejectsOtherMembershipAndInvalidBrief() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let manager = SpaceManager()
        manager.modelContext = context
        let first = SpaceModel(name: "First Fixture"), other = SpaceModel(name: "Other Fixture")
        context.insert(first)
        context.insert(other)
        let member = SpaceParticipant(displayName: "Local Bot", kind: .botProfile,
                                      role: .agentTeammate, botProfileId: UUID())
        let human = SpaceParticipant(displayName: "Fixture Human", kind: .humanLocal, role: .owner)
        let external = SpaceParticipant(displayName: "Remote Bot", kind: .remoteA2AAgent,
                                        role: .agentTeammate, botProfileId: UUID())
        first.participants = [member, human, external]
        try context.save()

        let valid = SpaceTeammateDefinition(brief: "Review fixture", tools: [], permission: .reviewOnly)
        let blank = SpaceTeammateDefinition(brief: "  ", tools: [], permission: .draftForReview)
        try manager.saveTeammateDefinition(valid, for: member.id, in: first)
        XCTAssertThrowsError(try manager.saveTeammateDefinition(valid, for: member.id, in: other))
        XCTAssertThrowsError(try manager.saveTeammateDefinition(valid, for: human.id, in: first))
        XCTAssertThrowsError(try manager.saveTeammateDefinition(valid, for: external.id, in: first))
        XCTAssertThrowsError(try manager.saveTeammateDefinition(blank, for: member.id, in: first))
        XCTAssertEqual(member.teammateDefinition, valid)
        XCTAssertEqual(member.teammateDefinition?.tools, [])
        XCTAssertNil(human.teammateDefinitionData)
        XCTAssertNil(external.teammateDefinitionData)
        XCTAssertFalse(context.hasChanges)
    }

    func testSpaceSeedingAndParticipantSync() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let orchestrator = AgentOrchestrator()
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        botManager.modelContext = context
        botManager.loadBotsFromDisk()

        let spaceManager = SpaceManager(orchestrator: orchestrator, botManager: botManager)
        spaceManager.modelContext = context
        spaceManager.loadSpacesFromDisk()

        XCTAssertEqual(spaceManager.spaces.count, 1)
        let hq = try XCTUnwrap(spaceManager.activeSpace)
        XCTAssertEqual(hq.name, "Apex HQ")
        XCTAssertEqual(hq.sortedChannels.map(\.name), ["general", "architecture", "ship-room"])
        XCTAssertEqual(hq.humanParticipants.count, 1)
        XCTAssertEqual(hq.agentParticipants.count, botManager.allBots.count)
        XCTAssertEqual(hq.pages.count, 1)
    }

    func testMentionExtractionAndHumanToHumanSilence() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let orchestrator = AgentOrchestrator()
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        botManager.modelContext = context
        botManager.loadBotsFromDisk()

        let spaceManager = SpaceManager(orchestrator: orchestrator, botManager: botManager)
        spaceManager.modelContext = context
        spaceManager.loadSpacesFromDisk()

        let space = try XCTUnwrap(spaceManager.activeSpace)
        let general = try XCTUnwrap(space.sortedChannels.first)

        // Add a second human user
        let alex = spaceManager.addHumanParticipant(
            to: space,
            displayName: "Alex Rivera",
            handle: "alex",
            roleTitle: "iOS Lead",
            role: .member,
            isRemote: true
        )
        XCTAssertEqual(alex.handle, "alex")
        XCTAssertEqual(space.humanParticipants.count, 2)

        // 1. Mentioning only a human (@alex) must return ZERO bots (human-to-human awareness)
        let targetsForHumanChat = spaceManager.resolveTargetBots(
            for: "Hey @alex can you check the new SwiftUI layout?",
            in: space,
            channel: general,
            senderKind: .human
        )
        XCTAssertTrue(targetsForHumanChat.isEmpty, "Bots must stay silent when a human tags only another human")

        // 2. Mentioning a specific bot (@code-architect) routes only to Code Architect
        let targetsForSingleBot = spaceManager.resolveTargetBots(
            for: "Hey @code-architect please review our actor isolation.",
            in: space,
            channel: general,
            senderKind: .human
        )
        XCTAssertEqual(targetsForSingleBot.map(\.name), ["Code Architect"])

        // 3. Mentioning @all routes to all bots in the Space
        let targetsForAll = spaceManager.resolveTargetBots(
            for: "@all share your status updates for the release.",
            in: space,
            channel: general,
            senderKind: .human
        )
        XCTAssertEqual(targetsForAll.count, botManager.allBots.count)
    }

    func testBotToBotChainedMentions() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let orchestrator = AgentOrchestrator()
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        botManager.modelContext = context
        botManager.loadBotsFromDisk()

        let spaceManager = SpaceManager(orchestrator: orchestrator, botManager: botManager)
        spaceManager.modelContext = context
        spaceManager.loadSpacesFromDisk()

        let space = try XCTUnwrap(spaceManager.activeSpace)
        let general = try XCTUnwrap(space.sortedChannels.first)

        // Bot message tagging another bot (@CodeArchitect) should resolve target bots
        let targetsFromBot = spaceManager.resolveTargetBots(
            for: "I have prepared the spec. @CodeArchitect please review and implement.",
            in: space,
            channel: general,
            senderKind: .bot
        )
        XCTAssertEqual(targetsFromBot.map(\.name), ["Code Architect"])

        // Bot message tagging multiple bots (@Researcher and @Automator)
        let multipleTargetsFromBot = spaceManager.resolveTargetBots(
            for: "@Researcher please find documentation, and @Automator run the test suite.",
            in: space,
            channel: general,
            senderKind: .bot
        )
        XCTAssertTrue(multipleTargetsFromBot.contains(where: { $0.name == "Researcher" }))
        XCTAssertTrue(multipleTargetsFromBot.contains(where: { $0.name == "Automator" }))

        // Bot message with no @mentions returns empty (prevents infinite broadcast chatter)
        let unpromptedBotMessage = spaceManager.resolveTargetBots(
            for: "Here is my final report for the sprint.",
            in: space,
            channel: general,
            senderKind: .bot
        )
        XCTAssertTrue(unpromptedBotMessage.isEmpty)
    }

    func testRoleBasedOllamaModelTiers() throws {
        let apexBot = BotProfile(name: "Apex", title: "General Assistant", descriptionText: "Assistant")
        let archBot = BotProfile(name: "Code Architect", title: "Senior Engineer", descriptionText: "Swift code")
        let resBot = BotProfile(name: "Researcher", title: "Deep Research Specialist", descriptionText: "Research")
        let autoBot = BotProfile(name: "Automator", title: "macOS System Automator", descriptionText: "Automations")

        // 1. General fast response bot
        XCTAssertEqual(ModelRegistry.ollamaModel(for: apexBot), ModelRegistry.defaultFastOllamaModel)

        // 2. Code Architect routes to coding model
        XCTAssertEqual(ModelRegistry.ollamaModel(for: archBot), ModelRegistry.defaultCodingOllamaModel)

        // 3. Researcher routes to deep research model
        XCTAssertEqual(ModelRegistry.ollamaModel(for: resBot), ModelRegistry.defaultResearchOllamaModel)

        // 4. Automator routes to automation model
        XCTAssertEqual(ModelRegistry.ollamaModel(for: autoBot), ModelRegistry.defaultAutomationOllamaModel)

        // 5. Explicit user override takes priority
        apexBot.ollamaModelOverride = "custom-llama:latest"
        XCTAssertEqual(ModelRegistry.ollamaModel(for: apexBot), "custom-llama:latest")
    }

    func testRemoteHumanMessageAndSharedPagesAndSnapshotExport() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let orchestrator = AgentOrchestrator()
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        botManager.modelContext = context
        botManager.loadBotsFromDisk()

        let spaceManager = SpaceManager(orchestrator: orchestrator, botManager: botManager)
        spaceManager.modelContext = context
        spaceManager.loadSpacesFromDisk()

        let space = try XCTUnwrap(spaceManager.activeSpace)
        let general = try XCTUnwrap(space.sortedChannels.first)

        // Post local human message without triggering LLM network call
        let rootMsg = try XCTUnwrap(
            spaceManager.postHumanMessage(
                "Starting sprint planning in #general",
                in: general,
                triggerAgents: false
            )
        )

        // Post thread reply
        let replyMsg = try XCTUnwrap(
            spaceManager.postHumanMessage(
                "Adding acceptance criteria to the thread",
                in: general,
                threadParentId: rootMsg.id,
                triggerAgents: false
            )
        )
        XCTAssertEqual(general.threadReplies(for: rootMsg.id).map(\.id), [replyMsg.id])

        // Simulate remote human message payload ( mentioning another human so no LLM turn starts)
        let ownerHandle = try XCTUnwrap(space.humanParticipants.first?.handle)
        let payload = SpaceMessagePostPayload(
            spaceId: space.id,
            channelId: general.id,
            senderName: "Sam Taylor",
            senderHandle: "sam",
            content: "Hey @\(ownerHandle) I just joined from my MacBook!"
        )
        let remoteMsg = try XCTUnwrap(spaceManager.receiveRemoteHumanMessage(payload))
        XCTAssertEqual(remoteMsg.senderHandle, "sam")
        XCTAssertTrue(space.humanParticipants.contains(where: { $0.handle == "sam" }))

        // Create and update a Shared SpacePage
        let page = spaceManager.createPage(
            in: space,
            title: "Architecture ADR-01",
            markdownBody: "## Decision\nUse SwiftData + Network.framework for Spaces.",
            authorName: "Sam Taylor"
        )
        spaceManager.updatePage(page, markdownBody: "## Decision\nApproved by team.", editorName: "Sam Taylor")
        XCTAssertEqual(page.markdownBody, "## Decision\nApproved by team.")

        // Verify JSON snapshot export for CollaborativeServer
        let snapshots = spaceManager.exportSpacesSnapshot()
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots[0].name, "Apex HQ")
        XCTAssertTrue(snapshots[0].participants.contains(where: { $0.handle == "sam" }))
        XCTAssertTrue(snapshots[0].pages.contains(where: { $0.title == "Architecture ADR-01" }))
    }

    // MARK: - #330 Teammate Background Queue: Claim-Once, Checkpoint Resume, Handback & Stale Auth

    private func makeDiskSpaceFixture(
        name: String
    ) throws -> (URL, Schema, ModelConfiguration, ModelContainer, SpaceManager, SpaceModel, SpaceParticipant, SpaceParticipant) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("apex330-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("\(name).store"))
        let container = try ModelContainer(for: schema, configurations: [config])
        let manager = SpaceManager()
        manager.modelContext = container.mainContext
        let space = SpaceModel(name: "Fixture \(name)", workspacePath: folder.path)
        container.mainContext.insert(space)
        manager.spaces = [space]
        manager.activeSpaceId = space.id
        let owner = SpaceParticipant(displayName: "Owner", kind: .humanLocal, role: .owner)
        let reviewer = SpaceParticipant(displayName: "Reviewer", kind: .botProfile,
                                        role: .agentTeammate, botProfileId: UUID())
        space.participants = [owner, reviewer]
        let brief = SpaceTeammateDefinition(brief: "Verify links", tools: [], permission: .reviewOnly)
        try manager.saveTeammateDefinition(brief, for: reviewer.id, in: space)
        return (folder, schema, config, container, manager, space, owner, reviewer)
    }

    func testReviewerClaimOnceRejectsDuplicateAndCompletedClaims() async throws {
        let (folder, schema, config, container, manager, space, _, reviewer) = try makeDiskSpaceFixture(name: "claim-once")
        defer { try? FileManager.default.removeItem(at: folder) }

        let page = manager.createPage(in: space, title: "Claim Page", markdownBody: "[[Target]]")
        _ = manager.createPage(in: space, title: "Target", markdownBody: "target body")
        try manager.queueTeammateLinkReview(pageID: page.id, memberID: reviewer.id, in: space)
        let queued = try XCTUnwrap(reviewer.teammateLinkReview)
        XCTAssertEqual(queued.phase, .queued)
        XCTAssertNil(queued.claimToken)

        let claimed = try manager.claimTeammateLinkReview(reviewID: queued.id, memberID: reviewer.id, in: space)
        XCTAssertEqual(claimed.phase, .claimed)
        XCTAssertNotNil(claimed.claimToken)
        XCTAssertEqual(claimed.checkpointStep, 0)
        XCTAssertTrue(claimed.isPending)

        // Duplicate claim on same context must fail with .alreadyClaimed.
        XCTAssertThrowsError(try manager.claimTeammateLinkReview(reviewID: queued.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .alreadyClaimed)
        }

        // Duplicate enqueue while claimed must fail with .pending.
        XCTAssertThrowsError(try manager.queueTeammateLinkReview(pageID: page.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .pending)
        }

        // Cross-context claim against persisted store must also fail with .alreadyClaimed.
        let otherContainer = try ModelContainer(for: schema, configurations: [config])
        let otherManager = SpaceManager()
        otherManager.modelContext = otherContainer.mainContext
        let otherSpaces = try otherContainer.mainContext.fetch(FetchDescriptor<SpaceModel>())
        let otherSpace = try XCTUnwrap(otherSpaces.first { $0.id == space.id })
        let otherReviewer = try XCTUnwrap(otherSpace.participants.first { $0.id == reviewer.id })
        XCTAssertThrowsError(try otherManager.claimTeammateLinkReview(
            reviewID: queued.id, memberID: otherReviewer.id, in: otherSpace
        )) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .alreadyClaimed)
        }

        // Complete the review, then verify claiming a completed review fails with .alreadyClaimed.
        await manager.resumeTeammateLinkReviews()
        let finished = try XCTUnwrap(reviewer.teammateLinkReviews.first { $0.id == queued.id })
        XCTAssertEqual(finished.phase, .completed)
        XCTAssertThrowsError(try manager.claimTeammateLinkReview(reviewID: queued.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .alreadyClaimed)
        }
        XCTAssertNotNil(container.mainContext)
    }

    func testReviewerCheckpointResumeAfterDiskReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("apex330-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let config = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("resume.store"))
        let spaceID = UUID()
        var reviewID: UUID?
        var savedClaimToken: UUID?

        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            let manager = SpaceManager()
            manager.modelContext = container.mainContext
            let space = SpaceModel(id: spaceID, name: "Resume Fixture", workspacePath: folder.path)
            container.mainContext.insert(space)
            manager.spaces = [space]
            manager.activeSpaceId = spaceID
            let owner = SpaceParticipant(displayName: "Owner", kind: .humanLocal, role: .owner)
            let reviewer = SpaceParticipant(displayName: "Reviewer", kind: .botProfile,
                                            role: .agentTeammate, botProfileId: UUID())
            space.participants = [owner, reviewer]
            let brief = SpaceTeammateDefinition(brief: "Check links", tools: [], permission: .reviewOnly)
            try manager.saveTeammateDefinition(brief, for: reviewer.id, in: space)

            let page = manager.createPage(in: space, title: "Source", markdownBody: "[[Exists]] and [[Missing]]")
            _ = manager.createPage(in: space, title: "Exists", markdownBody: "ok")
            try manager.queueTeammateLinkReview(pageID: page.id, memberID: reviewer.id, in: space)
            let queued = try XCTUnwrap(reviewer.teammateLinkReview)
            reviewID = queued.id

            let claimed = try manager.claimTeammateLinkReview(reviewID: queued.id, memberID: reviewer.id, in: space)
            savedClaimToken = claimed.claimToken
            let checkpointed = try manager.checkpointTeammateLinkReview(
                reviewID: claimed.id,
                claimToken: try XCTUnwrap(claimed.claimToken),
                step: 1,
                linkCount: 2,
                missingCount: 1,
                memberID: reviewer.id,
                in: space
            )
            XCTAssertEqual(checkpointed.phase, .claimed)
            XCTAssertEqual(checkpointed.checkpointStep, 1)
            XCTAssertEqual(checkpointed.extractedLinkCount, 2)
            XCTAssertEqual(checkpointed.extractedMissingCount, 1)
        }

        // Reopen fresh container simulating interruption/restart mid-run.
        let reopened = try ModelContainer(for: schema, configurations: [config])
        let resumedManager = SpaceManager()
        resumedManager.modelContext = reopened.mainContext
        resumedManager.spaces = try reopened.mainContext.fetch(FetchDescriptor<SpaceModel>())
        let space = try XCTUnwrap(resumedManager.spaces.first { $0.id == spaceID })
        let reviewer = try XCTUnwrap(space.agentParticipants.first)
        let beforeResume = try XCTUnwrap(reviewer.teammateLinkReviews.first { $0.id == reviewID })
        XCTAssertEqual(beforeResume.phase, .claimed)
        XCTAssertEqual(beforeResume.claimToken, savedClaimToken)
        XCTAssertEqual(beforeResume.checkpointStep, 1)

        await resumedManager.resumeTeammateLinkReviews()
        await resumedManager.resumeTeammateLinkReviews()

        let reviews = reviewer.teammateLinkReviews
        XCTAssertEqual(reviews.count, 1)
        let completed = try XCTUnwrap(reviews.first)
        XCTAssertEqual(completed.id, reviewID)
        XCTAssertEqual(completed.phase, .completed)
        XCTAssertEqual(completed.checkpointStep, 2)
        XCTAssertEqual(completed.linkCount, 2)
        XCTAssertEqual(completed.missingCount, 1)
        XCTAssertNil(completed.claimToken)
        XCTAssertTrue(completed.needsOwnerReview)
    }

    func testReviewerHandbackRequiresReviewAndNeverMutatesSharedWork() async throws {
        let (folder, _, _, container, manager, space, owner, reviewer) = try makeDiskSpaceFixture(name: "handback")
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNotNil(container.mainContext)

        let page = manager.createPage(
            in: space,
            title: "Shared Spec",
            markdownBody: "Spec links [[Missing Target]]",
            authorName: "Owner"
        )
        let originalTitle = page.title
        let originalBody = page.markdownBody
        let originalUpdatedAt = page.updatedAt
        let originalEditor = page.lastEditedByName
        let originalProposalCount = space.proposals.count

        try manager.queueTeammateLinkReview(pageID: page.id, memberID: reviewer.id, in: space)
        await manager.resumeTeammateLinkReviews()

        let report = try XCTUnwrap(reviewer.teammateLinkReview)
        XCTAssertEqual(report.phase, .completed)
        XCTAssertEqual(report.linkCount, 1)
        XCTAssertEqual(report.missingCount, 1)
        XCTAssertTrue(report.needsOwnerReview)
        XCTAssertNil(report.reviewedAt)
        XCTAssertNil(report.reviewedByID)

        // Shared page and proposals must be completely untouched.
        XCTAssertEqual(page.title, originalTitle)
        XCTAssertEqual(page.markdownBody, originalBody)
        XCTAssertEqual(page.updatedAt, originalUpdatedAt)
        XCTAssertEqual(page.lastEditedByName, originalEditor)
        XCTAssertEqual(space.proposals.count, originalProposalCount)

        // Explicit owner handback review acknowledges the report without changing shared work.
        try manager.acknowledgeTeammateLinkReview(reviewID: report.id, memberID: reviewer.id, in: space)
        let acknowledged = try XCTUnwrap(reviewer.teammateLinkReview)
        XCTAssertFalse(acknowledged.needsOwnerReview)
        XCTAssertNotNil(acknowledged.reviewedAt)
        XCTAssertEqual(acknowledged.reviewedByID, owner.id)
        XCTAssertEqual(page.title, originalTitle)
        XCTAssertEqual(page.markdownBody, originalBody)
        XCTAssertEqual(page.updatedAt, originalUpdatedAt)
        XCTAssertEqual(page.lastEditedByName, originalEditor)
        XCTAssertEqual(space.proposals.count, originalProposalCount)
    }

    func testReviewerStaleAuthorizationAndDuplicateAcknowledgeRejected() async throws {
        let (folder, _, _, container, manager, space, _, reviewer) = try makeDiskSpaceFixture(name: "stale-auth")
        defer { try? FileManager.default.removeItem(at: folder) }

        let page = manager.createPage(in: space, title: "Auth Page", markdownBody: "[[One]]")
        try manager.queueTeammateLinkReview(pageID: page.id, memberID: reviewer.id, in: space)
        let queued = try XCTUnwrap(reviewer.teammateLinkReview)

        // Cannot acknowledge a queued review.
        XCTAssertThrowsError(try manager.acknowledgeTeammateLinkReview(reviewID: queued.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .staleAuthorization)
        }

        let claimed = try manager.claimTeammateLinkReview(reviewID: queued.id, memberID: reviewer.id, in: space)
        // Wrong claim token rejected.
        XCTAssertThrowsError(try manager.checkpointTeammateLinkReview(
            reviewID: claimed.id,
            claimToken: UUID(),
            step: 1,
            linkCount: 1,
            missingCount: 1,
            memberID: reviewer.id,
            in: space
        )) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .staleAuthorization)
        }

        // Cannot acknowledge a claimed review before handback.
        XCTAssertThrowsError(try manager.acknowledgeTeammateLinkReview(reviewID: claimed.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .staleAuthorization)
        }

        // Clearing teammate definition invalidates checkpoint authorization.
        let savedDefinition = reviewer.teammateDefinitionData
        reviewer.teammateDefinitionData = nil
        try container.mainContext.save()
        XCTAssertThrowsError(try manager.checkpointTeammateLinkReview(
            reviewID: claimed.id,
            claimToken: try XCTUnwrap(claimed.claimToken),
            step: 1,
            linkCount: 1,
            missingCount: 1,
            memberID: reviewer.id,
            in: space
        )) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .staleAuthorization)
        }
        reviewer.teammateDefinitionData = savedDefinition
        try container.mainContext.save()

        await manager.resumeTeammateLinkReviews()
        let report = try XCTUnwrap(reviewer.teammateLinkReview)
        XCTAssertEqual(report.phase, .completed)

        // Wrong activeSpace rejects acknowledge.
        let otherSpace = SpaceModel(name: "Other Space", workspacePath: folder.path)
        container.mainContext.insert(otherSpace)
        manager.spaces.append(otherSpace)
        manager.activeSpaceId = otherSpace.id
        XCTAssertThrowsError(try manager.acknowledgeTeammateLinkReview(reviewID: report.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .staleAuthorization)
        }
        manager.activeSpaceId = space.id

        // Valid owner acknowledge succeeds once; duplicate acknowledge is rejected.
        try manager.acknowledgeTeammateLinkReview(reviewID: report.id, memberID: reviewer.id, in: space)
        XCTAssertThrowsError(try manager.acknowledgeTeammateLinkReview(reviewID: report.id, memberID: reviewer.id, in: space)) { error in
            XCTAssertEqual(error as? SpaceManager.TeammateLinkReviewError, .staleAuthorization)
        }
    }
}
