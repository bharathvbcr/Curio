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

    /// Per-test resolver. The suite runs in parallel, so this must not be shared across tests.
    private final class HostResolver: PageHostResolving, Sendable {
        private let calls = Mutex<[String: Int]>([:])
        private let handler: @Sendable (String) async throws -> [String]

        init(_ handler: @escaping @Sendable (String) async throws -> [String]) {
            self.handler = handler
        }

        func addresses(for host: String) async throws -> [String] {
            calls.withLock { $0[host, default: 0] += 1 }
            return try await handler(host)
        }

        func calls(for host: String) -> Int {
            calls.withLock { $0[host] ?? 0 }
        }

        func callCount() -> Int {
            calls.withLock { $0.values.reduce(0, +) }
        }
    }

    private func publicResolver() -> HostResolver {
        HostResolver { _ in ["203.0.113.10"] }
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
        let resolver = publicResolver()
        let title = await PageTitleFetcher.title(for: "https://cut.example/p", session: stubSession(), resolver: resolver)
        #expect(title == "Ünï Café")
        #expect(resolver.calls(for: "cut.example") == 1)
    }

    @Test func nonSuccessStatusAndNonHTTPSYieldNothing() async {
        let resolver = publicResolver()
        TitleStubProtocol.serve("gone.example", .page(status: 404, body: html("Gone")))
        #expect(await PageTitleFetcher.title(for: "https://gone.example/", session: stubSession(), resolver: resolver) == nil)
        #expect(resolver.calls(for: "gone.example") == 1)
        TitleStubProtocol.serve("plain.example", .page(status: 200, body: html("Plain")))
        #expect(await PageTitleFetcher.title(for: "http://plain.example/", session: stubSession(), resolver: resolver) == nil)
        #expect(TitleStubProtocol.hits("plain.example") == 0)
        #expect(resolver.calls(for: "plain.example") == 0)
    }

    @Test func aRedirectDowngradeToHTTPIsRefused() async {
        let resolver = publicResolver()
        TitleStubProtocol.serve("hop.example", .redirect(to: "http://downgraded.example/"))
        TitleStubProtocol.serve("downgraded.example", .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(for: "https://hop.example/", session: stubSession(), resolver: resolver)
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("downgraded.example") == 0)
        #expect(resolver.calls(for: "hop.example") == 1)
        #expect(resolver.calls(for: "downgraded.example") == 0)
    }

    @Test func loopbackAndPrivateNetworkHostsAreNeverRequested() async {
        let resolver = HostResolver { _ in ["203.0.113.10"] }
        let targets: [(url: String, host: String)] = [
            ("https://127.0.0.1/", "127.0.0.1"),
            ("https://192.168.1.1/", "192.168.1.1"),
            ("https://[::1]/", "::1"),
            ("https://printer.local/", "printer.local"),
        ]
        for target in targets {
            TitleStubProtocol.serve(target.host, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(for: target.url, session: stubSession(), resolver: resolver)
            #expect(title == nil, "\(target.url) was fetched")
            #expect(TitleStubProtocol.hits(target.host) == 0, "\(target.url) reached the network")
            #expect(resolver.calls(for: target.host) == 0, "\(target.url) was resolved")
        }
        #expect(resolver.callCount() == 0)
    }

    @Test func aRedirectIntoAPrivateHostIsRefusedBeforeItIsRequested() async {
        let resolver = publicResolver()
        TitleStubProtocol.serve("lan-hop.example", .redirect(to: "https://10.0.0.1/admin"))
        TitleStubProtocol.serve("10.0.0.1", .page(status: 200, body: html("Router")))
        let title = await PageTitleFetcher.title(for: "https://lan-hop.example/", session: stubSession(), resolver: resolver)
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("lan-hop.example") == 1)
        #expect(TitleStubProtocol.hits("10.0.0.1") == 0)
        #expect(resolver.calls(for: "lan-hop.example") == 1)
        #expect(resolver.calls(for: "10.0.0.1") == 0)
    }

    @Test func aSlowDripIsCutOffByTheResourceDeadline() async {
        TitleStubProtocol.serve("drip.example", .drip)
        let session = PageTitleFetcher.makeSession(protocolClasses: [TitleStubProtocol.self], resourceDeadline: 1)
        let started = ContinuousClock.now
        let title = await PageTitleFetcher.title(for: "https://drip.example/", session: session, resolver: publicResolver())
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
        let title = await PageTitleFetcher.title(for: "https://flood.example/", session: session, resolver: publicResolver())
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
        let resolver = publicResolver()
        TitleStubProtocol.serve("from.example", .redirect(to: "https://to.example/page"))
        TitleStubProtocol.serve("to.example", .page(status: 200, body: html("Landed")))
        let title = await PageTitleFetcher.title(for: "https://from.example/", session: stubSession(), resolver: resolver)
        #expect(title == "Landed")
        #expect(resolver.calls(for: "from.example") == 1)
        #expect(resolver.calls(for: "to.example") == 1)
    }

    // MARK: DNS rebinding

    @Test func aPublicNameThatResolvesOnlyToAPrivateAddressIsNotConnected() async {
        let cases = [
            "dns-loop.example": "127.0.0.1",
            "dns-10.example": "10.1.2.3",
            "dns-192.example": "192.168.0.5",
            "dns-link.example": "169.254.1.1",
            "dns-v6loop.example": "::1",
        ]
        for (host, address) in cases {
            #expect(!PublicHostPolicy.isPublicHost(address), "\(address) should stay private")
            let resolver = HostResolver { _ in [address] }
            TitleStubProtocol.serve(host, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(for: "https://\(host)/", session: stubSession(), resolver: resolver)
            #expect(title == nil, "\(host) -> \(address) was fetched")
            #expect(TitleStubProtocol.hits(host) == 0, "\(host) -> \(address) reached the network")
            #expect(resolver.calls(for: host) == 1, "\(host) was not resolved")
            #expect(resolver.callCount() == 1)
        }
    }

    @Test func aRedirectToAHostThatResolvesPrivateIsNotFollowed() async {
        let resolver = HostResolver { host in
            host == "rebind.example" ? ["127.0.0.1"] : ["203.0.113.10"]
        }
        TitleStubProtocol.serve("rebind-from.example", .redirect(to: "https://rebind.example/secret"))
        TitleStubProtocol.serve("rebind.example", .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(
            for: "https://rebind-from.example/",
            session: stubSession(),
            resolver: resolver
        )
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("rebind-from.example") == 1)
        #expect(TitleStubProtocol.hits("rebind.example") == 0)
        #expect(resolver.calls(for: "rebind-from.example") == 1)
        #expect(resolver.calls(for: "rebind.example") == 1)
    }

    @Test func literalPrivateHostsNeverResolveOrConnect() async throws {
        let resolver = HostResolver { _ in ["203.0.113.10"] }
        let urls = [
            "https://127.0.0.1/",
            "https://10.0.0.1/",
            "https://192.168.1.1/",
            "https://169.254.1.1/",
            "https://[::1]/",
        ]
        for url in urls {
            let host = try #require(URL(string: url)?.host)
            TitleStubProtocol.serve(host, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(for: url, session: stubSession(), resolver: resolver)
            #expect(title == nil, "\(url) was fetched")
            #expect(TitleStubProtocol.hits(host) == 0, "\(url) reached the network")
        }
        #expect(resolver.callCount() == 0)
    }

    @Test func aMixedPublicAndPrivateAnswerIsNotConnected() async {
        let resolver = HostResolver { _ in ["203.0.113.10", "10.1.2.3"] }
        TitleStubProtocol.serve("mixed.example", .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(for: "https://mixed.example/", session: stubSession(), resolver: resolver)
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("mixed.example") == 0)
        #expect(resolver.calls(for: "mixed.example") == 1)
    }

    @Test func resolverFailureEmptyListAndTimeoutDoNotConnect() async {
        struct Broken: Error {}
        let throwing = HostResolver { _ in throw Broken() }
        TitleStubProtocol.serve("throw.example", .page(status: 200, body: html("Secret")))
        let thrown = await PageTitleFetcher.title(for: "https://throw.example/", session: stubSession(), resolver: throwing)
        #expect(thrown == nil)
        #expect(TitleStubProtocol.hits("throw.example") == 0)
        #expect(throwing.calls(for: "throw.example") == 1)

        let empty = HostResolver { _ in [] }
        TitleStubProtocol.serve("empty.example", .page(status: 200, body: html("Secret")))
        let blank = await PageTitleFetcher.title(for: "https://empty.example/", session: stubSession(), resolver: empty)
        #expect(blank == nil)
        #expect(TitleStubProtocol.hits("empty.example") == 0)
        #expect(empty.calls(for: "empty.example") == 1)

        // Ignores cancellation and would answer with a public address five seconds later. That answer must not connect.
        let slow = HostResolver { _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    continuation.resume(returning: ["203.0.113.10"])
                }
            }
        }
        TitleStubProtocol.serve("slow.example", .page(status: 200, body: html("Secret")))
        let started = ContinuousClock.now
        let timedOut = await PageTitleFetcher.title(
            for: "https://slow.example/",
            session: stubSession(),
            resolver: slow,
            resolveTimeout: .milliseconds(200)
        )
        #expect(timedOut == nil)
        #expect(TitleStubProtocol.hits("slow.example") == 0)
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(slow.calls(for: "slow.example") == 1)
    }

    @Test func aNameThatResolvesToAPublicAddressStillReturnsTheTitle() async {
        #expect(PublicHostPolicy.isPublicHost("203.0.113.10"))
        let resolver = HostResolver { _ in ["203.0.113.10"] }
        TitleStubProtocol.serve("allow.example", .page(status: 200, body: html("Stub Title")))
        let title = await PageTitleFetcher.title(for: "https://allow.example/", session: stubSession(), resolver: resolver)
        #expect(title == "Stub Title")
        #expect(TitleStubProtocol.hits("allow.example") == 1)
        #expect(resolver.calls(for: "allow.example") == 1)
    }

    @Test func anIPv4MappedLoopbackAnswerIsNotConnected() async {
        #expect(PublicHostPolicy.isPublicHost("::ffff:127.0.0.1") == false)
        let resolver = HostResolver { _ in ["::ffff:127.0.0.1"] }
        TitleStubProtocol.serve("mapped.example", .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(for: "https://mapped.example/", session: stubSession(), resolver: resolver)
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("mapped.example") == 0)
        #expect(resolver.calls(for: "mapped.example") == 1)
    }

    @Test func cancellingResolutionNeverConnects() async {
        TitleStubProtocol.serve("cancel.example", .page(status: 200, body: html("Nope")))
        let resolver = HostResolver { _ in
            try await Task.sleep(for: .seconds(30))
            return ["203.0.113.10"]
        }
        let started = ContinuousClock.now
        let task = Task {
            await PageTitleFetcher.title(
                for: "https://cancel.example/",
                session: stubSession(),
                resolver: resolver,
                resolveTimeout: .seconds(30)
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let title = await task.value
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("cancel.example") == 0)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func aRedirectWhoseLookupTimesOutIsNotFollowed() async {
        // The public answer arrives after resolveTimeout and before the 5s request timeout, so following it would show a hit.
        // A declined redirect on the stub protocol still sits until that request timeout, so the bound is the request timeout, not the DNS timeout.
        let resolver = HostResolver { host in
            if host == "slow-hop.example" {
                return await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                        continuation.resume(returning: ["203.0.113.10"])
                    }
                }
            } else {
                return ["203.0.113.10"]
            }
        }
        TitleStubProtocol.serve("fast-hop.example", .redirect(to: "https://slow-hop.example/next"))
        TitleStubProtocol.serve("slow-hop.example", .page(status: 200, body: html("Secret")))
        let started = ContinuousClock.now
        let title = await PageTitleFetcher.title(
            for: "https://fast-hop.example/",
            session: stubSession(),
            resolver: resolver,
            resolveTimeout: .milliseconds(200)
        )
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("fast-hop.example") == 1)
        #expect(TitleStubProtocol.hits("slow-hop.example") == 0)
        #expect(ContinuousClock.now - started < .seconds(6))
    }

    @Test func aRedirectToAMixedAnswerIsNotFollowed() async {
        let resolver = HostResolver { host in
            host == "mixed-hop.example" ? ["203.0.113.10", "10.1.2.3"] : ["203.0.113.10"]
        }
        TitleStubProtocol.serve("mixed-from.example", .redirect(to: "https://mixed-hop.example/x"))
        TitleStubProtocol.serve("mixed-hop.example", .page(status: 200, body: html("Nope")))
        let title = await PageTitleFetcher.title(for: "https://mixed-from.example/", session: stubSession(), resolver: resolver)
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("mixed-from.example") == 1)
        #expect(TitleStubProtocol.hits("mixed-hop.example") == 0)
    }

    @Test func resolvedIPv6LinkLocalAndUniqueLocalAreNotConnected() async {
        let cases = ["dns-fe80.example": "fe80::1", "dns-ula.example": "fc00::1"]
        for (host, address) in cases {
            #expect(!PublicHostPolicy.isPublicHost(address))
            let resolver = HostResolver { _ in [address] }
            TitleStubProtocol.serve(host, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(for: "https://\(host)/", session: stubSession(), resolver: resolver)
            #expect(title == nil)
            #expect(TitleStubProtocol.hits(host) == 0)
            #expect(resolver.calls(for: host) == 1)
        }
    }
}
