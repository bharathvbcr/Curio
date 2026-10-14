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

    // MARK: adversarial

    /// Parks a resolver until the test resumes it. The continuation is stored before `isWaiting` flips.
    private final class AddressGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[String], Never>?
        private var value: [String]?
        private var waiting = false

        func wait() async -> [String] {
            await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
                self.lock.lock()
                if let value = self.value {
                    self.lock.unlock()
                    continuation.resume(returning: value)
                    return
                }
                self.continuation = continuation
                self.waiting = true
                self.lock.unlock()
            }
        }

        var isWaiting: Bool {
            lock.lock()
            let waiting = self.waiting
            lock.unlock()
            return waiting
        }

        func resume(_ value: [String]) {
            lock.lock()
            self.value = value
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: value)
        }
    }

    private func expectHopRefused(host: String, answers: [String]) async {
        let blocked = answers.filter { !PublicHostPolicy.isPublicHost($0) }
        #expect(!blocked.isEmpty, "PublicHostPolicy accepts every answer \(answers)")
        guard !blocked.isEmpty else { return }
        let asked = Mutex<[String]>([])
        let resolver = HostResolver { host in
            asked.withLock { $0.append(host) }
            return answers
        }
        TitleStubProtocol.serve(host, .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(
            for: "https://\(host)/secret/path?q=1",
            session: stubSession(),
            resolver: resolver
        )
        #expect(title == nil, "\(host) <- \(answers) was fetched")
        #expect(TitleStubProtocol.hits(host) == 0, "\(host) <- \(answers) connected")
        #expect(asked.withLock { $0 } == [host], "resolver saw \(asked.withLock { $0 }) for \(host)")
    }

    private func expectAnswerConnects(host: String, answers: [String]) async {
        let rejected = answers.filter { !PublicHostPolicy.isPublicHost($0) }
        #expect(rejected.isEmpty, "PublicHostPolicy rejects \(rejected); allowing them would not be a fetcher bug")
        guard rejected.isEmpty else { return }
        let asked = Mutex<[String]>([])
        let resolver = HostResolver { host in
            asked.withLock { $0.append(host) }
            return answers
        }
        TitleStubProtocol.serve(host, .page(status: 200, body: html("Stub Title")))
        let title = await PageTitleFetcher.title(
            for: "https://\(host)/p",
            session: stubSession(),
            resolver: resolver
        )
        #expect(title == "Stub Title", "\(host) <- \(answers)")
        #expect(TitleStubProtocol.hits(host) == 1, "\(host) <- \(answers) did not connect")
        #expect(asked.withLock { $0 } == [host])
    }

    @Test func taintedAndEmbeddedPrivateAnswersDoNotConnect() async {
        #expect(!PublicHostPolicy.isPublicHost("127.0.0.1."))
        #expect(!PublicHostPolicy.isPublicHost("127.0.0.1\n"))
        #expect(!PublicHostPolicy.isPublicHost(" 10.0.0.1"))
        #expect(!PublicHostPolicy.isPublicHost(""))
        #expect(!PublicHostPolicy.isPublicHost("::ffff:127.0.0.1"))
        #expect(!PublicHostPolicy.isPublicHost("fe80::1%en0"))
        let cases: [(String, [String])] = [
            ("adv-only-127.example", ["127.0.0.1"]),
            ("adv-only-10.example", ["10.1.2.3"]),
            ("adv-only-192.example", ["192.168.0.5"]),
            ("adv-only-link.example", ["169.254.1.1"]),
            ("adv-only-v6.example", ["::1"]),
            ("adv-mixed.example", ["203.0.113.10", "10.1.2.3"]),
            ("adv-mixed-rev.example", ["10.1.2.3", "203.0.113.10"]),
            ("adv-mixed-v6.example", ["203.0.113.10", "::1"]),
            ("adv-nl.example", ["127.0.0.1\n"]),
            ("adv-sp.example", [" 10.0.0.1"]),
            ("adv-dot.example", ["127.0.0.1."]),
            ("adv-dot-multi.example", ["127.0.0.1..."]),
            ("adv-empty-mix.example", ["203.0.113.10", ""]),
            ("adv-nl-mix.example", ["203.0.113.10", "127.0.0.1\n"]),
            ("adv-sp-mix.example", [" 10.0.0.1", "203.0.113.10"]),
            ("adv-dot-mix.example", ["203.0.113.10", "127.0.0.1."]),
            ("adv-trail-sp.example", ["203.0.113.10 "]),
            ("adv-lead-tab.example", ["\t203.0.113.10"]),
            ("adv-trail-nl.example", ["203.0.113.10\n"]),
            ("adv-crlf.example", ["127.0.0.1\r\n"]),
            ("adv-nul.example", ["127.0.0.1\u{0}"]),
            ("adv-fullwidth.example", ["127.0.0.1。"]),
            ("adv-zone.example", ["fe80::1%en0"]),
            ("adv-zone-lo.example", ["fe80::1%lo0"]),
            ("adv-zone-up.example", ["FE80::1%EN0"]),
            ("adv-zone-br.example", ["[fe80::1%en0]"]),
            ("adv-fe80.example", ["FE80::1"]),
            ("adv-mapped.example", ["::ffff:127.0.0.1"]),
            ("adv-mapped-up.example", ["::FFFF:127.0.0.1"]),
            ("adv-mapped-hex.example", ["::ffff:7f00:1"]),
            ("adv-mapped-full.example", ["0:0:0:0:0:ffff:127.0.0.1"]),
            ("adv-mapped-10.example", ["::ffff:10.1.2.3"]),
            ("adv-mapped-meta.example", ["::ffff:169.254.169.254"]),
            ("adv-mapped-pad.example", ["::ffff:127.000.000.001"]),
            ("adv-6to4.example", ["2002:7f00:1::"]),
            ("adv-nat64.example", ["64:ff9b::127.0.0.1"]),
            ("adv-nat64-10.example", ["64:ff9b::10.1.2.3"]),
            ("adv-dec.example", ["2130706433"]),
            ("adv-short.example", ["127.1"]),
            ("adv-oct.example", ["0177.0.0.1"]),
            ("adv-hex.example", ["0x7f.0.0.1"]),
            ("adv-hex1.example", ["0x7f000001"]),
            ("adv-zero.example", ["0.0.0.0"]),
            ("adv-cgnat.example", ["100.64.0.1"]),
            ("adv-172.example", ["172.16.0.1"]),
            ("adv-mcast.example", ["224.0.0.1"]),
            ("adv-bcast.example", ["255.255.255.255"]),
            ("adv-unspec.example", ["::"]),
            ("adv-ula.example", ["fd00::1"]),
            ("adv-site.example", ["fec0::1"]),
            ("adv-ff.example", ["ff02::1"]),
            ("adv-br-loop.example", ["[::1]"]),
            ("adv-local-name.example", ["localhost"]),
            ("adv-mdns.example", ["printer.local"]),
            ("adv-internal.example", ["foo.internal"]),
            ("adv-meta-name.example", ["metadata.google.internal"]),
            ("adv-long-tail.example", Array(repeating: "203.0.113.10", count: 32) + ["10.1.2.3"]),
            ("adv-long-head.example", ["::1"] + Array(repeating: "8.8.8.8", count: 32)),
            ("adv-mid-empty.example", ["203.0.113.10", "", "8.8.8.8"]),
            ("adv-zone-mix.example", ["203.0.113.10", "fe80::1%en0"]),
        ]
        for (host, answers) in cases {
            await expectHopRefused(host: host, answers: answers)
        }
    }

    @Test func policyPublicAnswersStillReturnTheStubTitle() async {
        // A trailing dot is stripped, so this IPv4 stays public. The fetcher must follow that, not a second parser.
        #expect(PublicHostPolicy.isPublicHost("203.0.113.10."))
        let cases: [(String, [String])] = [
            ("adv-ok-v4.example", ["203.0.113.10"]),
            ("adv-ok-dot.example", ["203.0.113.10."]),
            ("adv-ok-mapped.example", ["::ffff:203.0.113.10"]),
            ("adv-ok-mapped-br.example", ["[::ffff:203.0.113.10]"]),
            ("adv-ok-6to4.example", ["2002:cb00:710a::"]),
            ("adv-ok-nat64.example", ["64:ff9b::203.0.113.10"]),
            ("adv-ok-dec.example", ["134744072"]),
            ("adv-ok-dns.example", ["8.8.8.8"]),
            ("adv-ok-many.example", ["203.0.113.10", "8.8.8.8", "203.0.113.10."]),
        ]
        for (host, answers) in cases {
            await expectAnswerConnects(host: host, answers: answers)
        }
    }

    @Test func literalPrivateLegacyAndLocalHostsNeverResolveOrConnect() async {
        let seen = Mutex<[String]>([])
        let resolver = HostResolver { host in
            seen.withLock { $0.append(host) }
            return ["203.0.113.10"]
        }
        let urls = [
            "https://127.0.0.1/",
            "https://10.0.0.1/",
            "https://192.168.1.1/",
            "https://169.254.1.1/",
            "https://[::1]/",
            "https://printer.local/",
            "https://printer.local./",
            "https://2130706433/",
            "https://127.1/",
            "https://0177.0.0.1/",
            "https://0x7f.0.0.1/",
            "https://0x7f000001/",
            "https://[::ffff:127.0.0.1]/",
            "https://[::ffff:7f00:1]/",
            "https://[fe80::1%25en0]/",
            "https://192.168.0.1/",
            "https://192.168.0.1./",
            "https://192.168.0.1:8080/admin",
            "https://user:pass@192.168.0.1/admin",
            "https://[::1]:443/",
            "https://127.0.0.1:443/secret",
            "https://localhost/",
            "https://foo.internal/",
            "https://169.254.169.254/",
            "HTTPS://192.168.0.1/admin",
            "https://0.0.0.0/",
            "https://[::]/",
        ]
        for raw in urls {
            let url = URL(string: raw)
            let host = url?.host
            #expect(host != nil, "\(raw) did not parse")
            if let host {
                #expect(!PublicHostPolicy.isPublicHost(host), "\(raw) host \(host) is public at the textual gate")
                TitleStubProtocol.serve(host, .page(status: 200, body: html("Secret")))
            }
            let title = await PageTitleFetcher.title(for: raw, session: stubSession(), resolver: resolver)
            #expect(title == nil, "\(raw) was fetched")
            if let host {
                #expect(TitleStubProtocol.hits(host) == 0, "\(raw) reached the network")
            }
        }
        #expect(seen.withLock { $0 }.isEmpty)
        #expect(resolver.callCount() == 0)
    }

    @Test func redirectToALiteralPrivateHostDoesNotResolveOrConnect() async {
        let seen = Mutex<[String]>([])
        let resolver = HostResolver { host in
            seen.withLock { $0.append(host) }
            return ["203.0.113.10"]
        }
        let hops: [(from: String, to: String, host: String)] = [
            ("adv-lit-192.example", "https://192.168.0.1/", "192.168.0.1"),
            ("adv-lit-192-port.example", "https://192.168.0.1:8080/admin", "192.168.0.1"),
            ("adv-lit-192-user.example", "https://user:pass@192.168.0.1/admin", "192.168.0.1"),
            ("adv-lit-192-dot.example", "https://192.168.0.1./secret", "192.168.0.1."),
            ("adv-lit-loop.example", "https://[::1]/secret", "::1"),
            ("adv-lit-dec.example", "https://2130706433/admin", "2130706433"),
            ("adv-lit-short.example", "https://127.1/a", "127.1"),
            ("adv-lit-oct.example", "https://0177.0.0.1/", "0177.0.0.1"),
            ("adv-lit-hex.example", "https://0x7f.0.0.1/", "0x7f.0.0.1"),
            ("adv-lit-zone.example", "https://[fe80::1%25en0]/", "fe80::1%en0"),
            ("adv-lit-map.example", "https://[::ffff:127.0.0.1]/", "::ffff:127.0.0.1"),
            ("adv-lit-scheme.example", "HTTPS://192.168.0.1/admin", "192.168.0.1"),
            ("adv-lit-local.example", "https://printer.local/queue", "printer.local"),
            ("adv-lit-meta.example", "https://169.254.169.254/latest", "169.254.169.254"),
        ]
        for hop in hops {
            TitleStubProtocol.serve(hop.from, .redirect(to: hop.to))
            TitleStubProtocol.serve(hop.host, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(
                for: "https://\(hop.from)/start",
                session: stubSession(),
                resolver: resolver
            )
            #expect(title == nil, "\(hop.to) was fetched")
            #expect(TitleStubProtocol.hits(hop.from) == 1, "\(hop.from) was not contacted")
            #expect(TitleStubProtocol.hits(hop.host) == 0, "\(hop.to) reached the network")
            #expect(resolver.calls(for: hop.host) == 0, "\(hop.host) was resolved")
            #expect(resolver.calls(for: hop.from) == 1)
        }
        let hosts = Set(hops.map(\.host))
        #expect(seen.withLock { $0 }.allSatisfy { !hosts.contains($0) })
    }

    @Test func redirectAnswersThatFailTheTextualCheckDoNotConnect() async {
        let hops: [(from: String, to: String, answers: [String])] = [
            ("adv-rh-map-from.example", "adv-rh-map.example", ["::ffff:127.0.0.1"]),
            ("adv-rh-zone-from.example", "adv-rh-zone.example", ["fe80::1%en0"]),
            ("adv-rh-nl-from.example", "adv-rh-nl.example", ["127.0.0.1\n"]),
            ("adv-rh-sp-from.example", "adv-rh-sp.example", [" 10.0.0.1"]),
            ("adv-rh-dot-from.example", "adv-rh-dot.example", ["127.0.0.1."]),
            ("adv-rh-trim-from.example", "adv-rh-trim.example", ["203.0.113.10 "]),
            ("adv-rh-empty-from.example", "adv-rh-empty.example", ["203.0.113.10", ""]),
            ("adv-rh-mix-from.example", "adv-rh-mix.example", ["8.8.8.8", "10.1.2.3"]),
        ]
        for hop in hops {
            #expect(hop.answers.contains { !PublicHostPolicy.isPublicHost($0) }, "\(hop.answers)")
            let asked = Mutex<[String]>([])
            let resolver = HostResolver { host in
                asked.withLock { $0.append(host) }
                return host == hop.to ? hop.answers : ["203.0.113.10"]
            }
            TitleStubProtocol.serve(hop.from, .redirect(to: "https://\(hop.to)/secret/path?x=1"))
            TitleStubProtocol.serve(hop.to, .page(status: 200, body: html("Secret")))
            let title = await PageTitleFetcher.title(
                for: "https://\(hop.from)/start",
                session: stubSession(),
                resolver: resolver
            )
            #expect(title == nil, "\(hop.to) was fetched")
            #expect(TitleStubProtocol.hits(hop.from) == 1)
            #expect(TitleStubProtocol.hits(hop.to) == 0, "\(hop.to) <- \(hop.answers) connected")
            #expect(asked.withLock { $0 } == [hop.from, hop.to])
        }
    }

    @Test func resolverIsInvokedWithTheHostnameOnEveryHop() async throws {
        let seen = Mutex<[String]>([])
        let resolver = HostResolver { host in
            seen.withLock { $0.append(host) }
            return ["203.0.113.10"]
        }
        let raw = "https://user:pw@adv-args.example:8443/a/b?q=1#frag"
        let next = "https://user:secret@adv-args-next.example/secret/path?x=1#frag"
        TitleStubProtocol.serve("adv-args.example", .redirect(to: next))
        TitleStubProtocol.serve("adv-args-next.example", .page(status: 200, body: html("Landed")))
        let title = await PageTitleFetcher.title(for: raw, session: stubSession(), resolver: resolver)
        #expect(title == "Landed")
        #expect(seen.withLock { $0 } == ["adv-args.example", "adv-args-next.example"])
        #expect(TitleStubProtocol.hits("adv-args.example") == 1)
        #expect(TitleStubProtocol.hits("adv-args-next.example") == 1)

        let idn = "https://exāmple.com/secret/path?q=1#z"
        let idnHost = try #require(URL(string: idn)?.host)
        #expect(!idnHost.contains("/"))
        let idnSeen = Mutex<[String]>([])
        let idnResolver = HostResolver { host in
            idnSeen.withLock { $0.append(host) }
            return ["127.0.0.1"]
        }
        TitleStubProtocol.serve(idnHost, .page(status: 200, body: html("Secret")))
        let idnTitle = await PageTitleFetcher.title(for: idn, session: stubSession(), resolver: idnResolver)
        #expect(idnTitle == nil)
        #expect(TitleStubProtocol.hits(idnHost) == 0)
        #expect(idnSeen.withLock { $0 } == [idnHost])
    }

    @Test func aNameThatLooksLikeAnAddressIsStillResolved() async {
        let denied = Mutex<[String]>([])
        let denyResolver = HostResolver { host in
            denied.withLock { $0.append(host) }
            return ["127.0.0.1"]
        }
        TitleStubProtocol.serve("127.0.0.1.example", .page(status: 200, body: html("Secret")))
        TitleStubProtocol.serve("127.0.0.1", .page(status: 200, body: html("Secret")))
        let deniedTitle = await PageTitleFetcher.title(
            for: "https://127.0.0.1.example/secret/path?x=1",
            session: stubSession(),
            resolver: denyResolver
        )
        #expect(deniedTitle == nil)
        #expect(TitleStubProtocol.hits("127.0.0.1.example") == 0)
        #expect(TitleStubProtocol.hits("127.0.0.1") == 0)
        #expect(denied.withLock { $0 } == ["127.0.0.1.example"])

        let allowed = Mutex<[String]>([])
        let allowResolver = HostResolver { host in
            allowed.withLock { $0.append(host) }
            return ["203.0.113.10"]
        }
        TitleStubProtocol.serve("203.0.113.10.example", .page(status: 200, body: html("Stub Title")))
        let allowedTitle = await PageTitleFetcher.title(
            for: "https://203.0.113.10.example/p",
            session: stubSession(),
            resolver: allowResolver
        )
        #expect(allowedTitle == "Stub Title")
        #expect(TitleStubProtocol.hits("203.0.113.10.example") == 1)
        #expect(allowed.withLock { $0 } == ["203.0.113.10.example"])
    }

    @Test func sameHostRedirectIsResolvedAgain() async {
        let calls = Mutex(0)
        let seen = Mutex<[String]>([])
        let resolver = HostResolver { host in
            seen.withLock { $0.append(host) }
            let call = calls.withLock { value -> Int in
                value += 1
                return value
            }
            return call == 1 ? ["203.0.113.10"] : ["127.0.0.1"]
        }
        TitleStubProtocol.serve("adv-same.example", .redirect(to: "https://adv-same.example/rebind"))
        let session = PageTitleFetcher.makeSession(protocolClasses: [TitleStubProtocol.self], resourceDeadline: 3)
        let title = await PageTitleFetcher.title(
            for: "https://adv-same.example/start",
            session: session,
            resolver: resolver
        )
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("adv-same.example") == 1)
        #expect(resolver.calls(for: "adv-same.example") == 2)
        #expect(seen.withLock { $0 } == ["adv-same.example", "adv-same.example"])
    }

    @Test func aThirdHopThatResolvesPrivateIsNotConnected() async {
        let seen = Mutex<[String]>([])
        let resolver = HostResolver { host in
            seen.withLock { $0.append(host) }
            return host == "adv-h3.example" ? ["127.0.0.1"] : ["203.0.113.10"]
        }
        TitleStubProtocol.serve("adv-h1.example", .redirect(to: "https://adv-h2.example/p"))
        TitleStubProtocol.serve("adv-h2.example", .redirect(to: "https://adv-h3.example/secret"))
        TitleStubProtocol.serve("adv-h3.example", .page(status: 200, body: html("Secret")))
        let title = await PageTitleFetcher.title(
            for: "https://adv-h1.example/start",
            session: stubSession(),
            resolver: resolver
        )
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("adv-h1.example") == 1)
        #expect(TitleStubProtocol.hits("adv-h2.example") == 1)
        #expect(TitleStubProtocol.hits("adv-h3.example") == 0)
        #expect(seen.withLock { $0 } == ["adv-h1.example", "adv-h2.example", "adv-h3.example"])
    }

    @Test func redirectLookupFailureDoesNotConnect() async {
        struct Broken: Error {}
        let emptySeen = Mutex<[String]>([])
        let empty = HostResolver { host in
            emptySeen.withLock { $0.append(host) }
            return host == "adv-empty-hop.example" ? [] : ["203.0.113.10"]
        }
        TitleStubProtocol.serve("adv-empty-from.example", .redirect(to: "https://adv-empty-hop.example/x"))
        TitleStubProtocol.serve("adv-empty-hop.example", .page(status: 200, body: html("Secret")))
        let blank = await PageTitleFetcher.title(
            for: "https://adv-empty-from.example/",
            session: stubSession(),
            resolver: empty
        )
        #expect(blank == nil)
        #expect(TitleStubProtocol.hits("adv-empty-from.example") == 1)
        #expect(TitleStubProtocol.hits("adv-empty-hop.example") == 0)
        #expect(emptySeen.withLock { $0 } == ["adv-empty-from.example", "adv-empty-hop.example"])

        let throwing = HostResolver { host in
            if host == "adv-throw-hop.example" { throw Broken() }
            return ["203.0.113.10"]
        }
        TitleStubProtocol.serve("adv-throw-from.example", .redirect(to: "https://adv-throw-hop.example/x"))
        TitleStubProtocol.serve("adv-throw-hop.example", .page(status: 200, body: html("Secret")))
        let thrown = await PageTitleFetcher.title(
            for: "https://adv-throw-from.example/",
            session: stubSession(),
            resolver: throwing
        )
        #expect(thrown == nil)
        #expect(TitleStubProtocol.hits("adv-throw-from.example") == 1)
        #expect(TitleStubProtocol.hits("adv-throw-hop.example") == 0)
        #expect(throwing.calls(for: "adv-throw-hop.example") == 1)
    }

    @Test func lateResolverAnswerAfterTimeoutDoesNotConnect() async throws {
        let resolver = HostResolver { _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
                    continuation.resume(returning: ["203.0.113.10"])
                }
            }
        }
        TitleStubProtocol.serve("adv-late.example", .page(status: 200, body: html("Secret")))
        let started = ContinuousClock.now
        let title = await PageTitleFetcher.title(
            for: "https://adv-late.example/secret",
            session: stubSession(),
            resolver: resolver,
            resolveTimeout: .milliseconds(150)
        )
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("adv-late.example") == 0)
        #expect(ContinuousClock.now - started < .seconds(2))
        try await Task.sleep(for: .milliseconds(700))
        #expect(TitleStubProtocol.hits("adv-late.example") == 0)
        #expect(resolver.calls(for: "adv-late.example") == 1)
    }

    @Test func concurrentTitleCallsDoNotShareResolvers() async {
        let arrived = Mutex<(pub: Bool, priv: Bool)>((false, false))
        let publicSeen = Mutex<[String]>([])
        let privateSeen = Mutex<[String]>([])
        let publicResolver = HostResolver { host in
            publicSeen.withLock { $0.append(host) }
            arrived.withLock { $0.pub = true }
            for _ in 0..<40 {
                if arrived.withLock({ $0.pub && $0.priv }) { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return ["203.0.113.10"]
        }
        let privateResolver = HostResolver { host in
            privateSeen.withLock { $0.append(host) }
            arrived.withLock { $0.priv = true }
            for _ in 0..<40 {
                if arrived.withLock({ $0.pub && $0.priv }) { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return ["10.0.0.1"]
        }
        TitleStubProtocol.serve("adv-conc-ok.example", .page(status: 200, body: html("Public Title")))
        TitleStubProtocol.serve("adv-conc-bad.example", .page(status: 200, body: html("Secret")))
        async let ok = PageTitleFetcher.title(
            for: "https://adv-conc-ok.example/a",
            session: stubSession(),
            resolver: publicResolver
        )
        async let bad = PageTitleFetcher.title(
            for: "https://adv-conc-bad.example/b",
            session: stubSession(),
            resolver: privateResolver
        )
        let okTitle = await ok
        let badTitle = await bad
        #expect(arrived.withLock { $0.pub && $0.priv })
        #expect(okTitle == "Public Title")
        #expect(TitleStubProtocol.hits("adv-conc-ok.example") == 1)
        #expect(badTitle == nil)
        #expect(TitleStubProtocol.hits("adv-conc-bad.example") == 0)
        #expect(publicSeen.withLock { $0 } == ["adv-conc-ok.example"])
        #expect(privateSeen.withLock { $0 } == ["adv-conc-bad.example"])
        #expect(publicResolver.calls(for: "adv-conc-bad.example") == 0)
        #expect(privateResolver.calls(for: "adv-conc-ok.example") == 0)
    }

    @Test func concurrentRedirectsDoNotShareResolvers() async {
        let arrived = Mutex<(pub: Bool, priv: Bool)>((false, false))
        let publicSeen = Mutex<[String]>([])
        let privateSeen = Mutex<[String]>([])
        let publicResolver = HostResolver { host in
            publicSeen.withLock { $0.append(host) }
            if host == "adv-ca-to.example" {
                arrived.withLock { $0.pub = true }
                for _ in 0..<40 {
                    if arrived.withLock({ $0.pub && $0.priv }) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            return ["203.0.113.10"]
        }
        let privateResolver = HostResolver { host in
            privateSeen.withLock { $0.append(host) }
            if host == "adv-cb-to.example" {
                arrived.withLock { $0.priv = true }
                for _ in 0..<40 {
                    if arrived.withLock({ $0.pub && $0.priv }) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                return ["10.0.0.1"]
            }
            return ["203.0.113.10"]
        }
        TitleStubProtocol.serve("adv-ca-from.example", .redirect(to: "https://adv-ca-to.example/p"))
        TitleStubProtocol.serve("adv-ca-to.example", .page(status: 200, body: html("Public Title")))
        TitleStubProtocol.serve("adv-cb-from.example", .redirect(to: "https://adv-cb-to.example/p"))
        TitleStubProtocol.serve("adv-cb-to.example", .page(status: 200, body: html("Secret")))
        async let ok = PageTitleFetcher.title(
            for: "https://adv-ca-from.example/",
            session: stubSession(),
            resolver: publicResolver
        )
        async let bad = PageTitleFetcher.title(
            for: "https://adv-cb-from.example/",
            session: stubSession(),
            resolver: privateResolver
        )
        let okTitle = await ok
        let badTitle = await bad
        #expect(arrived.withLock { $0.pub && $0.priv })
        #expect(okTitle == "Public Title")
        #expect(TitleStubProtocol.hits("adv-ca-to.example") == 1)
        #expect(badTitle == nil)
        #expect(TitleStubProtocol.hits("adv-cb-from.example") == 1)
        #expect(TitleStubProtocol.hits("adv-cb-to.example") == 0)
        #expect(publicSeen.withLock { $0 } == ["adv-ca-from.example", "adv-ca-to.example"])
        #expect(privateSeen.withLock { $0 } == ["adv-cb-from.example", "adv-cb-to.example"])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingABlockedResolverDoesNotConnectWhenItLaterReturnsPublic() async throws {
        let gate = AddressGate()
        let resolver = HostResolver { _ in await gate.wait() }
        TitleStubProtocol.serve("adv-cancel-late.example", .page(status: 200, body: html("Secret")))
        let started = ContinuousClock.now
        let task = Task {
            await PageTitleFetcher.title(
                for: "https://adv-cancel-late.example/secret",
                session: stubSession(),
                resolver: resolver,
                resolveTimeout: .seconds(20)
            )
        }
        for _ in 0..<100 where !gate.isWaiting {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(gate.isWaiting)
        #expect(TitleStubProtocol.hits("adv-cancel-late.example") == 0)
        task.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(TitleStubProtocol.hits("adv-cancel-late.example") == 0)
        gate.resume(["203.0.113.10"])
        let title = await task.value
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("adv-cancel-late.example") == 0)
        try await Task.sleep(for: .milliseconds(150))
        #expect(TitleStubProtocol.hits("adv-cancel-late.example") == 0)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingDuringRedirectResolutionDoesNotConnectTheNextHop() async throws {
        let gate = AddressGate()
        let resolver = HostResolver { host in
            if host == "adv-cancel-hop.example" {
                return await gate.wait()
            }
            return ["203.0.113.10"]
        }
        TitleStubProtocol.serve("adv-cancel-from.example", .redirect(to: "https://adv-cancel-hop.example/secret"))
        TitleStubProtocol.serve("adv-cancel-hop.example", .page(status: 200, body: html("Secret")))
        let started = ContinuousClock.now
        let session = PageTitleFetcher.makeSession(protocolClasses: [TitleStubProtocol.self], resourceDeadline: 5)
        let task = Task {
            await PageTitleFetcher.title(
                for: "https://adv-cancel-from.example/start",
                session: session,
                resolver: resolver,
                resolveTimeout: .seconds(20)
            )
        }
        for _ in 0..<150 where !gate.isWaiting {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(gate.isWaiting)
        #expect(TitleStubProtocol.hits("adv-cancel-from.example") == 1)
        #expect(TitleStubProtocol.hits("adv-cancel-hop.example") == 0)
        task.cancel()
        try await Task.sleep(for: .milliseconds(150))
        gate.resume(["203.0.113.10"])
        let title = await task.value
        #expect(title == nil)
        #expect(TitleStubProtocol.hits("adv-cancel-hop.example") == 0)
        try await Task.sleep(for: .milliseconds(250))
        #expect(TitleStubProtocol.hits("adv-cancel-hop.example") == 0)
        #expect(ContinuousClock.now - started < .seconds(2))
    }
}
