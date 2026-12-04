//
//  OAuthPKCEAuditor.swift
//  ApexAgent
//
//  Created for Batch 119: OAuth 2.0 PKCE (RFC 7636) Authorization & Token Refresh Auditor.
//

import Foundation
import CryptoKit

// MARK: - PKCE Pair Model

public struct PKCEPair: Sendable, Codable, Equatable {
    public let verifier: String
    public let challenge: String
    public let method: String // Must be "S256"

    public init(verifier: String, challenge: String, method: String = "S256") {
        self.verifier = verifier
        self.challenge = challenge
        self.method = method
    }
}

// MARK: - OAuth Authorization Config & Models

public struct OAuthAuthorizationURLConfig: Sendable, Codable, Equatable {
    public let authorizationEndpoint: URL
    public let clientId: String
    public let redirectURI: URL
    public let scopes: [String]
    public let state: String
    public let pkce: PKCEPair

    public init(
        authorizationEndpoint: URL,
        clientId: String,
        redirectURI: URL,
        scopes: [String],
        state: String,
        pkce: PKCEPair
    ) {
        self.authorizationEndpoint = authorizationEndpoint
        self.clientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.redirectURI = redirectURI
        self.scopes = scopes
        self.state = state
        self.pkce = pkce
    }
}

public struct OAuthAuditViolation: Sendable, Codable, Equatable {
    public let code: String
    public let message: String
    public let isFatal: Bool

    public init(code: String, message: String, isFatal: Bool = true) {
        self.code = code
        self.message = message
        self.isFatal = isFatal
    }
}

public struct OAuthAuditReport: Sendable, Codable, Equatable {
    public let passed: Bool
    public let score: Double
    public let challengeMethod: String
    public let isPKCEVerified: Bool
    public let violations: [OAuthAuditViolation]

    public init(
        passed: Bool,
        score: Double,
        challengeMethod: String,
        isPKCEVerified: Bool,
        violations: [OAuthAuditViolation]
    ) {
        self.passed = passed
        self.score = score
        self.challengeMethod = challengeMethod
        self.isPKCEVerified = isPKCEVerified
        self.violations = violations
    }
}

// MARK: - OAuth PKCE Auditor

public enum OAuthPKCEAuditor {

    // MARK: - PKCE Generator & Verifier (RFC 7636)

    /// Generates a cryptographically secure random verifier and Base64URL-encoded SHA-256 challenge.
    public static func generatePKCEPair(verifierLength: Int = 64) -> PKCEPair {
        let clampedLength = max(43, min(128, verifierLength))
        let allowedChars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var random = SystemRandomNumberGenerator()
        let verifier = String((0..<clampedLength).map { _ in
            allowedChars[Int.random(in: allowedChars.indices, using: &random)]
        })

        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URLEncode(Data(digest))

        return PKCEPair(verifier: verifier, challenge: challenge, method: "S256")
    }

    /// Verifies that code challenge matches Base64URL(SHA256(verifier)).
    public static func verifyPKCEChallenge(verifier: String, challenge: String) -> Bool {
        guard !challenge.isEmpty, isValidVerifier(verifier) else { return false }

        let digest = SHA256.hash(data: Data(verifier.utf8))
        let computed = base64URLEncode(Data(digest))
        return computed == challenge
    }

    // MARK: - Authorization URL Builder

