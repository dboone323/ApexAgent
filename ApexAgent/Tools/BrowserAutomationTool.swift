import Foundation
import FoundationModels
import Observation
import WebKit

/// A local, payload-free projection of the embedded browser. The Watch view
/// cannot obtain the URL, title, DOM, screenshot, credentials, or web view.
@Observable @MainActor
final class BrowserWatchStatus {
    enum Phase: Equatable {
        case idle, loading, ready, failed, paused
    }

    fileprivate(set) var phase: Phase = .idle
}

// MARK: - Browser Manager (Main Actor bound)

@MainActor
class BrowserManager: NSObject, WKNavigationDelegate {
    static let shared = BrowserManager()
    
    private var webView: WKWebView?
    private var navigationContinuation: CheckedContinuation<String, Error>?
    private var webViewConfig: WKWebViewConfiguration = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore.default()
        return config
    }()
    
    private let makeWebView: @MainActor (CGRect, WKWebViewConfiguration) -> WKWebView

    init(makeWebView: @escaping @MainActor (CGRect, WKWebViewConfiguration) -> WKWebView = {
        WKWebView(frame: $0, configuration: $1)
    }) {
        self.makeWebView = makeWebView
        super.init()
    }

    var isPersistent: Bool { webViewConfig.websiteDataStore.isPersistent }
    var dataStore: WKWebsiteDataStore { webViewConfig.websiteDataStore }
    
    private var offscreenWindow: NSWindow?
    private var loadedDocumentHtml: String?
    private var loadedDocumentTitle: String?

    let watchStatus = BrowserWatchStatus()
    private(set) var isAutomationPaused = false
    private var watchedNavigation: WKNavigation?
    private var requestedNavigation: WKNavigation?
    private var requestID: UUID?
    private var accessEpoch: UInt64 = 0
    nonisolated static let pausedMessage = "ERROR: Browser automation is paused for privacy."
    nonisolated static let privateResultReceipt = "Browser result omitted from logs for privacy."

    func beginToolCall() -> UInt64? {
        isAutomationPaused ? nil : accessEpoch
    }

    func resultPublication(for epoch: UInt64) -> ToolResultPublication {
        ToolResultPublication(blockedMessage: Self.pausedMessage, receipt: Self.privateResultReceipt) {
            self.canReturnResult(from: epoch)
        }
    }

    func pauseAutomation() {
        guard !isAutomationPaused else { return }
        isAutomationPaused = true
        watchStatus.phase = .paused
        accessEpoch &+= 1
        cleanup()
    }

    func resumeAutomation() {
        guard isAutomationPaused else { return }
        isAutomationPaused = false
        watchStatus.phase = .idle
        accessEpoch &+= 1
    }

    private func canReturnResult(from epoch: UInt64) -> Bool {
        !isAutomationPaused && accessEpoch == epoch
    }

    private var allowsToolOperation: Bool {
        if let epoch = BrowserAutomationAccessScope.epoch {
            return canReturnResult(from: epoch)
        }
        return !isAutomationPaused
    }
    
    func configureDataStore(_ store: WKWebsiteDataStore) {
        cleanup()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        self.webViewConfig = config
    }
    
    func cleanup() {
        watchedNavigation = nil
        requestedNavigation = nil
        requestID = nil
        if !isAutomationPaused { watchStatus.phase = .idle }
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        offscreenWindow?.contentView = nil
        offscreenWindow = nil
        webView = nil
        if let cont = navigationContinuation {
            navigationContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        loadedDocumentHtml = nil
        loadedDocumentTitle = nil
    }
    
    func initializeWebView() {
        if webView == nil {
            let wv = makeWebView(CGRect(x: 0, y: 0, width: 1280, height: 800), webViewConfig)
            wv.navigationDelegate = self
            let win = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = wv
            self.offscreenWindow = win
            self.webView = wv
        }
    }
    
    func navigate(to urlString: String) async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let epoch = accessEpoch
        let auditReport = BrowserSecurityAuditor.auditNavigationURL(urlString)
        guard auditReport.passed, let safeURL = auditReport.sanitizedURL else {
            let errorMsg = auditReport.violations.map { $0.message }.joined(separator: "; ")
            throw NSError(domain: "BrowserSecurityAuditor", code: -4, userInfo: [NSLocalizedDescriptionKey: "Security violation: \(errorMsg.isEmpty ? "Blocked by browser security policy" : errorMsg)"])
        }

        let finalUrlStr = safeURL.absoluteString
        let url = safeURL

        if finalUrlStr.hasPrefix("data:text/html,") {
            let rawHtml = String(finalUrlStr.dropFirst("data:text/html,".count))
            let html = rawHtml.removingPercentEncoding ?? rawHtml
            self.loadedDocumentHtml = html
            var title = "No Title"
            if let startRange = html.range(of: "<title>", options: .caseInsensitive),
               let endRange = html.range(of: "</title>", options: .caseInsensitive, range: startRange.upperBound..<html.endIndex) {
                title = String(html[startRange.upperBound..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.loadedDocumentTitle = title
            watchedNavigation = nil
            watchStatus.phase = .ready
            return "✅ Successfully loaded page: '\(title)'"
        }

        initializeWebView()
        guard let webView = webView else {
            watchStatus.phase = .failed
            throw NSError(domain: "BrowserManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "WebView not initialized"])
        }
        
        if let oldContinuation = navigationContinuation {
            navigationContinuation = nil
            requestedNavigation = nil
            requestID = nil
            oldContinuation.resume(throwing: NSError(domain: "BrowserManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "Navigation cancelled by subsequent load"]))
        }

        let id = UUID()
        let timer = Task {
            do {
                try await Task.sleep(for: .seconds(15))
                self.cancelNavigationOnTimeout(id: id)
            } catch {
                // The corresponding navigation completed.
            }
        }
        defer { timer.cancel() }

        do {
            let result: String = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                guard let navigation = webView.load(URLRequest(url: url)) else {
                    watchStatus.phase = .failed
                    continuation.resume(throwing: NSError(
                        domain: "BrowserManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Navigation could not start"]
                    ))
                    return
                }
                self.navigationContinuation = continuation
                self.requestID = id
                self.requestedNavigation = navigation
                self.watchedNavigation = navigation
                self.watchStatus.phase = .loading
            }
            return canReturnResult(from: epoch) ? result : Self.pausedMessage
        } catch {
            guard canReturnResult(from: epoch) else { return Self.pausedMessage }
            throw error
        }
    }

    private func cancelNavigationOnTimeout(id: UUID) {
        guard requestID == id, let cont = navigationContinuation else { return }
        if watchedNavigation != nil && watchedNavigation === requestedNavigation {
            watchedNavigation = nil
            watchStatus.phase = .failed
            webView?.stopLoading()
        }
        removeRequestedNavigation()
        cont.resume(throwing: NSError(domain: "BrowserManager", code: -4, userInfo: [NSLocalizedDescriptionKey: "Navigation timed out after 15 seconds"]))
    }

    private func removeRequestedNavigation() {
        navigationContinuation = nil
        requestedNavigation = nil
        requestID = nil
    }

    private static func stripHtmlTags(from html: String) -> String {
        var text = html
        text = text.replacingOccurrences(of: #"(?is)<script.*?>.*?</script>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?is)<style.*?>.*?</style>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</(p|div|h[1-6]|li|tr)>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func scrapePage() async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let epoch = accessEpoch
        if let testHtml = loadedDocumentHtml {
            let report = PromptInjectionClassifier.classifyPageContent(testHtml, isHTML: true, source: "browser_scrape")
            return BrowserSecurityAuditor.sanitizeScrapedContent(report.safeOutput)
        }

        guard let webView = webView else {
            return "ERROR: Browser has not been opened yet. Run open_url first."
        }
        
        let rawText = try await withProtectedResult(epoch: epoch) { continuation in
            webView.evaluateJavaScript("document.body.innerText") { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? String ?? "")
                }
            }
        }
        guard rawText != Self.pausedMessage else { return rawText }
        let report = PromptInjectionClassifier.classifyPageContent(rawText, isHTML: false, source: "browser_scrape")
        return BrowserSecurityAuditor.sanitizeScrapedContent(report.safeOutput)
    }

    func extractLinks() async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let epoch = accessEpoch
        if let testHtml = loadedDocumentHtml {
            let pattern = #"<a\s+(?:[^>]*?\s+)?href="([^"]*)"[^>]*>(.*?)<\/a>"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let nsHtml = testHtml as NSString
                let matches = regex.matches(in: testHtml, range: NSRange(location: 0, length: nsHtml.length))
                var links: [String] = []
                for match in matches {
                    let href = nsHtml.substring(with: match.range(at: 1))
                    let text = nsHtml.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    links.append("[\(text)](\(href))")
                }
                return links.isEmpty ? "No links found." : links.joined(separator: "\n")
            }
        }

        guard let webView = webView else {
            return "ERROR: Browser has not been opened yet. Run open_url first."
        }

        let js = """
        (function() {
            var links = Array.from(document.querySelectorAll('a[href]')).slice(0, 50).map(function(a) {
                var text = a.innerText.trim() || a.getAttribute('aria-label') || a.getAttribute('title') || '';
                return '[' + text + '](' + a.href + ')';
            });
            return links.join('\\n');
        })()
        """
        return try await withProtectedResult(epoch: epoch) { continuation in
            webView.evaluateJavaScript(js) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? String ?? "No links found.")
                }
            }
        }
    }

    func evaluateScript(_ script: String) async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let epoch = accessEpoch
        guard let webView = webView else {
            return "ERROR: Browser has not been opened yet. Run open_url first."
        }

        return try await withProtectedResult(epoch: epoch) { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let result = result {
                    continuation.resume(returning: "\(result)")
                } else {
                    continuation.resume(returning: "Script executed successfully (null return).")
                }
            }
        }
    }
    
    func clickElement(selector: String) async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let epoch = accessEpoch
        guard let webView = webView else {
            return "ERROR: Browser has not been opened yet. Run open_url first."
        }
        
        return try await withProtectedResult(epoch: epoch) { continuation in
            let js = """
            (function() {
                var el = document.querySelector('\(selector.replacingOccurrences(of: "'", with: "\\'"))');
                if (el) {
                    el.click();
                    return "✅ Clicked element matching selector: \(selector)";
                } else {
                    return "ERROR: Element matching selector '\(selector)' not found.";
                }
            })()
            """
            webView.evaluateJavaScript(js) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? String ?? "ERROR: Element not found")
                }
            }
        }
    }
    
    func inputText(selector: String, text: String) async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let epoch = accessEpoch
        guard let webView = webView else {
            return "ERROR: Browser has not been opened yet. Run open_url first."
        }
        
        return try await withProtectedResult(epoch: epoch) { continuation in
            let escapedText = text.replacingOccurrences(of: "'", with: "\\'")
            let escapedSelector = selector.replacingOccurrences(of: "'", with: "\\'")
            let js = """
            (function() {
                var el = document.querySelector('\(escapedSelector)');
                if (el) {
                    el.value = '\(escapedText)';
                    el.dispatchEvent(new Event('input', { bubbles: true }));
                    el.dispatchEvent(new Event('change', { bubbles: true }));
                    return "✅ Successfully set input value for \(selector) to '\(text)'";
                } else {
                    return "ERROR: Element matching selector '\(selector)' not found.";
                }
            })()
            """
            webView.evaluateJavaScript(js) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? String ?? "ERROR: Element not found")
                }
            }
        }
    }

    private func withProtectedResult(
        epoch: UInt64,
        operation: (CheckedContinuation<String, any Error>) -> Void
    ) async throws -> String {
        do {
            let result = try await withCheckedThrowingContinuation(operation)
            return canReturnResult(from: epoch) ? result : Self.pausedMessage
        } catch {
            guard canReturnResult(from: epoch) else { return Self.pausedMessage }
            throw error
        }
    }

    func clearSession() async throws -> String {
        guard allowsToolOperation else { return Self.pausedMessage }
        let store = dataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let date = Date(timeIntervalSince1970: 0)
        await store.removeData(ofTypes: types, modifiedSince: date)
        cleanup()
        return "✅ Browser session and stored website data cleared."
    }
    
    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard self.webView === webView, !isAutomationPaused, let navigation else { return }
        watchedNavigation = navigation
        watchStatus.phase = .loading
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView, !isAutomationPaused, let navigation else { return }
        if watchedNavigation === navigation {
            watchedNavigation = nil
            watchStatus.phase = .ready
        }
        // Interaction-initiated navigations do not need a title or a
        // continuation. Never complete a different explicit open_url.
        guard requestedNavigation === navigation, let id = requestID else { return }
        webView.evaluateJavaScript("document.title") { [weak self] result, _ in
            guard let self, self.webView === webView, !self.isAutomationPaused,
                  self.requestID == id, let continuation = self.navigationContinuation else { return }
            self.removeRequestedNavigation()
            let title = result as? String ?? "No Title"
            continuation.resume(returning: "✅ Successfully loaded page: '\(title)'")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(navigation, in: webView, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(navigation, in: webView, error: error)
    }

    private func navigationFailed(_ navigation: WKNavigation?, in webView: WKWebView, error: Error) {
        guard self.webView === webView, !isAutomationPaused, let navigation else { return }
        if watchedNavigation === navigation {
            watchedNavigation = nil
            watchStatus.phase = .failed
        }
        if requestedNavigation === navigation, let continuation = navigationContinuation {
            removeRequestedNavigation()
            continuation.resume(throwing: error)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView, !isAutomationPaused else { return }
        watchedNavigation = nil
        watchStatus.phase = .failed
        if let continuation = navigationContinuation {
            removeRequestedNavigation()
            continuation.resume(throwing: NSError(domain: "BrowserManager", code: -5, userInfo: [NSLocalizedDescriptionKey: "Web content process terminated."]))
        }
    }

}

enum BrowserAutomationAccessScope {
    @TaskLocal static var epoch: UInt64?
}

// MARK: - Browser Automation Tool

/// Diagnostics may retain only a verb from the built-in browser action set.
enum BrowserToolTelemetry {
    static let toolName = "control_browser"

    static func summary(action: String?) -> String {
        switch action {
        case "open_url": "Browser action: open_url"
        case "scrape_page": "Browser action: scrape_page"
        case "extract_links": "Browser action: extract_links"
        case "evaluate_script": "Browser action: evaluate_script"
        case "click_element": "Browser action: click_element"
        case "input_text": "Browser action: input_text"
        case "clear_session": "Browser action: clear_session"
        default: "Browser action: unknown"
        }
    }

    // The persistence boundary accepts an allowlisted label or extracts only
    // the action from JSON. It never trusts a caller's diagnostic string.
    static func storedArguments(_ arguments: String) -> String {
        let prefix = "Browser action: "
        if arguments.hasPrefix(prefix) {
            return summary(action: String(arguments.dropFirst(prefix.count)))
        }
        return summary(json: arguments)
    }

    static func storedResult(_ result: String) -> String {
        switch result {
        case BrowserManager.pausedMessage, "Denied by agent governance.",
             "Denied by confirmation gate.", "Operation denied by user.",
             "Tool execution rejected: Tool calling mode is disabled.":
            result
        default:
            BrowserManager.privateResultReceipt
        }
    }

    static func storedOutcome(_ status: String) -> String {
        switch status {
        case "success", "failed", "denied", "started", "auto-approved", "cancelled":
            status
        default:
            "unknown"
        }
    }

    private struct Action: Decodable { let action: String }

    static func summary(json: String) -> String {
        guard json.utf8.count <= 65_536 else { return summary(action: nil) }
        return summary(action: (try? JSONDecoder().decode(Action.self, from: Data(json.utf8)))?.action)
    }
}

struct BrowserAutomationTool: Tool {
    let orchestrator: OrchestratorProvider

    init(orchestrator: OrchestratorProvider) {
        self.orchestrator = orchestrator
    }

    let name = BrowserToolTelemetry.toolName
    let description = "Controls a persistent headless web browser (WebKit-based) to open pages, scrape content, click elements, fill forms, extract links, evaluate JavaScript, and manage sessions."

    @Generable
    struct Arguments: Decodable {
        @Guide(description: "The action to perform: 'open_url', 'scrape_page', 'extract_links', 'click_element', 'input_text', 'evaluate_script', 'clear_session'")
        var action: String
        
        @Guide(description: "The URL to navigate to - required for open_url")
        var url: String?
        
        @Guide(description: "CSS selector for the target element - required for click_element and input_text")
        var selector: String?
        
        @Guide(description: "The text value to input or JavaScript snippet to evaluate")
        var textValue: String?
    }

    func withBrowserToolLogging(
        arguments: Arguments,
        browser: BrowserManager,
        operation: @Sendable () async throws -> String
    ) async throws -> String {
        let epoch: UInt64?
        if let inherited = BrowserAutomationAccessScope.epoch {
            epoch = inherited
        } else {
            epoch = await browser.beginToolCall()
        }
        let diagnostics = BrowserToolTelemetry.summary(action: arguments.action)
        guard let epoch else {
            await orchestrator.orchestrator.recordBrowserDenial(arguments: diagnostics, reason: BrowserManager.pausedMessage)
            return BrowserManager.pausedMessage
        }
        let publication = await browser.resultPublication(for: epoch)
        guard await publication.isCurrent() else {
            await orchestrator.orchestrator.recordBrowserDenial(arguments: diagnostics, reason: BrowserManager.pausedMessage)
            return BrowserManager.pausedMessage
        }
        return try await BrowserAutomationAccessScope.$epoch.withValue(epoch) {
            try await executeWithLogging(
                arguments: arguments, orchestrator: orchestrator,
                riskDescription: "Automating browser navigation and interactions",
                resultPublication: publication, browserAction: arguments.action, body: operation
            )
        }
    }

    func call(arguments: Arguments) async throws -> String {
        let browser = await BrowserManager.shared
        return try await withBrowserToolLogging(arguments: arguments, browser: browser) {
            switch arguments.action {
            case "open_url":
                guard let url = arguments.url else {
                    return "ERROR: url is required for open_url action."
                }
                do {
                    return try await browser.navigate(to: url)
                } catch {
                    return "ERROR: Failed to load URL: \(error.localizedDescription)"
                }
                
            case "scrape_page":
                return try await browser.scrapePage()

            case "extract_links":
                return try await browser.extractLinks()

            case "evaluate_script":
                guard let script = arguments.textValue else {
                    return "ERROR: textValue containing JavaScript is required for evaluate_script action."
                }
                return try await browser.evaluateScript(script)
                
            case "click_element":
                guard let selector = arguments.selector else {
                    return "ERROR: selector is required for click_element action."
                }
                return try await browser.clickElement(selector: selector)
                
            case "input_text":
                guard let selector = arguments.selector else {
                    return "ERROR: selector is required for input_text action."
                }
                guard let textValue = arguments.textValue else {
                    return "ERROR: textValue is required for input_text action."
                }
                return try await browser.inputText(selector: selector, text: textValue)

            case "clear_session":
                return try await browser.clearSession()
                
            default:
                return "ERROR: Unknown action '\(arguments.action)'. Supported: open_url, scrape_page, extract_links, click_element, input_text, evaluate_script, clear_session"
            }
        }
    }
}
