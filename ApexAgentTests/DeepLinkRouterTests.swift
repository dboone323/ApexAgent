import Testing
import Foundation
import SwiftData
@testable import ApexAgentCore

@Suite("DeepLinkRouterTests", .serialized)
struct DeepLinkRouterTests {

    @Test func parsesAllValidDeepLinkRoutes() throws {
        let chatURL = try #require(URL(string: "apexagent://chat/conv-123"))
        #expect(DeepLinkRouter.parse(chatURL) == .success(.chat(id: "conv-123")))

        let routineURL = try #require(URL(string: "apexagent://routine/daily-triage"))
        #expect(DeepLinkRouter.parse(routineURL) == .success(.routine(id: "daily-triage")))

        let skillURL = try #require(URL(string: "apexagent://skill/git-audit"))
        #expect(DeepLinkRouter.parse(skillURL) == .success(.skill(name: "git-audit")))

        let diagnosticsURL = try #require(URL(string: "apexagent://diagnostics"))
        #expect(DeepLinkRouter.parse(diagnosticsURL) == .success(.diagnostics))

        let settingsURL = try #require(URL(string: "apexagent://settings"))
        #expect(DeepLinkRouter.parse(settingsURL) == .success(.settings))

        let commandURL = try #require(URL(string: "apexagent://command/compact"))
        #expect(DeepLinkRouter.parse(commandURL) == .success(.command(name: "compact")))
    }

    @Test func rejectsMalformedAndUnknownDeepLinksWithStructuredErrors() throws {
        let httpsURL = try #require(URL(string: "https://example.com/chat/1"))
        #expect(DeepLinkRouter.parse(httpsURL) == .failure(.unsupportedScheme("https")))

        let emptyRouteURL = try #require(URL(string: "apexagent://"))
        #expect(DeepLinkRouter.parse(emptyRouteURL) == .failure(.missingRoute))

        let unknownRouteURL = try #require(URL(string: "apexagent://unknown/target"))
        #expect(DeepLinkRouter.parse(unknownRouteURL) == .failure(.unknownRoute("unknown")))

        for route in ["chat", "routine", "skill", "command"] {
            let missingIdURL = try #require(URL(string: "apexagent://\(route)"))
            #expect(DeepLinkRouter.parse(missingIdURL) == .failure(.missingIdentifier(route: route)))

            let slashOnlyURL = try #require(URL(string: "apexagent://\(route)/"))
            #expect(DeepLinkRouter.parse(slashOnlyURL) == .failure(.missingIdentifier(route: route)))
        }
    }

    @Test func urlBuilderRoundTripsAllDestinations() {
        let destinations: [DeepLinkDestination] = [
            .chat(id: "abc-999"),
            .routine(id: "nightly-build"),
            .skill(name: "swift-concurrency"),
            .diagnostics,
            .settings,
            .command(name: "clear")
        ]
        for destination in destinations {
            let built = DeepLinkRouter.url(for: destination)
            #expect(DeepLinkRouter.parse(built) == .success(destination))
        }
    }

    @Test func localSpaceLinksAcceptOnlyOneUUID() throws {
        let id = try #require(UUID(uuidString: "64518E50-3052-49D3-8C9A-4F8332FD22F2"))
        let route = DeepLinkDestination.space(id: id)
        let url = DeepLinkRouter.url(for: route)
        #expect(url.absoluteString == "apexagent://space/\(id.uuidString)")
        #expect(DeepLinkRouter.parse(url) == .success(route))
        let audited = DeepLinkRouteGate.evaluateURL(url)
        #expect(audited.action.route == "space")
        #expect(audited.action.destination == route)
        #expect(audited.violations.isEmpty)
        let lowercase = try #require(URL(string: url.absoluteString.lowercased()))
        #expect(DeepLinkRouter.parse(lowercase) == .success(route))

        for source in [
            "apexagent://space",
            "apexagent://space/local-name",
            "\(url.absoluteString)/another-segment",
            "\(url.absoluteString)?display=compact",
            "\(url.absoluteString)#header"
        ] {
            let unsupported = try #require(URL(string: source))
            #expect(DeepLinkRouter.parse(unsupported) == .failure(.invalidSpaceDestination))
        }
    }

