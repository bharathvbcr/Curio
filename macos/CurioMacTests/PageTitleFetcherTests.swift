import Foundation
import Synchronization
import Testing
@testable import Curio

/// Serves canned responses so the fetcher is exercised without a network. Routes are keyed by host,
/// so each test owns a unique host and the suite can run in parallel.
final class TitleStubProtocol: URLProtocol, @unchecked Sendable {
    enum Route: Sendable {
        case page(status: Int, body: Data)
        case redirect(to: String)
        case drip
        /// A full body past the byte cap, then an endless trickle — the fetcher must hang up.
        case flood(Data)
    }

    private struct State {
        var routes: [String: Route] = [:]
        var hits: [String: Int] = [:]
        var stops: [String: Int] = [:]
    }

    private static let state = Mutex(State())
    private let stopped = Mutex(false)

    static func serve(_ host: String, _ route: Route) {
        state.withLock { $0.routes[host] = route }
    }

    static func hits(_ host: String) -> Int {
        state.withLock { $0.hits[host] ?? 0 }
    }

    static func stops(_ host: String) -> Int {
        state.withLock { $0.stops[host] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let route = Self.state.withLock { state -> Route? in
            state.hits[host, default: 0] += 1
            return state.routes[host]
        }
        switch route {
        case let .page(status, body):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target):
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
        case .drip:
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            drip()
        case let .flood(body):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            drip()
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        }
    }

    private func drip() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [self] in
            if stopped.withLock({ $0 }) { return }
            client?.urlProtocol(self, didLoad: Data("<p>".utf8))
            drip()
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
        if let host = request.url?.host {
            Self.state.withLock { $0.stops[host, default: 0] += 1 }
        }
    }
}

