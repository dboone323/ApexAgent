import Foundation
import Observation

// MARK: - Deep Link Router & Navigation State (Batch 24)

/// Validated destination parsed from an `apexagent://` URL.
public enum DeepLinkDestination: Sendable, Equatable {
    case chat(id: String)
    case space(id: UUID)
    case routine(id: String)
    case skill(name: String)
    case diagnostics
    case verification(runId: String? = nil)
    case settings
    case command(name: String)
}

/// Structured routing error for malformed or unknown deep links.
public enum DeepLinkError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedScheme(String?)
    case missingRoute
    case unknownRoute(String)
    case missingIdentifier(route: String)
    case invalidSpaceDestination

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let scheme):
            return "Unsupported URL scheme '\(scheme ?? "nil")'; expected 'apexagent'."
        case .missingRoute:
            return "Deep link is missing a target route."
        case .unknownRoute(let route):
            return "Unknown deep link route '\(route)'."
        case .invalidSpaceDestination:
            return "A Space link requires exactly one Space UUID and no parameters."
        case .missingIdentifier(let route):
            return "Deep link route '\(route)' requires a non-empty identifier."
        }
    }
}

/// Pure parser and URL builder for `apexagent://` deep links.
public enum DeepLinkRouter {
    public static let scheme = "apexagent"

    /// Parses a `URL` into a `DeepLinkDestination` or returns a structured `DeepLinkError`.
    public static func parse(_ url: URL) -> Result<DeepLinkDestination, DeepLinkError> {
        guard let urlScheme = url.scheme?.lowercased(), urlScheme == scheme else {
            return .failure(.unsupportedScheme(url.scheme))
        }

        let rawHost = (url.host(percentEncoded: false) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pathSegments = url.pathComponents
            .filter { $0 != "/" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let route: String
        let remainder: [String]
        if !rawHost.isEmpty {
            route = rawHost.lowercased()
            remainder = pathSegments
        } else if let first = pathSegments.first {
            route = first.lowercased()
            remainder = Array(pathSegments.dropFirst())
        } else {
            return .failure(.missingRoute)
        }

        switch route {
        case "chat":
            guard let id = remainder.first, !id.isEmpty else {
                return .failure(.missingIdentifier(route: "chat"))
            }
            return .success(.chat(id: id))

        case "space":
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host?.lowercased() == "space",
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.percentEncodedQuery == nil, parts.percentEncodedFragment == nil,
                  parts.percentEncodedPath.count == 37, parts.percentEncodedPath.hasPrefix("/"),
                  let id = UUID(uuidString: String(parts.percentEncodedPath.dropFirst())),
                  parts.percentEncodedPath.dropFirst().lowercased() == id.uuidString.lowercased() else {
                return .failure(.invalidSpaceDestination)
            }
            return .success(.space(id: id))

        case "routine":
            guard let id = remainder.first, !id.isEmpty else {
                return .failure(.missingIdentifier(route: "routine"))
            }
            return .success(.routine(id: id))

        case "skill":
            guard let name = remainder.first, !name.isEmpty else {
                return .failure(.missingIdentifier(route: "skill"))
            }
            return .success(.skill(name: name))

        case "diagnostics":
            return .success(.diagnostics)

        case "verification", "verify":
            let runId = remainder.first
            return .success(.verification(runId: runId))

        case "settings":
            return .success(.settings)

        case "command":
            guard let name = remainder.first, !name.isEmpty else {
                return .failure(.missingIdentifier(route: "command"))
            }
            return .success(.command(name: name))

        default:
            return .failure(.unknownRoute(route))
        }
    }

    /// Constructs a canonical `apexagent://` URL for the given destination.
    public static func url(for destination: DeepLinkDestination) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        switch destination {
        case .chat(let id):
            components.host = "chat"
            components.path = "/\(id)"
        case .space(let id):
            components.host = "space"
            components.path = "/\(id.uuidString)"
        case .routine(let id):
            components.host = "routine"
            components.path = "/\(id)"
        case .skill(let name):
            components.host = "skill"
            components.path = "/\(name)"
        case .diagnostics:
            components.host = "diagnostics"
        case .verification(let runId):
            components.host = "verification"
            if let runId = runId {
                components.path = "/\(runId)"
            }
        case .settings:
            components.host = "settings"
        case .command(let name):
            components.host = "command"
            components.path = "/\(name)"
        }
        return components.url ?? URL(string: "apexagent://diagnostics")!
    }
}

/// Observable navigation state driven by incoming `apexagent://` deep links.
@Observable
@MainActor
public final class DeepLinkNavigationState {
    public static let shared = DeepLinkNavigationState()

    public var activeChatId: String?
    public private(set) var pendingSpaceID: UUID?
    public var selectedRoutineId: String?
    public var selectedSkillName: String?
    public var showDiagnostics = false
    public var showVerification = false
    public var showSettings = false
    public var lastExecutedCommand: String?
    public var lastDestination: DeepLinkDestination?
    public var lastError: DeepLinkError?

    public init() {}

    /// Parses and applies an incoming URL to the navigation state.
    @discardableResult
    public func handle(_ url: URL) -> Result<DeepLinkDestination, DeepLinkError> {
        let result = DeepLinkRouter.parse(url)
        switch result {
        case .success(let destination):
            lastError = nil
            lastDestination = destination
            apply(destination)
            if case .space = destination {
                AppLog.info(.ui, "Handled local Space navigation link")
            } else {
                AppLog.info(.ui, "Handled deep link: \(url.absoluteString)")
            }
        case .failure(let error):
            lastError = error
            if error == .invalidSpaceDestination {
                AppLog.error(.ui, "Rejected malformed local Space navigation link", error: error)
            } else {
                AppLog.error(.ui, "Rejected malformed deep link: \(url.absoluteString)", error: error)
            }
        }
        return result
    }

    public func apply(_ destination: DeepLinkDestination) {
        switch destination {
        case .chat(let id):
            pendingSpaceID = nil
            activeChatId = id
        case .space(let id):
            pendingSpaceID = id
        case .routine(let id):
            selectedRoutineId = id
            showSettings = true
            NotificationCenter.default.post(name: .showSettingsSheet, object: nil)
        case .skill(let name):
            selectedSkillName = name
            showSettings = true
            NotificationCenter.default.post(name: .showSettingsSheet, object: nil)
        case .diagnostics:
            showDiagnostics = true
            NotificationCenter.default.post(name: .showDiagnosticsSheet, object: nil)
        case .verification(let runId):
            showVerification = true
            NotificationCenter.default.post(name: .showVerificationSheet, object: runId)
        case .settings:
            showSettings = true
            NotificationCenter.default.post(name: .showSettingsSheet, object: nil)
        case .command(let name):
            lastExecutedCommand = name
        }
    }

    /// Consume a Space request only after the local store has loaded.
    func selectPendingLocalSpace(using spaceManager: SpaceManager) -> Bool {
        guard spaceManager.modelContext != nil, let id = pendingSpaceID else { return false }
        pendingSpaceID = nil
        guard spaceManager.selectLocalSpace(id: id) else { return false }
        // Invalidate the old chat link, not the live conversation, so the same link can reopen it.
        activeChatId = nil
        return true
    }

    public func reset() {
        pendingSpaceID = nil
        activeChatId = nil
        selectedRoutineId = nil
        selectedSkillName = nil
        showDiagnostics = false
        showVerification = false
        showSettings = false
        lastExecutedCommand = nil
        lastDestination = nil
        lastError = nil
    }
}

extension Notification.Name {
    public static let showSettingsSheet = Notification.Name("showSettingsSheet")
}
