import Foundation
import WebKit

/// Abstraction over a fetcher that renders a page and returns its HTML, so the
/// escalation logic in `ArticleFetcher` can be tested without a real web view.
public protocol ArticleRendering {
    /// Loads `url` in a hidden web view and returns the rendered HTML.
    func fetch(url: String) async throws -> FetchedArticle
}

/// Fetches an article's HTML by rendering it in a hidden `WKWebView`, so that
/// sites which serve only a teaser (or a full shell) to non-JS clients return
/// their complete content once JavaScript has run.
///
/// Both the app and the share extension use this fetcher. The renderer runs on
/// the main thread because `WKWebView` requires it, and the caller waits on a
/// continuation until the page has finished loading.
public struct RenderedArticleFetcher: ArticleRendering, Sendable {
    public enum FetchError: Error {
        case invalidURL
        case emptyResponse
        case noReadableContent
        case accessBlocked
    }

    /// How long to wait for the page to load before giving up.
    public let timeout: TimeInterval

    /// How long to wait after the page reports it finished loading, before the
    /// DOM is extracted, so late-running scripts can inject the article body.
    public let settleDelay: TimeInterval

    public init(timeout: TimeInterval = 30, settleDelay: TimeInterval = 2.0) {
        self.timeout = timeout
        self.settleDelay = settleDelay
    }

    /// Loads `url` in a hidden web view, waits for the page to finish loading,
    /// and returns the rendered HTML.
    public func fetch(url: String) async throws -> FetchedArticle {
        guard let target = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            throw FetchError.invalidURL
        }

        return try await withCheckedThrowingContinuation { continuation in
            // WKWebView must be created and driven from the main thread.
            DispatchQueue.main.async {
                let renderer = PageRenderer(timeout: timeout, settleDelay: settleDelay) { result in
                    continuation.resume(with: result)
                }
                // `load` registers the renderer until it reports a result. The
                // web view holds its delegate weakly and the timeout work item
                // captures `self` weakly, so without that registration the
                // renderer would deallocate right after this closure returns and
                // the continuation would stay suspended forever.
                renderer.load(url: target)
            }
        }
    }
}

// MARK: - Page renderer

/// Owns a hidden `WKWebView`, loads a URL into it, and reports the rendered
/// HTML once the page has finished loading and its scripts have settled.
private final class PageRenderer: NSObject, WKNavigationDelegate {
    private let timeout: TimeInterval
    private let settleDelay: TimeInterval
    private let completion: (Result<FetchedArticle, Error>) -> Void
    private var webView: WKWebView?
    private var timeoutWorkItem: DispatchWorkItem?
    private var settleWorkItem: DispatchWorkItem?
    private var hasScheduledExtraction = false
    private var hasFinished = false

    /// Renderers are kept here while they are loading. `WKWebView` keeps its
    /// `navigationDelegate` weakly, so without this the renderer would be
    /// deallocated before the page could finish loading and its completion
    /// would never run.
    private static let activeLock = NSLock()
    private static var active: [ObjectIdentifier: PageRenderer] = [:]

    init(timeout: TimeInterval, settleDelay: TimeInterval, completion: @escaping (Result<FetchedArticle, Error>) -> Void) {
        self.timeout = timeout
        self.settleDelay = settleDelay
        self.completion = completion
    }

    func load(url: URL) {
        PageRenderer.retain(self)

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1024), configuration: configuration)
        webView.navigationDelegate = self
        webView.customUserAgent = PageRenderer.userAgent
        self.webView = webView

        // Overall timeout: if the page doesn't finish loading, fail.
        let workItem = DispatchWorkItem { [weak self] in
            self?.finish(.failure(RenderedArticleFetcher.FetchError.emptyResponse))
        }
        timeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)

        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue(Locale.preferredLanguages.joined(separator: ","), forHTTPHeaderField: "Accept-Language")
        webView.load(request)
    }

    private static func retain(_ renderer: PageRenderer) {
        activeLock.lock()
        active[ObjectIdentifier(renderer)] = renderer
        activeLock.unlock()
    }

    private static func release(_ renderer: PageRenderer) {
        activeLock.lock()
        active[ObjectIdentifier(renderer)] = nil
        activeLock.unlock()
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !hasScheduledExtraction else { return }
        hasScheduledExtraction = true

        // The overall timeout keeps running until `finish`, so a page that
        // finishes loading but never answers `evaluateJavaScript` (for example
        // after a web content process crash) still fails instead of hanging.

        // Wait for late-running scripts to inject the article body before
        // extracting the DOM.
        let workItem = DispatchWorkItem { [weak self] in
            self?.extract()
        }
        settleWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: workItem)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(RenderedArticleFetcher.FetchError.emptyResponse))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(RenderedArticleFetcher.FetchError.emptyResponse))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(RenderedArticleFetcher.FetchError.emptyResponse))
    }

    // MARK: - Helpers

    private func extract() {
        guard let webView else {
            finish(.failure(RenderedArticleFetcher.FetchError.emptyResponse))
            return
        }

        webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, error in
            // Ensure the completion runs on the main thread, since all state is
            // accessed there.
            DispatchQueue.main.async {
                self?.handleExtraction(result: result, error: error)
            }
        }
    }

    private func handleExtraction(result: Any?, error: Error?) {
        guard error == nil, let html = result as? String, !html.isEmpty else {
            finish(.failure(RenderedArticleFetcher.FetchError.emptyResponse))
            return
        }

        // Validate the rendered HTML the same way the plain fetcher does.
        guard !ArticleContent.isAccessBlocked(html) else {
            finish(.failure(RenderedArticleFetcher.FetchError.accessBlocked))
            return
        }
        guard !ArticleContent.isLikelyJavaScriptShell(html),
              ArticleContent.visibleText(from: html).count >= 30 else {
            finish(.failure(RenderedArticleFetcher.FetchError.noReadableContent))
            return
        }

        finish(.success(FetchedArticle(title: ArticleFetcher.extractTitle(from: html), html: html)))
    }

    private func finish(_ result: Result<FetchedArticle, Error>) {
        // A failed navigation can race the timeout and the settle delay; the
        // continuation must be resumed exactly once.
        guard !hasFinished else { return }
        hasFinished = true

        timeoutWorkItem?.cancel()
        settleWorkItem?.cancel()
        timeoutWorkItem = nil
        settleWorkItem = nil

        let webView = self.webView
        self.webView = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()

        completion(result)
        PageRenderer.release(self)
    }

    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
}
