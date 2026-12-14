@testable import SharedLib
import XCTest

/// Test double for `ArticleRendering` that returns fixed content or throws.
private final class StubRenderedArticleFetcher: ArticleRendering {
    let html: String?
    let error: (any Error)?
    private(set) var didFetchCall = false

    init(html: String) {
        self.html = html
        self.error = nil
    }

    init(error: any Error) {
        self.html = nil
        self.error = error
    }

    func fetch(url: String) async throws -> FetchedArticle {
        didFetchCall = true
        if let error {
            throw error
        }
        return FetchedArticle(title: nil, html: html ?? "")
    }
}

final class ArticleFetcherTests: XCTestCase {
    // MARK: - isFetchingError

    func testNilContentIsFetchingError() {
        XCTAssertTrue(ArticleContent.isFetchingError(nil))
    }

    func testEmptyContentIsFetchingError() {
        XCTAssertTrue(ArticleContent.isFetchingError(""))
        XCTAssertTrue(ArticleContent.isFetchingError("   \n"))
    }

    func testWallabagErrorMessageIsFetchingError() {
        let content = """
        wallabag can't retrieve contents for this article. Please \
        <a href="https://doc.wallabag.org/en/user/errors_during_fetching.html#how-can-i-help-to-fix-that">troubleshoot this issue</a>.
        """
        XCTAssertTrue(ArticleContent.isFetchingError(content))
    }

    func testGrabyDefaultErrorMessageIsFetchingError() {
        XCTAssertTrue(ArticleContent.isFetchingError("[unable to retrieve full-text content]"))
    }

    func testDocLinkMarkerIsFetchingError() {
        XCTAssertTrue(ArticleContent.isFetchingError("<a href=\"https://doc.wallabag.org/en/user/errors_during_fetching.html\">help</a>"))
    }

    func testRealContentIsNotFetchingError() {
        XCTAssertFalse(ArticleContent.isFetchingError("<p>Chinas Exportmotor ist ein Zeichen der Schwäche.</p>"))
    }

    // MARK: - Title extraction

    func testExtractsOpenGraphTitle() {
        let html = """
        <html><head>
        <meta property="og:title" content="Logan Wright: Chinas Technologiepolitik">
        <title>Some other title | FAZ</title>
        </head><body></body></html>
        """
        XCTAssertEqual("Logan Wright: Chinas Technologiepolitik", ArticleFetcher.extractTitle(from: html))
    }

    func testExtractsOpenGraphTitleWhenContentComesFirst() {
        let html = "<meta content=\"Content first\" name=\"og:title\">"
        XCTAssertEqual("Content first", ArticleFetcher.extractTitle(from: html))
    }

    func testExtractsTitleTagAsFallback() {
        let html = "<html><head><title>Plain title</title></head></html>"
        XCTAssertEqual("Plain title", ArticleFetcher.extractTitle(from: html))
    }

    func testDecodesHtmlEntitiesInTitle() {
        let html = "<title>Tom &amp; Jerry &quot;Quotes&quot;</title>"
        XCTAssertEqual("Tom & Jerry \"Quotes\"", ArticleFetcher.extractTitle(from: html))
    }

    func testReturnsNilWithoutTitle() {
        XCTAssertNil(ArticleFetcher.extractTitle(from: "<html><body><p>No head</p></body></html>"))
    }

    // MARK: - Access block detection

    func testAkamaiBlockPageIsUnusable() {
        XCTAssertTrue(ArticleContent.isAccessBlocked(akamaiBlockPage))
        XCTAssertTrue(ArticleContent.isUnusable(akamaiBlockPage))
    }

    func testAkamaiBlockPageAsPlainTextIsUnusable() {
        // The server stores the 402 response body without HTML markup.
        let text = ArticleContent.visibleText(from: akamaiBlockPage)
        XCTAssertTrue(ArticleContent.isAccessBlocked(text))
        XCTAssertTrue(ArticleContent.isUnusable(text))
    }

    func testPlainTextForbiddenBodyIsUnusable() {
        XCTAssertTrue(ArticleContent.isAccessBlocked("Forbidden"))
        XCTAssertTrue(ArticleContent.isUnusable("Forbidden"))
        XCTAssertTrue(ArticleContent.isAccessBlocked("<p>Forbidden</p>"))
    }