    @Test @MainActor func spaceLinkSelectsOnlyAnExistingLocalSpace() throws {
        let schema = Schema([SpaceModel.self, SpaceParticipant.self, SpaceChannel.self,
                             SpaceMessage.self, SpacePage.self, SpacePageProposal.self])
        let store = try ModelContainer(
            for: schema, configurations: [.init(schema: schema, isStoredInMemoryOnly: true)]
        )
        let writer = ModelContext(store)
        let first = SpaceModel(name: "Synthetic Alpha")
        let second = SpaceModel(name: "Synthetic Beta")
        let channel = SpaceChannel(name: "Beta notes")
        writer.insert(first)
        writer.insert(second)
        writer.insert(channel)
        channel.space = second
        try writer.save()

        let manager = SpaceManager()
        manager.modelContext = ModelContext(store)
        manager.loadSpacesFromDisk()
        try #require(manager.selectLocalSpace(id: first.id))

        let navigation = DeepLinkNavigationState()
        let chatID = UUID().uuidString
        let chatLink = DeepLinkRouter.url(for: .chat(id: chatID))
        let spaceLink = DeepLinkRouter.url(for: .space(id: second.id))

        #expect(navigation.handle(chatLink) == .success(.chat(id: chatID)))
        #expect(navigation.activeChatId == chatID)
        #expect(navigation.handle(spaceLink) == .success(.space(id: second.id)))
        try #require(navigation.selectPendingLocalSpace(using: manager))
        #expect(manager.activeSpaceId == second.id)
        #expect(manager.activeChannelId == channel.id)
        #expect(navigation.pendingSpaceID == nil)
        #expect(navigation.activeChatId == nil, "A successful Space switch must let SwiftUI observe the same chat ID again.")
        #expect(!navigation.selectPendingLocalSpace(using: manager))

        #expect(navigation.handle(chatLink) == .success(.chat(id: chatID)))
        #expect(navigation.activeChatId == chatID)

        let unknownLink = DeepLinkRouter.url(for: .space(id: UUID()))
        _ = navigation.handle(unknownLink)
        #expect(!navigation.selectPendingLocalSpace(using: manager))
        #expect(navigation.pendingSpaceID == nil)
        #expect(navigation.activeChatId == chatID, "An unknown Space must not invalidate the current chat link.")
        #expect(manager.activeSpaceId == second.id)
        #expect(manager.activeChannelId == channel.id)
        #expect(manager.spaces.count == 2)

        _ = navigation.handle(spaceLink)
        #expect(navigation.selectPendingLocalSpace(using: manager))
        #expect(navigation.pendingSpaceID == nil)
    }

    @Test @MainActor func navigationStateAppliesEachDestinationAndCapturesErrors() throws {
        let nav = DeepLinkNavigationState()

        _ = nav.handle(try #require(URL(string: "apexagent://chat/session-42")))
        #expect(nav.activeChatId == "session-42")
        #expect(nav.lastDestination == .chat(id: "session-42"))
        #expect(nav.lastError == nil)

        _ = nav.handle(try #require(URL(string: "apexagent://routine/routine-7")))
        #expect(nav.selectedRoutineId == "routine-7")
        #expect(nav.showSettings == true)

        nav.reset()

        _ = nav.handle(try #require(URL(string: "apexagent://skill/code-review")))
        #expect(nav.selectedSkillName == "code-review")
        #expect(nav.showSettings == true)

        _ = nav.handle(try #require(URL(string: "apexagent://diagnostics")))
        #expect(nav.showDiagnostics == true)

        _ = nav.handle(try #require(URL(string: "apexagent://settings")))
        #expect(nav.showSettings == true)

        _ = nav.handle(try #require(URL(string: "apexagent://command/audit")))
        #expect(nav.lastExecutedCommand == "audit")

        let badResult = nav.handle(try #require(URL(string: "apexagent://bogus")))
        #expect(badResult == .failure(.unknownRoute("bogus")))
        #expect(nav.lastError == .unknownRoute("bogus"))

        nav.reset()
        #expect(nav.activeChatId == nil)
        #expect(nav.showDiagnostics == false)
        #expect(nav.showSettings == false)
        #expect(nav.lastError == nil)
    }
}
