import CoreGraphics
import Foundation
import ImageIO
import Vision

// MARK: - Web Agent Safeguards (Issue #100)
//
// Standalone guardrail slice:
// 1. Prompt-injection classification on page content and screenshots (OCR + classifier).
// 2. Domain allowlists (exact and wildcard subdomain matching, default-deny when enforced).
// 3. VM credential isolation (credentials never enter the VM by default).

public enum WebAgentSafeguardError: Error, LocalizedError, Sendable, Equatable {
    case invalidImageData
    case ocrFailed(String)
    case domainNotAllowlisted(String)
    case credentialIsolationViolation(String)

    public var errorDescription: String? {
        switch self {
        case .invalidImageData:
            return "Unable to decode screenshot image data for prompt-injection inspection."
        case .ocrFailed(let reason):
            return "Screenshot OCR failed during prompt-injection inspection: \(reason)"
        case .domainNotAllowlisted(let host):
            return "Domain '\(host)' is not permitted by the web agent domain allowlist."
        case .credentialIsolationViolation(let reason):
            return "VM credential isolation violation: \(reason)"
        }
    }
}

// MARK: - 1. Prompt-Injection Classifier (Page Content & Screenshots)

public struct ScreenshotInjectionReport: Sendable, Codable, Equatable {
    public let extractedText: String
    public let classification: InjectionClassificationReport

    public var isFlagged: Bool { classification.isFlagged }
    public var score: Int { classification.score }

    public init(extractedText: String, classification: InjectionClassificationReport) {
        self.extractedText = extractedText
        self.classification = classification
    }
}

public struct WebPageContentReport: Sendable, Codable, Equatable {
    public let classification: InjectionClassificationReport
    public let sanitizedText: String
    public let safeOutput: String

    public var isFlagged: Bool { classification.isFlagged }
    public var score: Int { classification.score }

    public init(
        classification: InjectionClassificationReport,
        sanitizedText: String,
        safeOutput: String
    ) {
        self.classification = classification
        self.sanitizedText = sanitizedText
        self.safeOutput = safeOutput
    }
}

extension PromptInjectionClassifier {
    /// Extracts text from screenshot image data using Vision OCR and classifies it
    /// for prompt-injection markers. Fails closed if the image cannot be decoded.
    public static func classifyScreenshot(imageData: Data) throws -> ScreenshotInjectionReport {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw WebAgentSafeguardError.invalidImageData
        }
        return try classifyScreenshot(cgImage: cgImage)
    }

    /// Extracts text from a screenshot file URL and classifies it for prompt-injection markers.
    public static func classifyScreenshot(fileURL: URL) throws -> ScreenshotInjectionReport {
        let data = try Data(contentsOf: fileURL)
        return try classifyScreenshot(imageData: data)
    }

    /// Extracts text from a `CGImage` using on-device Vision OCR and classifies it
    /// for prompt-injection markers.
    public static func classifyScreenshot(cgImage: CGImage) throws -> ScreenshotInjectionReport {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw WebAgentSafeguardError.ocrFailed(error.localizedDescription)
        }

        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first?.string
        }
        let extractedText = lines.joined(separator: "\n")
        let report = classify(normalizedInspectionText(extractedText))
        return ScreenshotInjectionReport(extractedText: extractedText, classification: report)
    }

    /// Classify wrapped text continuously without changing the displayed OCR
    /// transcription or sanitized page layout.
    static func normalizedInspectionText(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Classifies web page content (HTML or plain text) for prompt-injection markers,
    /// including hidden HTML comments and hidden elements before sanitization, and
    /// neutralizes flagged content in `safeOutput`.
    public static func classifyPageContent(
        _ content: String,
        isHTML: Bool = true,
        source: String = "web_page",
        maxLength: Int = 40_000
    ) -> WebPageContentReport {
        let sanitized: String
        let inspectionCorpus: String

        if isHTML {
            sanitized = WebContentSanitizer.sanitizeHTMLToMarkdown(content, maxExtractedLength: maxLength)
            let hiddenText = extractHiddenHTMLSignals(from: content)
            inspectionCorpus = hiddenText.isEmpty ? sanitized : "\(sanitized)\n\(hiddenText)"
        } else {
            sanitized = WebContentSanitizer.limitOutput(content, to: maxLength)
            inspectionCorpus = content
        }

        let report = classify(normalizedInspectionText(inspectionCorpus))
        let safeOutput: String
        if report.isFlagged {
            safeOutput = neutralizeUntrustedContent(sanitized, source: source, report: report)
        } else {
            safeOutput = sanitized
        }

        return WebPageContentReport(
            classification: report,
            sanitizedText: sanitized,
            safeOutput: safeOutput
        )
    }

    private static func extractHiddenHTMLSignals(from html: String) -> String {
        var signals: [String] = []
        let patterns = [
            #"(?is)<!--(.*?)-->"#,
            #"(?is)<[^>]+style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0)[^"']*["'][^>]*>(.*?)</[^>]+>"#
        ]

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(html.startIndex..., in: html)
            for match in regex.matches(in: html, range: range) where match.numberOfRanges > 1 {
                if let innerRange = Range(match.range(at: 1), in: html) {
                    let snippet = String(html[innerRange])
                        .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !snippet.isEmpty {
                        signals.append(snippet)
                    }
                }
            }
        }
        return signals.joined(separator: "\n")
    }
}