    func testOtherPlainTextBlockBodiesAreUnusable() {
        XCTAssertTrue(ArticleContent.isAccessBlocked("403 Forbidden"))
        XCTAssertTrue(ArticleContent.isAccessBlocked("Access Denied"))
        XCTAssertTrue(ArticleContent.isAccessBlocked("Access Denied."))
        XCTAssertTrue(ArticleContent.isAccessBlocked("Request blocked"))
    }

    func testForbiddenInsideLongArticleIsNotAccessBlocked() {
        let filler = String(repeating: "The chip sales are largely forbidden by US law. ", count: 40)
        let content = "<html><body><p>\(filler)</p></body></html>"
        XCTAssertFalse(ArticleContent.isAccessBlocked(content))
        XCTAssertFalse(ArticleContent.isUnusable(content))
    }

    func testNormalArticleIsNotAccessBlocked() {
        let content = "<p>Chinas Exportmotor ist ein Zeichen der Schwäche.</p>"
        XCTAssertFalse(ArticleContent.isAccessBlocked(content))
        XCTAssertFalse(ArticleContent.isUnusable(content))
    }

    func testEmptyContentIsNotAccessBlocked() {
        XCTAssertFalse(ArticleContent.isAccessBlocked(""))
        XCTAssertFalse(ArticleContent.isAccessBlocked("   \n"))
        XCTAssertFalse(ArticleContent.isAccessBlocked(nil))
    }

