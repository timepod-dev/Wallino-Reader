import Foundation
import os

/// Result of fetching an article's HTML from the device.
public struct FetchedArticle {
    /// Title scraped from `og:title` or the `<title>` tag, if any.
    public let title: String?
    /// The raw HTML of the page, ready to be handed to wallabag as `content`.
    public let html: String

    public init(title: String?, html: String) {
        self.title = title
        self.html = html
    }
}

/// Detects wallabag's "content could not be retrieved" placeholder so the app
/// can fall back to fetching the article on the device.
public enum ArticleContent {
    public static func isFetchingError(_ content: String?) -> Bool {
        guard let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }

        let markers = [
            "can't retrieve contents",
            "unable to retrieve full-text content",
            "errors_during_fetching",
        ]

        return markers.contains { content.localizedCaseInsensitiveContains($0) }
    }

    public static func isUnusable(_ content: String?) -> Bool {
        guard let content else { return true }
        return isFetchingError(content) || isLikelyJavaScriptShell(content) || isAccessBlocked(content)
    }

    /// Some sites (for example SCMP) serve only a teaser to non-JS clients: the
    /// title plus the first few paragraphs, which is legitimate prose and passes
    /// the checks above. Such a body is short, so a visible-text floor is used to
    /// flag it as suspiciously thin and trigger a rendered re-fetch.
    public static let minimumVisibleTextLength = 3000

    /// Whether the visible text of the content is below the floor, i.e. the
    /// fetch probably returned a paywall teaser instead of the full article.
    public static func isThin(_ content: String?) -> Bool {
        guard let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        return visibleText(from: content).count < minimumVisibleTextLength
    }

    /// Short plain-text bodies that a CDN/WAF layer returns instead of the
    /// article (for example Fastly's 9-byte "Forbidden" for The Guardian).
    /// The same words can appear in a real article, so a body only counts as
    /// blocked when its visible text is short and matches one phrase exactly.
    private static let plainTextBlockBodies: Set<String> = [
        "forbidden",
        "403 forbidden",
        "access denied",
        "access forbidden",
        "request blocked",
        "error 403",
        "unauthorized",
        "not authorized",
    ]

    /// Detects anti-bot / licensing block pages (Akamai, TollBit, ...) that a
    /// server-side fetch often receives instead of the article. They contain
    /// plenty of readable text, so the other checks cannot catch them.
    public static func isAccessBlocked(_ content: String?) -> Bool {
        guard let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only inspect short bodies here: it keeps the regex-based text
        // extraction off full article HTML, and it avoids matching the word
        // "forbidden" inside real prose.
        if trimmed.count <= 500 {
            let visible = visibleText(from: trimmed)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                .lowercased()
            if visible.count <= 80, plainTextBlockBodies.contains(visible) {
                return true
            }
        }

        let markers = [
            "ak_ref_id",
            "akamai reference number",
            "tollbit.dev",
            "unusual activity on this connection",
            "not authorized to access this content",
        ]

        return markers.contains { content.localizedCaseInsensitiveContains($0) }
    }

    public static func isLikelyJavaScriptShell(_ html: String?) -> Bool {
        guard let html else { return false }

        let markers = [
            "id=\"page-skeleton\"",
            "id='page-skeleton'",
            "window.serviceUrl",
            "app.build.min.js",
        ]

        return markers.contains { html.localizedCaseInsensitiveContains($0) }
    }

    public static func visibleText(from html: String) -> String {
        let body = firstMatch(in: html, pattern: "<body[^>]*>(.*?)</body>")
        var text = body ?? html

        if body == nil {
            text = text.replacingOccurrences(
                of: "(?is)<head[^>]*>.*?</head>",
                with: " ",
                options: .regularExpression
            )
        }

        for tag in ["script", "style", "noscript", "svg", "template"] {
            text = text.replacingOccurrences(
                of: "(?is)<\(tag)[^>]*>.*?</\(tag)>",
                with: " ",
                options: .regularExpression
            )
        }

        text = text.replacingOccurrences(of: "(?is)<[^>]+>", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)&[a-zA-Z0-9#]+;", with: " ", options: .regularExpression)

        return text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }

        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let matchRange = Range(match.range(at: 1), in: text)
        else {
            return nil
        }

        return String(text[matchRange])
    }
}

/// Fetches an article's HTML directly from the device, using a browser-like
/// User-Agent. Wallabag can then run its own extraction on the provided HTML,
/// which sidesteps server-side fetching problems (anti-bot walls, paywalls,
/// stale site configurations).
///
/// When the plain HTTP response is suspiciously thin (a site serving only a
/// teaser to non-JS clients) or the plain request itself is rejected, the
/// fetcher escalates to a rendered fetch in a hidden `WKWebView`, which
/// carries a genuine browser fingerprint. The rendered result is only used
/// when its visible text is strictly longer, so the fallback can only improve
/// the content, never downgrade it.
public struct ArticleFetcher {
    private static let logger = Logger(subsystem: "com.duoyun.wallino-reader", category: "ArticleFetcher")

