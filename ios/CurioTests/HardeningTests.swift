import Foundation
import SwiftData
import os
import Testing
@testable import Curio

/// Hardening tests for the fixes surfaced by the cross-platform audit:
/// - `withTimeout` must not report a cancelled caller as a "timeout" (the sleep child swallows
///   its own cancellation, so the `.timeout` branch needs an explicit re-check).
/// - `LinkSweeper` deletes only on a dead link confirmed by BOTH HEAD and GET — some servers
///   answer 404 to HEAD while serving GET fine, and deletion is irreversible.
@Suite("Hardening", .serialized)
struct HardeningTests {

    // MARK: - withTimeout

    @Test("Operation finishing inside budget returns its value")
    func valueWins() async throws {
        let value = try await withTimeout(5_000) { () -> Int in
            try? await Task.sleep(for: .milliseconds(10))
            return 42
        }
        #expect(value == 42)
    }

    @Test("Operation outliving the budget yields nil")
    func timeoutYieldsNil() async throws {
        let value = try await withTimeout(50) { () -> Int in
            try await Task.sleep(for: .seconds(5))
            return 42
        }
        #expect(value == nil)
    }

    @Test("Cancelling the caller surfaces CancellationError, never a fake timeout")
    func cancellationNotMasked() async {
        // Both group children wake on the same cancel tick, so which one `next()` sees first is
        // nondeterministic — repeat and require that NO iteration reports "cancelled" as nil.
        for _ in 0..<10 {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                let inner = Task.detached {
                    do {
                        let v = try await withTimeout(60_000) { () -> Int in
                            try await Task.sleep(for: .seconds(60))
                            return 1
                        }
                        cont.resume(returning: v == nil ? "masked-as-timeout" : "value")
                    } catch is CancellationError {
                        cont.resume(returning: "cancelled")
                    } catch {
                        cont.resume(returning: "error:\(error)")
                    }
                }
                Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    inner.cancel()
                }
            }
            #expect(outcome != "masked-as-timeout", "cancellation was reported as timeout")
        }
    }

    // MARK: - LinkSweeper

    private let uid = "u1"

    private func makeStore() throws -> BookmarkStore {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return BookmarkStore(modelContainer: container)
    }

    private func bookmark(_ id: String, url: String?) -> Bookmark {
        Bookmark(id: id, text: "text \(id)", createdAt: 1_700_000_000_000, userId: uid, url: url)
    }

    @Test("HEAD says 404 but GET serves content — bookmark kept")
    func headFalsePositiveKeepsBookmark() async throws {
        let store = try makeStore()
        await store.insertBookmarks([bookmark("keep1", url: "https://example.com/head-liar")])
        StubURLProtocol.handler = { request in
            request.httpMethod == "HEAD" ? .status(404) : .status(200)
        }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, cloudMirror: mirror, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "keep1" }, "HEAD-only verdict must not delete")
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Confirmed dead link (404 on HEAD and GET) deletes and mirrors")
    func confirmedDeadLinkDeletes() async throws {
        let store = try makeStore()
        await store.insertBookmarks([bookmark("dead1", url: "https://example.com/gone")])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, cloudMirror: mirror, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(!all.contains { $0.id == "dead1" })
        #expect(mirror.deleted == ["dead1"])
    }

    @Test("Dead-link delete evicts the bookmark's vector from the shared VectorIndex")
    func deadLinkDeleteEvictsVectorIndex() async throws {
        let store = try makeStore()
        await store.insertBookmarks([
            bookmark("dead1", url: "https://example.com/gone"),
            bookmark("live1", url: nil),
        ])
        await store.updateEmbeddings(updates: [
            ("dead1", VectorSearch.floatArrayToData([1, 0])),
            ("live1", VectorSearch.floatArrayToData([0.8, 0.6])),
        ])
        let index = VectorIndex(store: store, observeMemoryPressure: false)
        // Hydrate the index before the sweep, as a prior semantic search would.
        let before = try await index.topK(userId: uid, query: [1, 0], minSimilarity: 0)
        #expect(Set(before) == ["dead1", "live1"])

        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let sweeper = LinkSweeper(
            store: store,
            cloudMirror: MirrorSpy(),
            vectorIndex: index,
            session: Self.stubbedSession(),
            hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        let after = try await index.topK(userId: uid, query: [1, 0], minSimilarity: 0)
        #expect(after == ["live1"], "deleted bookmark's vector must not stay in the in-memory index")
        let remaining = await index.loadedCount(userId: uid)
        #expect(remaining == 1)
    }

    @Test("Transport failure keeps the bookmark")
    func transportFailureKeepsBookmark() async throws {
        let store = try makeStore()
        await store.insertBookmarks([bookmark("offline1", url: "https://example.com/offline")])
        StubURLProtocol.handler = { _ in .fail(URLError(.notConnectedToInternet)) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, cloudMirror: mirror, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "offline1" }, "transient errors are not deletions")
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Healthy link and URL-less rows are untouched")
    func healthyAndUrllessRowsUntouched() async throws {
        let store = try makeStore()
        await store.insertBookmarks([
            bookmark("ok1", url: "https://example.com/fine"),
            bookmark("nourl", url: nil),
        ])
        StubURLProtocol.handler = { _ in .status(200) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, cloudMirror: mirror, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.count == 2)
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Public vs private IP classification blocks loopback, RFC 1918, link-local, CGNAT, and ULA")
    func ipClassificationBlocksNonPublicRanges() {
        let blocked = [
            "127.0.0.1", "127.255.255.254",
            "10.0.0.1", "10.255.255.255",
            "172.16.0.1", "172.31.255.254",
            "192.168.1.1", "192.168.0.1",
            "169.254.169.254", "169.254.0.1",
            "100.64.0.1", "100.127.255.254",
            "0.0.0.0", "224.0.0.1", "255.255.255.255",
            "::1", "::", "fc00::1", "fd12:3456::1",
            "fe80::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1",
        ]
        for ip in blocked {
            #expect(!LinkSweeper.isPublicIPAddress(ip), "Expected \(ip) to be blocked")
        }

        let allowed = [
            "93.184.216.34", "8.8.8.8", "1.1.1.1",
            "100.63.255.255", "100.128.0.1",
            "172.15.255.255", "172.32.0.1",
            "2606:2800:220:1:248:1893:25c8:1946",
        ]
        for ip in allowed {
            #expect(LinkSweeper.isPublicIPAddress(ip), "Expected \(ip) to be allowed")
        }
    }

    @Test("Loopback, private IP, non-HTTP scheme, and private-DNS URLs are blocked without requests")
    func privateAndNonHttpUrlsBlockedWithoutNetworkHits() async throws {
        let store = try makeStore()
        await store.insertBookmarks([
            bookmark("loopback4", url: "http://127.0.0.1:8080/marker-direct"),
            bookmark("localhost", url: "http://localhost:8080/marker-localhost"),
            bookmark("loopback6", url: "http://[::1]:8080/marker-ipv6"),
            bookmark("rfc1918_10", url: "http://10.0.0.1/internal"),
            bookmark("rfc1918_192", url: "http://192.168.1.1/admin"),
            bookmark("imds", url: "http://169.254.169.254/latest/meta-data/"),
            bookmark("file_scheme", url: "file:///etc/passwd"),
            bookmark("ftp_scheme", url: "ftp://example.com/archive.tar.gz"),
            bookmark("dns_private", url: "https://intranet.example/secret"),
        ])

        let hits = OSAllocatedUnfairLock(initialState: [String]())
        StubURLProtocol.handler = { request in
            hits.withLock { $0.append(request.url?.absoluteString ?? "") }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(
            store: store,
            cloudMirror: mirror,
            session: Self.stubbedSession(),
            hostResolver: { host in
                host == "intranet.example" ? ["10.0.0.5"] : ["93.184.216.34"]
            }
        )
        await sweeper.runOneCycle()

        #expect(hits.withLock { $0 }.isEmpty, "No HTTP requests should be sent to blocked URLs")
        let all = await store.getAllBookmarksDirect()
        #expect(all.count == 9, "Blocked URLs must be preserved, never deleted")
        #expect(mirror.deleted.isEmpty)
    }

    @Test("302 redirect to loopback target is blocked and bookmark is preserved")
    func redirectToLoopbackIsBlocked() async throws {
        let store = try makeStore()
        await store.insertBookmarks([
            bookmark("redir1", url: "https://public.example/start-redirect"),
        ])

        let hits = OSAllocatedUnfairLock(initialState: [String]())
        StubURLProtocol.handler = { request in
            let urlStr = request.url?.absoluteString ?? ""
            hits.withLock { $0.append(urlStr) }
            if urlStr.contains("/start-redirect"),
               let target = URL(string: "http://127.0.0.1:8080/marker-redirect") {
                return .redirect(302, target)
            }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(
            store: store,
            cloudMirror: mirror,
            session: Self.stubbedSession(),
            hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        let recordedHits = hits.withLock { $0 }
        #expect(recordedHits == ["https://public.example/start-redirect"])
        #expect(!recordedHits.contains { $0.contains("127.0.0.1") || $0.contains("marker-redirect") })
        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "redir1" })
        #expect(mirror.deleted.isEmpty)
    }

    private static func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }
}

// MARK: - Test doubles

/// URLProtocol stub mapping each request to a canned reply. Handler state is lock-guarded for
/// Swift 6 strict concurrency; requests arrive on URLSession's internal queues.
final class StubURLProtocol: URLProtocol {

    enum Reply {
        case status(Int)
        case redirect(Int, URL)
        case fail(URLError) // transport failure
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: (@Sendable (URLRequest) -> Reply)?

    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> Reply)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); defer { lock.unlock() }; _handler = newValue }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let reply = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch reply {
        case .fail(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .status(let code):
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: code, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "0"]
            )
            client?.urlProtocol(self, didReceive: response!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let code, let location):
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: code, httpVersion: "HTTP/1.1",
                headerFields: ["Location": location.absoluteString, "Content-Length": "0"]
            )
            var nextRequest = URLRequest(url: location)
            nextRequest.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: response!)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Records cloud deletions without touching Firestore. OSAllocatedUnfairLock's `withLock` is
/// the async-context-safe primitive Swift 6 complete checking requires here.
final class MirrorSpy: LinkSweeper.CloudMirror, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())

    var deleted: [String] {
        state.withLock { $0 }
    }

    func deleteBookmarks(ids: [String]) async {
        state.withLock { $0 += ids }
    }
}