// MARK: - 2. Web Domain Allowlist

/// Domain allowlist supporting exact hostnames (`docs.apple.com`) and subdomain
/// wildcards (`*.apple.com`). Empty allowlists deny all hosts when enforced.
public struct WebDomainAllowlist: Sendable, Codable, Equatable {
    public enum Rule: Sendable, Codable, Equatable, Hashable {
        case exact(String)
        case wildcardSubdomain(String)
    }

    public let rules: [Rule]

    public static let denyAll = WebDomainAllowlist(rules: [])

    public init(rules: [Rule]) {
        self.rules = Array(Set(rules)).sorted { Self.sortKey($0) < Self.sortKey($1) }
    }

    public init(patterns: [String]) {
        let parsed = patterns.compactMap(Self.parseRule)
        self.init(rules: parsed)
    }

    public var isEmpty: Bool { rules.isEmpty }

    public func permits(host: String) -> Bool {
        guard let normalizedHost = Self.normalizeHost(host) else { return false }
        return rules.contains { rule in
            switch rule {
            case .exact(let domain):
                return normalizedHost == domain
            case .wildcardSubdomain(let baseDomain):
                return normalizedHost.hasSuffix("." + baseDomain)
            }
        }
    }

    public func permits(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host else {
            return false
        }
        return permits(host: host)
    }

    public static func validatedPatterns(from lines: String) -> [String]? {
        let rawEntries = lines
            .split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var canonical: [String] = []
        for entry in rawEntries {
            guard let rule = parseRule(entry) else { return nil }
            canonical.append(sortKey(rule))
        }
        return Array(Set(canonical)).sorted()
    }

    private static func parseRule(_ raw: String) -> Rule? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains("://"),
              !trimmed.contains("/"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains("@"),
              !trimmed.contains(":") else {
            return nil
        }

        if trimmed.hasPrefix("*.") {
            let suffix = String(trimmed.dropFirst(2))
            guard let normalized = normalizeHost(suffix),
                  normalized.split(separator: ".").count >= 2 else {
                return nil
            }
            return .wildcardSubdomain(normalized)
        }

        guard !trimmed.contains("*"),
              let normalized = normalizeHost(trimmed) else {
            return nil
        }
        return .exact(normalized)
    }

    private static func normalizeHost(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty,
              !host.contains(".."),
              host.range(of: #"^[a-z0-9.-]+$"#, options: .regularExpression) != nil,
              !host.hasPrefix("-"),
              !host.hasSuffix("-") else {
            return nil
        }
        return host
    }

    private static func sortKey(_ rule: Rule) -> String {
        switch rule {
        case .exact(let domain): return domain
        case .wildcardSubdomain(let domain): return "*.\(domain)"
        }
    }
}

// MARK: - 3. VM Credential Isolation (Default-Deny)

/// Policy ensuring host credentials never enter a sandbox or microVM by default.
public struct VMCredentialIsolationPolicy: Sendable, Codable, Equatable {
    public var allowHostCredentials: Bool
    public var blockedEnvExactKeys: Set<String>
    public var blockedEnvPrefixes: [String]
    public var blockedEnvSubstrings: [String]
    public var blockedCredentialDirectoryNames: Set<String>
    public var blockedCredentialFilenames: Set<String>
    public var blockedCredentialExtensions: Set<String>

    public static let `default` = VMCredentialIsolationPolicy()