    public enum FetchError: Error {
        case invalidURL
        case decodingFailed
        case emptyResponse
        case noReadableContent
        case accessBlocked
    }

    private let session: URLSession
    private let rendered: ArticleRendering

    public init(session: URLSession? = nil, rendered: ArticleRendering = RenderedArticleFetcher()) {
        self.session = session ?? ArticleFetcher.makeSession()
        self.rendered = rendered
    }

    public func fetch(url: String) async throws -> FetchedArticle {
        do {
            let plain = try await fetchPlain(url: url)

            // A plain result that is already a full article needs no escalation.
            guard ArticleContent.isThin(plain.html) else {
                return plain
            }

            // The plain HTML is suspiciously thin: escalate to a rendered fetch.
            // The rendered result is only used when its visible text is strictly
            // longer, so the fallback can only improve the content, never downgrade
            // it.
            ArticleFetcher.logger.info("Plain HTML is thin, trying the rendered fetcher")
            if let renderedResult = try? await rendered.fetch(url: url),
               ArticleContent.visibleText(from: renderedResult.html).count > ArticleContent.visibleText(from: plain.html).count {
                ArticleFetcher.logger.info("Using the rendered HTML")
                return renderedResult
            }

            return plain
        } catch {
            // The plain request was rejected or unreadable (for example the
            // site's WAF answered a non-browser client with 403 "Forbidden").
            // A hidden WKWebView carries a genuine browser fingerprint, so
            // retry the request there before giving up.
            ArticleFetcher.logger.info("Plain fetch failed (\(String(describing: error), privacy: .public)), trying the rendered fetcher")
            let renderedResult = try await rendered.fetch(url: url)
            ArticleFetcher.logger.info("Rendered fetch succeeded")
            return renderedResult
        }
    }

    private func fetchPlain(url: String) async throws -> FetchedArticle {
        guard let target = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            throw FetchError.invalidURL
        }

        var request = URLRequest(url: target)
        request.timeoutInterval = 30
        // Browser-consistent header set: sites such as The Telegraph reject
        // requests that claim to be Safari but omit the usual navigation headers.
        request.setValue(ArticleFetcher.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue(Locale.preferredLanguages.joined(separator: ","), forHTTPHeaderField: "Accept-Language")
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("document", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue("navigate", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("none", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let (data, response) = try await session.data(for: request)

        let decoded = responseTextEncoding(from: response).flatMap { String(data: data, encoding: $0) }
            ?? String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)

        if let httpResponse = response as? HTTPURLResponse, !(200 ..< 400).contains(httpResponse.statusCode) {
            // CDN/WAF block pages answer with a non-2xx status (Fastly returns
            // 403 with a 9-byte "Forbidden" body), so inspect the body before
            // giving up: it tells the caller whether the request was blocked or
            // simply failed.
            if let decoded, ArticleContent.isAccessBlocked(decoded) {
                throw FetchError.accessBlocked
            }
            throw FetchError.emptyResponse
        }

        guard !data.isEmpty else {
            throw FetchError.emptyResponse
        }

        guard let html = decoded, !html.isEmpty else {
            throw FetchError.decodingFailed
        }

        let visibleText = ArticleContent.visibleText(from: html)
        guard !ArticleContent.isAccessBlocked(html) else {
            throw FetchError.accessBlocked
        }

        guard !ArticleContent.isLikelyJavaScriptShell(html), visibleText.count >= 30 else {
            throw FetchError.noReadableContent
        }

        return FetchedArticle(title: ArticleFetcher.extractTitle(from: html), html: html)
    }

    // MARK: - Helpers

    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }

    private func responseTextEncoding(from response: URLResponse) -> String.Encoding? {
        guard let httpResponse = response as? HTTPURLResponse,
              let name = httpResponse.textEncodingName
        else {
            return nil
        }

        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringConvertIANACharSetNameToEncoding(name as CFString)))
    }

    static func extractTitle(from html: String) -> String? {
        if let ogTitle = firstMatch(in: html, pattern: "<meta[^>]+(?:property|name)=[\"']og:title[\"'][^>]+content=[\"']([^\"']+)[\"']"),
           let decoded = decodeEntities(ogTitle), !decoded.isEmpty {
            return decoded
        }

        if let metaTitle = firstMatch(in: html, pattern: "<meta[^>]+content=[\"']([^\"']+)[\"'][^>]+(?:property|name)=[\"']og:title[\"']"),
           let decoded = decodeEntities(metaTitle), !decoded.isEmpty {
            return decoded
        }

        if let title = firstMatch(in: html, pattern: "<title[^>]*>(.*?)</title>"),
           let decoded = decodeEntities(title), !decoded.isEmpty {
            return decoded
        }

        return nil
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }

        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let matchRange = Range(match.range(at: 1), in: text)
        else {
            return nil
        }

        return String(text[matchRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ text: String) -> String? {
        let decoded = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#8217;", with: "'")
            .replacingOccurrences(of: "&#8216;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return decoded.isEmpty ? nil : decoded
    }
}