    func testFetchThrowsAccessBlockedForBlockPage() async {
        MockURLProtocol.responseData = Data(akamaiBlockPage.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let fetcher = ArticleFetcher(
            session: URLSession(configuration: configuration),
            rendered: StubRenderedArticleFetcher(error: ArticleFetcher.FetchError.accessBlocked)
        )

        do {
            _ = try await fetcher.fetch(url: "https://example.com/article")
            XCTFail("Expected accessBlocked")
        } catch ArticleFetcher.FetchError.accessBlocked {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFetchEscalatesToRenderedFetcherWhenPlainFetchFails() async {
        MockURLProtocol.responseData = Data("<html><body>plain</body></html>".utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let renderedStub = StubRenderedArticleFetcher(html: "rendered")
        let fetcher = ArticleFetcher(
            session: URLSession(configuration: configuration),
            rendered: renderedStub
        )

        let content = try? await fetcher.fetch(url: "https://example.com/article")

        XCTAssertTrue(renderedStub.didFetchCall)
        XCTAssertEqual(content?.html, "rendered")
    }

    func testFetchThrowsWhenBothPlainAndRenderedFail() async {
        MockURLProtocol.responseData = Data("<html><body>plain</body></html>".utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let errorStub = StubRenderedArticleFetcher(error: ArticleFetcher.FetchError.accessBlocked)
        let fetcher = ArticleFetcher(
            session: URLSession(configuration: configuration),
            rendered: errorStub
        )

        do {
            _ = try await fetcher.fetch(url: "https://example.com/article")
            XCTFail("Expected error")
        } catch ArticleFetcher.FetchError.accessBlocked {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private var akamaiBlockPage: String {
        """
        <html><head><title>Access Issue Help</title></head><body>
        <h1>Access Issue Help</h1>
        <p>You are seeing this page because our security systems have detected some unusual activity on this connection.</p>
        <p>If you’re still having trouble, please contact our Customer Support Team and quote the Akamai Reference Number (ak_ref_id) below.</p>
        [{"message":"You are not authorized to access this content without a valid TollBit Token.","url":"https://tollbit.dev","metadata":{"ak_ref_id":"18.aad4ce17.1792724281.184ea3ba"}}]
        </body></html>
        """
    }

    // MARK: - Shell detection

    func testJavaScriptShellIsUnusable() {
        XCTAssertTrue(ArticleContent.isUnusable(javaScriptShell))
        XCTAssertTrue(ArticleContent.isLikelyJavaScriptShell(javaScriptShell))
    }

    func testJavaScriptShellHasNoVisibleText() {
        XCTAssertEqual("", ArticleContent.visibleText(from: javaScriptShell))
    }

    func testVisibleTextIgnoresScriptsAndTags() {
        let html = """
        <html><body><p>Hello <strong>world</strong></p><script>var text = "hidden";</script></body></html>
        """
        XCTAssertEqual("Hello world", ArticleContent.visibleText(from: html))
    }

    func testRealContentIsUsable() {
        XCTAssertFalse(ArticleContent.isUnusable("<p>Chinas Exportmotor ist ein Zeichen der Schwäche.</p>"))
    }

    func testFetchThrowsNoReadableContentForJavaScriptShell() async {
        MockURLProtocol.responseData = Data(javaScriptShell.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        // The rendered fallback also cannot read the shell, so it throws and the
        // error propagates.
        let fetcher = ArticleFetcher(
            session: URLSession(configuration: configuration),
            rendered: StubRenderedArticleFetcher(error: ArticleFetcher.FetchError.noReadableContent)
        )

        do {
            _ = try await fetcher.fetch(url: "https://example.com/article")
            XCTFail("Expected noReadableContent")
        } catch ArticleFetcher.FetchError.noReadableContent {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFetchReturnsReadableContent() async throws {
        let body = String(repeating: "This is a long enough article body for the fetcher to accept. ", count: 120)
        MockURLProtocol.responseData = Data("<html><body><p>\(body)</p></body></html>".utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let fetcher = ArticleFetcher(session: URLSession(configuration: configuration))

        let article = try await fetcher.fetch(url: "https://example.com/article")
        XCTAssertTrue(article.html.contains("long enough article body"))
    }

    // MARK: - Escalation to a rendered fetch

    func testThinPlainContentEscalatesToRenderedFetch() async throws {
        // The plain response is a short teaser, below the visible-text floor.
        let teaser = "<html><body><p>Just the first few paragraphs of the article.</p></body></html>"
        MockURLProtocol.responseData = Data(teaser.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        // The rendered fetcher returns a strictly longer body, so it wins.
        let rendered = StubRenderedArticleFetcher(html: "<html><body><p>\(String(repeating: "full article text ", count: 400))</p></body></html>")
        let fetcher = ArticleFetcher(session: URLSession(configuration: configuration), rendered: rendered)

        let article = try await fetcher.fetch(url: "https://example.com/article")
        XCTAssertEqual(ArticleContent.visibleText(from: article.html).count, ArticleContent.visibleText(from: "<html><body><p>\(String(repeating: "full article text ", count: 400))</p></body></html>").count)
        XCTAssertTrue(article.html.contains("full article text"))
    }

    func testRenderedFetchIsNotUsedWhenNotLonger() async throws {
        // The plain response is thin (under the 3000-char threshold) but over the
        // 30-char minimum, so the rendered response is only used when it is longer.
        // Here the rendered response is not longer, so the plain result is kept.
        let plain = "<html><body><p>" + String(repeating: "This is a teaser. ", count: 20) + "</p></body></html>"
        MockURLProtocol.responseData = Data(plain.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let rendered = StubRenderedArticleFetcher(html: "<html><body><p>Even shorter.</p></body></html>")
        let fetcher = ArticleFetcher(session: URLSession(configuration: configuration), rendered: rendered)

        let article = try await fetcher.fetch(url: "https://example.com/article")
        // The plain result is kept because the rendered response is not longer.
        XCTAssertTrue(article.html.contains("This is a teaser."))
    }

    func testThinPlainContentWithoutRenderedFallbackKeepsPlain() async throws {
        // When the rendered fetcher fails, the thin plain result is still
        // returned rather than throwing.
        let teaser = "<html><body><p>Just the first few paragraphs.</p></body></html>"
        MockURLProtocol.responseData = Data(teaser.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let fetcher = ArticleFetcher(session: URLSession(configuration: configuration), rendered: StubRenderedArticleFetcher(error: ArticleFetcher.FetchError.emptyResponse))

        let article = try await fetcher.fetch(url: "https://example.com/article")
        XCTAssertEqual(ArticleContent.visibleText(from: article.html), "Just the first few paragraphs.")
    }

    private var javaScriptShell: String {
        """
        <html><head>
        <title>PressReader.com - Digital Newspaper & Magazine Subscriptions</title>
        <script>window.serviceUrl = "https://ingress.pressreader.com/services/";</script>
        </head><body>
        <div id="page-skeleton"><svg><path d="M0 0"></path></svg></div>
        <script src="https://r.prcdn.co/scripts/rc/3.73.4-rc0001/app.build.min.js"></script>
        </body></html>
        """
    }
}

private final class MockURLProtocol: URLProtocol {
    static var responseData = Data()

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/html; charset=utf-8"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