    public static func buildAuthorizationURL(config: OAuthAuthorizationURLConfig) -> URL? {
        guard isSecureEndpoint(config.authorizationEndpoint), isAllowedRedirect(config.redirectURI),
              !config.clientId.isEmpty, !config.state.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              config.pkce.method == "S256",
              verifyPKCEChallenge(verifier: config.pkce.verifier, challenge: config.pkce.challenge),
              var components = URLComponents(url: config.authorizationEndpoint, resolvingAgainstBaseURL: false)
        else {
            return nil
        }

        var items: [URLQueryItem] = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI.absoluteString),
            URLQueryItem(name: "state", value: config.state),
            URLQueryItem(name: "code_challenge", value: config.pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: config.pkce.method)
        ]
        if !config.scopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")))
        }

        let configuredItems = components.queryItems ?? []
        let managedNames = Set(items.map { $0.name.lowercased() }).union(["scope"])
        guard !configuredItems.contains(where: { managedNames.contains($0.name.lowercased()) }) else { return nil }
        components.queryItems = configuredItems + items
        return components.url
    }

    // MARK: - Token Request Builders

    public static func buildTokenExchangeRequest(
        tokenEndpoint: URL,
        clientId: String,
        code: String,
        redirectURI: URL,
        codeVerifier: String
    ) -> URLRequest? {
        guard isSecureEndpoint(tokenEndpoint), isAllowedRedirect(redirectURI), isValidVerifier(codeVerifier),
              !code.isEmpty, !clientId.isEmpty else { return nil }
        var req = URLRequest(url: tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("ApexAgent/1.0", forHTTPHeaderField: "User-Agent")

        req.httpBody = formEncoded([
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "code_verifier", value: codeVerifier)
        ])
        return req
    }

    public static func buildTokenRefreshRequest(
        tokenEndpoint: URL,
        clientId: String,
        refreshToken: String
    ) -> URLRequest? {
        guard isSecureEndpoint(tokenEndpoint), !refreshToken.isEmpty, !clientId.isEmpty else { return nil }
        var req = URLRequest(url: tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("ApexAgent/1.0", forHTTPHeaderField: "User-Agent")

        req.httpBody = formEncoded([
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "refresh_token", value: refreshToken)
        ])
        return req
    }

    // MARK: - Audit Configuration

    public static func auditConfiguration(
        authorizationEndpoint: URL,
        tokenEndpoint: URL,
        redirectURI: URL,
        pkcePair: PKCEPair
    ) -> OAuthAuditReport {
        var violations: [OAuthAuditViolation] = []

        // Use the same endpoint requirements as the request builders.
        if !isSecureEndpoint(authorizationEndpoint) {
            violations.append(OAuthAuditViolation(
                code: "INSECURE_AUTHORIZATION_ENDPOINT",
                message: "Authorization endpoint must use HTTPS transport security.",
                isFatal: true
            ))
        }

        if !isSecureEndpoint(tokenEndpoint) {
            violations.append(OAuthAuditViolation(
                code: "INSECURE_TOKEN_ENDPOINT",
                message: "Token endpoint must use HTTPS transport security.",
                isFatal: true
            ))
        }

        // 2. Redirect URI validation
        if !isAllowedRedirect(redirectURI) {
            violations.append(OAuthAuditViolation(
                code: "INSECURE_REDIRECT_URI",
                message: "Redirect URI must be HTTPS, HTTP loopback, or use the registered ApexAgent scheme.",
                isFatal: true
            ))
        }

        // 3. PKCE Method & Verifier Validation
        if pkcePair.method != "S256" {
            violations.append(OAuthAuditViolation(
                code: "WEAK_PKCE_METHOD",
                message: "PKCE method must be 'S256' (SHA-256). Plain transformation is disallowed.",
                isFatal: true
            ))
        }

        let isVerified = verifyPKCEChallenge(verifier: pkcePair.verifier, challenge: pkcePair.challenge)
        if !isVerified {
            violations.append(OAuthAuditViolation(
                code: "PKCE_CHALLENGE_MISMATCH",
                message: "Code verifier does not hash to declared code challenge.",
                isFatal: true
            ))
        }

        let fatalCount = violations.filter { $0.isFatal }.count
        let nonFatalCount = violations.filter { !$0.isFatal }.count
        let rawScore = 100.0 - (Double(fatalCount) * 50.0) - (Double(nonFatalCount) * 15.0)
        let finalScore = max(0.0, min(100.0, rawScore))
        let passed = (fatalCount == 0)

        return OAuthAuditReport(
            passed: passed,
            score: finalScore,
            challengeMethod: pkcePair.method,
            isPKCEVerified: isVerified,
            violations: violations
        )
    }

    private static func isSecureEndpoint(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil
        else { return false }
        return true
    }

    private static func isAllowedRedirect(_ url: URL) -> Bool {
        if isSecureEndpoint(url) { return true }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              components.user == nil, components.password == nil, components.fragment == nil
        else { return false }
        if scheme == "apexagent" {
            return !(components.host ?? "").isEmpty || !components.path.isEmpty
        }
        return scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(
            components.host?.lowercased() ?? ""
        )
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 45, 46, 48...57, 65...90, 95, 97...122, 126: true
        default: false
        }
    }

    private static func isValidVerifier(_ verifier: String) -> Bool {
        (43...128).contains(verifier.utf8.count) && verifier.utf8.allSatisfy(isUnreserved)
    }

    private static func formEncoded(_ items: [URLQueryItem]) -> Data {
        func encode(_ value: String) -> String {
            value.utf8.map { byte in
                if byte == 32 { return "+" }
                if isUnreserved(byte) { return String(UnicodeScalar(byte)) }
                return String(format: "%%%02X", byte)
            }.joined()
        }
        return Data(items.map { "\(encode($0.name))=\(encode($0.value ?? ""))" }.joined(separator: "&").utf8)
    }

    // MARK: - Base64URL Encoding Helper

    private static func base64URLEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Markdown Formatter

    public static func formatOAuthAuditReportMarkdown(_ report: OAuthAuditReport) -> String {
        var md = "### 🔐 OAuth 2.0 PKCE Authorization & Token Audit\n\n"
        md += "| Parameter | Value |\n"
        md += "|---|---|\n"
        md += "| **Status** | \(report.passed ? "✅ Compliant" : "❌ Non-Compliant") |\n"
        md += "| **Score** | `\(String(format: "%.1f", report.score))%` |\n"
        md += "| **Challenge Method** | `\(report.challengeMethod)` |\n"
        md += "| **PKCE Cryptographic Parity** | `\(report.isPKCEVerified ? "Verified (S256)" : "Failed")` |\n\n"

        if report.violations.isEmpty {
            md += "✨ **Zero violations found.** RFC 7636 PKCE S256 code challenge and token endpoints are compliant.\n"
        } else {
            md += "#### Violations (\(report.violations.count))\n\n"
            for v in report.violations {
                let badge = v.isFatal ? "🔴 FATAL" : "🟡 WARN"
                md += "- \(badge) `\(v.code)`: \(v.message)\n"
            }
        }
        return md
    }
}