@Suite struct PageTitleFetcherTests {
    private func stubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TitleStubProtocol.self]
        return URLSession(configuration: config)
    }

    private func html(_ title: String) -> Data {
        Data("<html><head><title>\(title)</title></head><body></body></html>".utf8)
    }

    // MARK: parsing

    @Test func metaContentKeepsAnApostropheInsideDoubleQuotes() {
        let page = #"<head><meta property="og:title" content="Don't Panic"></head>"#
        #expect(PageTitleFetcher.parseTitle(page) == "Don't Panic")
    }

    @Test func metaContentKeepsDoubleQuotesInsideSingleQuotes() {
        let page = #"<meta name='og:title' content='He said "hi" twice'>"#
        #expect(PageTitleFetcher.parseTitle(page) == #"He said "hi" twice"#)
    }

    @Test func metaContentBeforeThePropertyAttributeStillParses() {
        let page = #"<meta content="Reordered" property="og:title" />"#
        #expect(PageTitleFetcher.parseTitle(page) == "Reordered")
    }

    @Test func entitiesAreDecoded() {
        #expect(PageTitleFetcher.parseTitle("<title>Fish &amp; Chips &#8212; &quot;Hot&quot; &#x41;</title>") == #"Fish & Chips — "Hot" A"#)
        #expect(PageTitleFetcher.parseTitle("<title>&amp;lt;b&amp;gt;</title>") == "&lt;b&gt;")
    }

    @Test func controlAndBidiOverrideCharactersNeverReachATitle() {
        #expect(PageTitleFetcher.parseTitle("<title>safe&#0;title</title>") == "safetitle")
        #expect(PageTitleFetcher.parseTitle("<title>invoice&#x202E;fdp.exe</title>") == "invoicefdp.exe")
        #expect(PageTitleFetcher.parseTitle("<title>a\u{2066}b\u{202D}c\u{7}d</title>") == "abcd")
        #expect(PageTitleFetcher.parseTitle("<title>&#x202E;</title>") == nil)
    }

    @Test func emptyOgTitleFallsBackToTheTitleTag() {
        let page = #"<meta property="og:title" content=""><title>Plain</title>"#
        #expect(PageTitleFetcher.parseTitle(page) == "Plain")
    }

    @Test func missingTitleIsNil() {
        #expect(PageTitleFetcher.parseTitle("<html><body>hi</body></html>") == nil)
        #expect(PageTitleFetcher.parseTitle("<title>   </title>") == nil)
        #expect(PageTitleFetcher.parseTitle("<title>never closed") == nil)
    }

    @Test func whitespaceInsideATitleCollapses() {
        #expect(PageTitleFetcher.parseTitle("<title>\n  One\n   Two\t</title>") == "One Two")
    }

    @Test func aHugeTitleIsClipped() throws {
        let long = String(repeating: "x", count: 5_000)
        let title = try #require(PageTitleFetcher.parseTitle("<title>\(long)</title>"))
        #expect(title.count == 300)
    }

    // MARK: fetching

    @Test func aCutInTheMiddleOfACodepointStillDecodesAsUTF8() async {
        let head = "<html><head><title>Ünï Café</title></head><body>"
        var bytes = Data(head.utf8)
        bytes.append(Data(repeating: UInt8(ascii: "a"), count: PageTitleFetcher.byteCap - bytes.count - 1))
        bytes.append(Data("é".utf8))
        bytes.append(Data(repeating: UInt8(ascii: "b"), count: 64))
        TitleStubProtocol.serve("cut.example", .page(status: 200, body: bytes))
        let title = await PageTitleFetcher.title(for: "https://cut.example/p", session: stubSession())
        #expect(title == "Ünï Café")
    }

    @Test func nonSuccessStatusAndNonHTTPSYieldNothing() async {
        TitleStubProtocol.serve("gone.example", .page(status: 404, body: html("Gone")))
        #expect(await PageTitleFetcher.title(for: "https://gone.example/", session: stubSession()) == nil)
        TitleStubProtocol.serve("plain.example", .page(status: 200, body: html("Plain")))
        #expect(await PageTitleFetcher.title(for: "http://plain.example/", session: stubSession()) == nil)
        #expect(TitleStubProtocol.hits("plain.example") == 0)
    }

    @Test func aRedirectDowngradeToHTTPIsRefused() async {
        TitleStubProtocol.serve("hop.example", .redirect(to: "http://downgraded.example/"))
        TitleStubProtocol.serve("downgraded.example", .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(for: "https://hop.example/", session: stubSession())
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("downgraded.example") == 0)
    }

    @Test func loopbackAndPrivateNetworkHostsAreNeverRequested() async {
        let targets: [(url: String, host: String)] = [
            ("https://127.0.0.1/", "127.0.0.1"),
            ("https://192.168.1.1/", "192.168.1.1"),
            ("https://[::1]/", "::1"),
            ("https://printer.local/", "printer.local"),
        ]
        for target in targets {
            TitleStubProtocol.serve(target.host, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(for: target.url, session: stubSession())
            #expect(title == nil, "\(target.url) was fetched")
            #expect(TitleStubProtocol.hits(target.host) == 0, "\(target.url) reached the network")
        }
    }

    @Test func aRedirectIntoAPrivateHostIsRefusedBeforeItIsRequested() async {
        TitleStubProtocol.serve("lan-hop.example", .redirect(to: "https://10.0.0.1/admin"))
        TitleStubProtocol.serve("10.0.0.1", .page(status: 200, body: html("Router")))
        let title = await PageTitleFetcher.title(for: "https://lan-hop.example/", session: stubSession())
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("lan-hop.example") == 1)
        #expect(TitleStubProtocol.hits("10.0.0.1") == 0)
    }

    @Test func aSlowDripIsCutOffByTheResourceDeadline() async {
        TitleStubProtocol.serve("drip.example", .drip)
        let session = PageTitleFetcher.makeSession(protocolClasses: [TitleStubProtocol.self], resourceDeadline: 1)
        let started = ContinuousClock.now
        let title = await PageTitleFetcher.title(for: "https://drip.example/", session: session)
        let elapsed = ContinuousClock.now - started
        #expect(title == nil)
        #expect(elapsed < .seconds(5))
    }

    @Test func theDownloadStopsOnceTheByteCapIsReached() async throws {
        var body = Data("<html><head><title>Capped</title></head><body>".utf8)
        body.append(Data(repeating: UInt8(ascii: "a"), count: PageTitleFetcher.byteCap))
        TitleStubProtocol.serve("flood.example", .flood(body))
        let session = PageTitleFetcher.makeSession(protocolClasses: [TitleStubProtocol.self], resourceDeadline: 30)
        defer { session.invalidateAndCancel() }
        let title = await PageTitleFetcher.title(for: "https://flood.example/", session: session)
        #expect(title == "Capped")
        for _ in 0..<20 where TitleStubProtocol.stops("flood.example") == 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(TitleStubProtocol.stops("flood.example") >= 1)
    }

    @Test func theDefaultSessionIsEphemeralWithAnOverallDeadline() {
        let config = PageTitleFetcher.makeSession().configuration
        #expect(config.timeoutIntervalForResource == PageTitleFetcher.resourceDeadline)
        #expect(config.timeoutIntervalForResource > config.timeoutIntervalForRequest)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.urlCredentialStorage == nil)
    }

    // MARK: titled body

    @Test func aFetchedTitleIsPrependedOnce() {
        #expect(MacDeskLibrary.bodyWithTitle("see https://a.example/x", title: "A Title") == "A Title\nsee https://a.example/x")
        #expect(MacDeskLibrary.bodyWithTitle("a title here https://a.example/x", title: "A Title") == "a title here https://a.example/x")
    }

    @Test func aTitleThatWouldOverflowTheCapIsDropped() {
        let body = String(repeating: "a", count: MacDeskLibrary.maxNewBookmarkLength - 10)
        let joined = MacDeskLibrary.bodyWithTitle(body, title: "Quite a long page title")
        #expect(joined == body)
        let fits = MacDeskLibrary.bodyWithTitle(String(repeating: "a", count: 100), title: String(repeating: "t", count: 900))
        #expect(fits.count == 300 + 1 + 100)
        #expect(fits.count <= MacDeskLibrary.maxNewBookmarkLength)
    }

    @Test func aRedirectWithinHTTPSIsFollowed() async {
        TitleStubProtocol.serve("from.example", .redirect(to: "https://to.example/page"))
        TitleStubProtocol.serve("to.example", .page(status: 200, body: html("Landed")))
        let title = await PageTitleFetcher.title(for: "https://from.example/", session: stubSession())
        #expect(title == "Landed")
    }
}
