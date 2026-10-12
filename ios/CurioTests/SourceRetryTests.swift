import Foundation
import Testing
@testable import Curio

/// `SourceResolver.withRetry` is a port of the Kotlin retry loop, but the iOS clients used to
/// swallow every failure into `nil`, so its catch arms never ran and a 429 / 5xx was never retried.
/// These tests drive the REAL clients through a scripted URLProtocol.
@Suite("SourceRetry", .serialized)
struct SourceRetryTests {

    // MARK: - Scripted transport

    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var transportError: URLError?
    }

    final class ScriptedProtocol: URLProtocol {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var script: [Reply] = []
        nonisolated(unsafe) private static var seen: [URL] = []

        static func install(_ replies: [Reply]) {
            lock.lock(); defer { lock.unlock() }
            script = replies
            seen = []
        }

        static var requestedURLs: [URL] {
            lock.lock(); defer { lock.unlock() }
            return seen
        }

        /// Replies are consumed in order; the last one repeats.
        private static func next(for url: URL) -> Reply {
            lock.lock(); defer { lock.unlock() }
            seen.append(url)
            if script.count > 1 { return script.removeFirst() }
            return script.first ?? Reply(status: 404)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else { return }
            let reply = Self.next(for: url)
            if let error = reply.transportError {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    static let githubBody = Data(#"{"full_name":"o/r","stargazers_count":5,"owner":{"login":"o"}}"#.utf8)
    static let ok = Reply(status: 200, body: githubBody)

    private func makeHTTP() -> HTTPClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedProtocol.self]
        let session = URLSession(configuration: config)
        return HTTPClient(primarySession: session, metadataSession: session)
    }

    private func makeResolver(ceilingMs: Int64 = 30_000, baseMs: Int64 = 1_000) -> SourceResolver {
        let http = makeHTTP()
        let base = URL(string: "https://stub.test/")!
        return SourceResolver(
            arxivClient: ArxivClient(http: http, baseUrl: "https://stub.test/arxiv"),
            githubApi: GithubApiClient(http: http, baseURL: base),
            huggingFaceApi: HuggingFaceApiClient(http: http, baseURL: base),
            crossrefClient: CrossrefClient(http: http, baseUrl: "https://stub.test/works/"),
            retryAfterCeilingMs: ceilingMs,
            retryDelayBaseMs: baseMs
        )
    }

    private func elapsedMs(_ body: () async -> Void) async -> Double {
        let start = ContinuousClock.now
        await body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    private let githubText = "see https://github.com/o/r"

    // MARK: - Retries that never happened before

    @Test("429 with Retry-After: 0 is retried and then resolves")
    func retriesAfter429() async {
        ScriptedProtocol.install([Reply(status: 429, headers: ["Retry-After": "0"]), Self.ok])
        let info = await makeResolver().resolve(text: githubText, url: nil)
        #expect(info?.sourceId == "o/r")
        #expect(ScriptedProtocol.requestedURLs.count == 2)
    }

    @Test("a 5xx is retried after a backoff and then resolves")
    func retriesAfter500() async {
        ScriptedProtocol.install([Reply(status: 500), Self.ok])
        let info = await makeResolver().resolve(text: githubText, url: nil)
        #expect(info?.sourceId == "o/r")
        #expect(ScriptedProtocol.requestedURLs.count == 2)
    }

    @Test("a 4xx client error is not retried")
    func noRetryOn404() async {
        ScriptedProtocol.install([Reply(status: 404)])
        let info = await makeResolver().resolve(text: githubText, url: nil)
        #expect(info == nil)
        #expect(ScriptedProtocol.requestedURLs.count == 1)
    }

    // MARK: - Retry-After hardening (ceiling 20 ms so hostile values are observable)

    @Test("hostile Retry-After values are clamped, never trap, and the request is still retried",
          arguments: [
            "99999999999999999999",     // overflows Int64 -> unparseable -> exponential default, clamped
            "9223372036854775807",      // Int64.max seconds * 1000 must saturate, not trap
            "-5",                       // negative -> 0
            "Wed, 21 Oct 2099 07:28:00 GMT", // HTTP-date -> exponential default, clamped
            "abc", "", " 3 ",
          ])
    func hostileRetryAfterIsClamped(header: String) async {
        ScriptedProtocol.install([Reply(status: 429, headers: ["Retry-After": header]), Self.ok])
        var info: SourceInfo?
        let ms = await elapsedMs { info = await makeResolver(ceilingMs: 20).resolve(text: githubText, url: nil) }
        #expect(info?.sourceId == "o/r", "header \(header.debugDescription)")
        #expect(ScriptedProtocol.requestedURLs.count == 2)
        #expect(ms < 3_000, "slept \(ms) ms for \(header.debugDescription)")
    }

    @Test("Retry-After delay math: saturating multiply, ceiling, floor, fallback")
    func retryAfterDelayMath() {
        func delay(_ header: String?, attempt: Int = 0, ceiling: Int64 = 30_000) -> Int64 {
            SourceResolver.retryAfterDelayMs(
                headers: header.map { ["retry-after": $0] } ?? [:], attempt: attempt, ceilingMs: ceiling
            )
        }
        #expect(delay("5") == 5_000)
        #expect(delay("30") == 30_000)
        #expect(delay("31") == 30_000)
        #expect(delay("9223372036854775807") == 30_000)
        #expect(delay("-9223372036854775808") == 0)
        #expect(delay("-1") == 0)
        #expect(delay("0") == 0)
        #expect(delay(nil, attempt: 0) == 1_000)
        #expect(delay(nil, attempt: 1) == 2_000)
        #expect(delay(nil, attempt: 2) == 4_000)
        #expect(delay(nil, attempt: 200) == 30_000)
        #expect(delay("Wed, 21 Oct 2099 07:28:00 GMT", attempt: 1) == 2_000)
        #expect(delay("7", ceiling: 100) == 100)
    }

    @Test("persistent 429 gives up after three attempts")
    func persistent429GivesUp() async {
        ScriptedProtocol.install([Reply(status: 429, headers: ["Retry-After": "0"])])
        let info = await makeResolver().resolve(text: githubText, url: nil)
        #expect(info == nil)
        #expect(ScriptedProtocol.requestedURLs.count == 3)
    }

    @Test("503 honours Retry-After like 429")
    func retriesAfter503() async {
        ScriptedProtocol.install([Reply(status: 503, headers: ["Retry-After": "0"]), Self.ok])
        let info = await makeResolver().resolve(text: githubText, url: nil)
        #expect(info?.sourceId == "o/r")
    }

    @Test("5xx backs off by retryDelayBaseMs * 2^attempt and gives up after three attempts")
    func fiveXXBackoffAndGiveUp() async {
        ScriptedProtocol.install([Reply(status: 502)])
        var info: SourceInfo?
        let ms = await elapsedMs { info = await makeResolver(baseMs: 40).resolve(text: githubText, url: nil) }
        #expect(info == nil)
        #expect(ScriptedProtocol.requestedURLs.count == 3)
        #expect(ms >= 110, "expected >= 40 + 80 ms of backoff, saw \(ms)")   // not a zero-delay hammer
    }

    @Test("5xx then 200 resolves after one backoff")
    func fiveXXThenOK() async {
        ScriptedProtocol.install([Reply(status: 500), Self.ok])
        let info = await makeResolver(baseMs: 10).resolve(text: githubText, url: nil)
        #expect(info?.sourceId == "o/r")
        #expect(ScriptedProtocol.requestedURLs.count == 2)
    }

    @Test("a transport failure backs off and retries, then resolves")
    func transportFailureThenOK() async {
        ScriptedProtocol.install([Reply(transportError: URLError(.timedOut)), Self.ok])
        let info = await makeResolver(baseMs: 10).resolve(text: githubText, url: nil)
        #expect(info?.sourceId == "o/r")
        #expect(ScriptedProtocol.requestedURLs.count == 2)
    }

    @Test("a decoding failure is retried, then gives up")
    func decodingFailureRetried() async {
        ScriptedProtocol.install([Reply(status: 200, body: Data("not json".utf8))])
        let info = await makeResolver(baseMs: 5).resolve(text: githubText, url: nil)
        #expect(info == nil)
        #expect(ScriptedProtocol.requestedURLs.count == 3)
    }

    @Test("HuggingFace: 429 is retried, 404 is a quiet nil")
    func huggingFaceRetryAndNotFound() async {
        let model = Data(#"{"id":"org/model","tags":[]}"#.utf8)
        ScriptedProtocol.install([Reply(status: 429, headers: ["Retry-After": "0"]), Reply(status: 200, body: model)])
        let info = await makeResolver().resolve(text: "https://huggingface.co/org/model", url: nil)
        #expect(info?.sourceId == "org/model")
        #expect(ScriptedProtocol.requestedURLs.count == 2)

        ScriptedProtocol.install([Reply(status: 404)])
        let none = await makeResolver().resolve(text: "https://huggingface.co/org/model", url: nil)
        #expect(none == nil)
        #expect(ScriptedProtocol.requestedURLs.count == 1)
    }

    // MARK: - arXiv ids through the whole resolver (D17)

    private static let atom = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom"><entry>
      <id>http://arxiv.org/abs/2401.00001v1</id><title>A Paper</title><summary>S</summary>
      <published>2024-01-01T00:00:00Z</published><author><name>X Y</name></author>
    </entry></feed>
    """.utf8)

    @Test("an arXiv link queries the bare id, never 'id.'",
          arguments: [
            ("see https://arxiv.org/pdf/2401.00001.pdf", "2401.00001"),
            ("see https://arxiv.org/abs/2401.00001.", "2401.00001"),
            ("https://arxiv.org/abs/2401.00001v3", "2401.00001"),
            ("https://arxiv.org/pdf/2401.00001v2.pdf", "2401.00001"),
            ("https://arxiv.org/abs/2401.00001", "2401.00001"),
          ])
    func arxivIdQueriedCleanly(text: String, expectedId: String) async {
        ScriptedProtocol.install([Reply(status: 200, body: Self.atom)])
        let info = await makeResolver().resolve(text: text, url: nil)
        #expect(info?.sourceType == .ARXIV)
        let query = ScriptedProtocol.requestedURLs.first?.absoluteString ?? ""
        #expect(query.contains("id_list=\(expectedId)&"), "queried \(query)")
    }

    @Test("cancelling during a Retry-After backoff returns promptly and stops retrying")
    func cancellationDuringBackoff() async {
        // Default 30 s ceiling and a 30 s Retry-After: only cancellation can end this quickly.
        ScriptedProtocol.install([Reply(status: 429, headers: ["Retry-After": "30"]), Self.ok])
        let resolver = makeResolver()
        let start = ContinuousClock.now
        let task = Task { await resolver.resolve(text: githubText, url: nil) }
        while ScriptedProtocol.requestedURLs.isEmpty && start.duration(to: .now) < .seconds(5) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let info = await task.value
        #expect(info == nil)
        #expect(start.duration(to: .now) < .seconds(5), "cancel did not interrupt the backoff")
        #expect(ScriptedProtocol.requestedURLs.count == 1, "retried after cancellation")
    }

}