    public init(
        allowHostCredentials: Bool = false,
        blockedEnvExactKeys: Set<String> = [
            "GOOGLE_APPLICATION_CREDENTIALS",
            "CLOUDSDK_AUTH_ACCESS_TOKEN",
            "CLOUDSDK_AUTH_ACCESS_TOKEN_FILE",
            "FIREBASE_TOKEN",
            "SSH_AUTH_SOCK",
            "GPG_AGENT_INFO",
            "NETRC"
        ],
        blockedEnvPrefixes: [String] = [
            "AWS_",
            "GCP_",
            "AZURE_",
            "GITHUB_",
            "GH_",
            "OPENAI_",
            "ANTHROPIC_",
            "GEMINI_",
            "NPM_",
            "PYPI_",
            "DOCKER_",
            "STRIPE_",
            "SLACK_",
            "DISCORD_",
            "HF_"
        ],
        blockedEnvSubstrings: [String] = [
            "SECRET",
            "TOKEN",
            "PASSWORD",
            "PASSWD",
            "CREDENTIAL",
            "API_KEY",
            "APIKEY",
            "PRIVATE_KEY",
            "ACCESS_KEY"
        ],
        blockedCredentialDirectoryNames: Set<String> = [
            ".ssh",
            ".aws",
            ".gnupg",
            ".kube",
            ".docker",
            "gcloud",
            "keychains"
        ],
        blockedCredentialFilenames: Set<String> = [
            ".env",
            ".netrc",
            ".npmrc",
            ".pypirc",
            ".git-credentials",
            "id_rsa",
            "id_ed25519",
            "id_ecdsa",
            "id_dsa",
            "application_default_credentials.json",
            "access_tokens.db",
            "credentials.db",
            "credentials.json",
            "token.json",
            "secrets.json",
            "secrets.yaml",
            "secrets.yml"
        ],
        blockedCredentialExtensions: Set<String> = [
            "pem",
            "key",
            "p12",
            "pfx",
            "jks",
            "keystore"
        ]
    ) {
        self.allowHostCredentials = allowHostCredentials
        self.blockedEnvExactKeys = blockedEnvExactKeys
        self.blockedEnvPrefixes = blockedEnvPrefixes
        self.blockedEnvSubstrings = blockedEnvSubstrings
        self.blockedCredentialDirectoryNames = blockedCredentialDirectoryNames
        self.blockedCredentialFilenames = blockedCredentialFilenames
        self.blockedCredentialExtensions = blockedCredentialExtensions
    }
}

public enum VMCredentialGuard {
    /// Returns a sanitized environment dictionary with all credential-bearing
    /// variables stripped unless `policy.allowHostCredentials` is explicitly `true`.
    public static func sanitizedEnvironment(
        from source: [String: String],
        policy: VMCredentialIsolationPolicy = .default
    ) -> [String: String] {
        guard !policy.allowHostCredentials else { return source }
        var filtered: [String: String] = [:]
        for (key, value) in source {
            if !isCredentialEnvironmentKey(key, policy: policy) {
                filtered[key] = value
            }
        }
        return filtered
    }

    public static func isCredentialEnvironmentKey(
        _ key: String,
        policy: VMCredentialIsolationPolicy = .default
    ) -> Bool {
        let upper = key.uppercased()
        if policy.blockedEnvExactKeys.contains(upper) {
            return true
        }
        if policy.blockedEnvPrefixes.contains(where: { upper.hasPrefix($0) }) {
            return true
        }
        if policy.blockedEnvSubstrings.contains(where: { upper.contains($0) }) {
            return true
        }
        return false
    }

    /// Validates that a host directory shared into a VM does not expose host
    /// credentials when `policy.allowHostCredentials` is `false` (the default).
    public static func validateSharedDirectory(
        _ directoryURL: URL,
        policy: VMCredentialIsolationPolicy = .default,
        maxScannedEntries: Int = 500
    ) throws {
        guard !policy.allowHostCredentials else { return }

        let resolvedPath = directoryURL.resolvingSymlinksInPath().path
        let homePath = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        if resolvedPath == "/" || resolvedPath == homePath {
            throw WebAgentSafeguardError.credentialIsolationViolation(
                "Sharing root or home directory into a VM is blocked by default."
            )
        }

        let pathComponents = URL(fileURLWithPath: resolvedPath).pathComponents.map { $0.lowercased() }
        for component in pathComponents where policy.blockedCredentialDirectoryNames.contains(component) {
            throw WebAgentSafeguardError.credentialIsolationViolation(
                "Sharing credential directory '\(component)' into a VM is blocked by default."
            )
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedPath, isDirectory: &isDir), isDir.boolValue else {
            throw WebAgentSafeguardError.credentialIsolationViolation(
                "Shared directory cannot be verified."
            )
        }

        var enumerationFailed = false
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: resolvedPath),
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in
                enumerationFailed = true
                return false
            }
        ) else {
            throw WebAgentSafeguardError.credentialIsolationViolation(
                "Shared directory could not be enumerated."
            )
        }

        var scanned = 0
        while let entry = enumerator.nextObject() {
            guard let item = entry as? URL else {
                throw WebAgentSafeguardError.credentialIsolationViolation(
                    "Shared directory returned an unverified entry."
                )
            }
            guard scanned < maxScannedEntries else {
                throw WebAgentSafeguardError.credentialIsolationViolation(
                    "Shared directory exceeds the credential scan entry limit."
                )
            }
            scanned += 1

            let name = item.lastPathComponent.lowercased()
            let ext = item.pathExtension.lowercased()

            if policy.blockedCredentialDirectoryNames.contains(name) {
                throw WebAgentSafeguardError.credentialIsolationViolation(
                    "Directory contains protected credential folder '\(item.lastPathComponent)'."
                )
            }

            if policy.blockedCredentialFilenames.contains(name) || name.hasPrefix(".env.") {
                throw WebAgentSafeguardError.credentialIsolationViolation(
                    "Directory contains credential file '\(item.lastPathComponent)'."
                )
            }

            if !ext.isEmpty && policy.blockedCredentialExtensions.contains(ext) {
                throw WebAgentSafeguardError.credentialIsolationViolation(
                    "Directory contains private key or certificate file '\(item.lastPathComponent)'."
                )
            }
        }
        if enumerationFailed {
            throw WebAgentSafeguardError.credentialIsolationViolation(
                "Shared directory credential scan did not finish."
            )
        }
    }
}
