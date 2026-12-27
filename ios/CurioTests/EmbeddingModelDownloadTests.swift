import Foundation
import Synchronization
import Testing
@testable import Curio

/// Serves canned responses so a model download is exercised without the network.
/// Routes are keyed by host so tests do not share a response.
final class ModelDownloadStubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Route: Sendable {
        case bytes(Data, advertiseLength: Bool)
        case redirect(String)
        /// Advertises `Content-Length` and delivers a one-byte body. The download must reject the
        /// advertisement before that byte is stored.
        case lengthThenByte(Int64)
        /// Advertises `advertised` and then delivers `body`, which may be longer.
        case lyingLength(advertised: Int64, body: Data)
        /// Delivers `body` and then waits until the task is cancelled.
        case bytesThenHang(Data)
    }

    private struct State {
        var routes: [String: Route] = [:]
        var hits: [String: Int] = [:]
    }

    private static let state = Mutex(State())
    /// Set once a `bytesThenHang` load has published its bytes and is waiting.
    private let hangOpen = Mutex(false)

    static func reset() {
        state.withLock { $0 = State() }
    }

    static func serve(_ host: String, _ route: Route) {
        state.withLock { $0.routes[host] = route }
    }

    static func hits(_ host: String) -> Int {
        state.withLock { $0.hits[host] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let route = Self.state.withLock { state -> Route? in
            state.hits[host, default: 0] += 1
            return state.routes[host]
        }
        switch route {
        case let .bytes(body, advertiseLength):
            var headers = ["Content-Type": "application/octet-stream"]
            if advertiseLength { headers["Content-Length"] = String(body.count) }
            guard let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target):
            guard let location = URL(string: target),
                  let response = HTTPURLResponse(
                    url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target]
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: location), redirectResponse: response)
        case let .lengthThenByte(length):
            guard let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(length)]
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data([0x01]))
            client?.urlProtocolDidFinishLoading(self)
        case let .lyingLength(advertised, body):
            guard let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": String(advertised),
                ]
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case let .bytesThenHang(body):
            guard let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/octet-stream"]
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            hangOpen.withLock { $0 = true }
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        }
    }

    override func stopLoading() {
        let fail = hangOpen.withLock { open -> Bool in
            if !open { return false }
            open = false
            return true
        }
        if fail {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
        }
    }
}

private struct DownloadWaitTimeout: Error {}

@Suite("Embedding model download cap", .serialized)
struct EmbeddingModelDownloadTests {

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDownloadStubURLProtocol.self]
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }

    private func scratch() throws -> (dir: URL, dest: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-download-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("model.bin"))
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func stream(_ data: Data) -> AsyncStream<UInt8> {
        AsyncStream { continuation in
            for byte in data { continuation.yield(byte) }
            continuation.finish()
        }
    }

    private func ignoreProgress(_ fraction: Double) async {}

    /// One URLSession task, or a timeout if it never finishes. A timeout is not a cancellation.
    private func firstResult<T: Sendable>(
        _ operation: Task<T, Error>,
        within: Duration
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation.value }
            group.addTask {
                try await Task.sleep(for: within)
                throw DownloadWaitTimeout()
            }
            defer {
                group.cancelAll()
                operation.cancel()
            }
            guard let value = try await group.next() else { throw DownloadWaitTimeout() }
            return value
        }
    }

    private func fetch(
        _ urlString: String,
        dest: URL,
        session: URLSession,
        maxBytes: Int64 = EmbeddingModelManager.MAX_MODEL_BYTES
    ) async throws {
        try await EmbeddingModelManager.fetch(
            urlString: urlString,
            dest: dest,
            authToken: nil,
            session: session,
            maxBytes: maxBytes,
            onProgress: { _ in }
        )
    }

    @Test func capConstantIsTwiceTheDocumentedDownload() {
        #expect(EmbeddingModelManager.MAX_MODEL_BYTES == 384 * 1024 * 1024)
    }

    @Test func sessionTimeoutsStayAtTheExistingBounds() {
        let session = EmbeddingModelManager.makeDownloadSession()
        defer { session.finishTasksAndInvalidate() }
        #expect(session.configuration.timeoutIntervalForRequest == 30)
        #expect(session.configuration.timeoutIntervalForResource == 600)
    }

    @Test func hostDecisionAllowsHuggingFaceHTTPSOnly() {
        let cases: [(String, Bool)] = [
            ("https://cdn-lfs.huggingface.co/repos/ab/model.bin", true),
            ("https://huggingface.co/litert-community/embeddinggemma-300m/resolve/main/model", true),
            ("HTTPS://HuggingFace.CO/x", true),
            ("https://CDN-LFS.HUGGINGFACE.CO/x", true),
            ("https://a.b.huggingface.co/x", true),
            ("https://huggingface.co.:443/x", true),
            ("https://huggingface.co.evil.com/model", false),
            ("https://evilhuggingface.co/model", false),
            ("http://huggingface.co/litert-community/model", false),
            ("http://cdn-lfs.huggingface.co/model", false),
            ("https://evil.example/model", false),
            ("https://8.8.8.8/model", false),
            ("https://huggingface.co.evil.com.huggingface.co.not/x", false),
            ("https://huggingface.co@evil.example/model", false),
            ("ftp://huggingface.co/model", false),
        ]
        for (raw, allowed) in cases {
            #expect(URL(string: raw).map(EmbeddingModelManager.allowsModelDownloadURL) == allowed, "\(raw)")
        }
    }

    @Test func aBodyOverTheCapDeletesThePartialAndLeavesNoModelFile() async throws {
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let part = dest.appendingPathExtension("part")
        try Data("original-model".utf8).write(to: dest)
        try Data("stale-partial".utf8).write(to: part)

        let cap: Int64 = 65_536
        let body = Data(repeating: 0xAB, count: Int(cap) + 1)
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(body), to: dest, maxBytes: cap, contentLength: -1, onProgress: ignoreProgress
            )
        }
        #expect(!exists(part))
        #expect(try Data(contentsOf: dest) == Data("original-model".utf8))
    }

    @Test func aBodyExactlyAtTheCapIsKeptAndOneByteOverIsNot() async throws {
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data("tiny".utf8)
        try await EmbeddingModelManager.writeCappedDownload(
            stream(payload), to: dest, maxBytes: Int64(payload.count), contentLength: -1, onProgress: ignoreProgress
        )
        #expect(try Data(contentsOf: dest) == payload)
        #expect(!exists(dest.appendingPathExtension("part")))

        let overflow = Data("tiny!".utf8)
        try Data("keep".utf8).write(to: dest)
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(overflow),
                to: dest,
                maxBytes: Int64(overflow.count - 1),
                contentLength: -1,
                onProgress: ignoreProgress
            )
        }
        #expect(try Data(contentsOf: dest) == Data("keep".utf8))
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func aBodyUnderTheCapProducesTheDestinationFile() async throws {
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = Data("small-fixture-not-the-real-model".utf8)
        try await EmbeddingModelManager.writeCappedDownload(
            stream(fixture),
            to: dest,
            maxBytes: EmbeddingModelManager.MAX_MODEL_BYTES,
            contentLength: Int64(fixture.count),
            onProgress: ignoreProgress
        )
        #expect(try Data(contentsOf: dest) == fixture)
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func cancellationMidStreamDeletesThePartial() async throws {
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let part = dest.appendingPathExtension("part")
        let (stream, continuation) = AsyncStream<UInt8>.makeStream()
        let task = Task {
            try await EmbeddingModelManager.writeCappedDownload(
                stream, to: dest, maxBytes: 1_000_000, contentLength: -1, onProgress: ignoreProgress
            )
        }
        continuation.yield(0x61)
        #expect(await waitUntil { exists(part) })
        task.cancel()
        continuation.finish()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(!exists(part))
        #expect(!exists(dest))
    }

    @Test func aRedirectToAnUnrelatedHostIsRefusedAndLeavesNoModelFile() async throws {
        ModelDownloadStubURLProtocol.reset()
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("original".utf8).write(to: dest)
        ModelDownloadStubURLProtocol.serve(
            "redir.huggingface.co", .redirect("https://evil.example/model")
        )
        ModelDownloadStubURLProtocol.serve(
            "evil.example", .bytes(Data("pwned".utf8), advertiseLength: true)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.fetch(
                urlString: "https://redir.huggingface.co/model",
                dest: dest,
                authToken: nil,
                session: session
            ) { _ in }
        }
        // The stub never finishes a declined redirect, so the session's 3s timeout ends it. This only
        // catches a hang; the bound leaves room for a slow simulator.
        #expect(ContinuousClock.now - started < .seconds(15))
        #expect(ModelDownloadStubURLProtocol.hits("evil.example") == 0)
        #expect(ModelDownloadStubURLProtocol.hits("redir.huggingface.co") == 1)
        #expect(try Data(contentsOf: dest) == Data("original".utf8))
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func aRedirectToTheHuggingFaceLfsHostIsAllowed() async throws {
        ModelDownloadStubURLProtocol.reset()
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = Data("lfs-fixture".utf8)
        ModelDownloadStubURLProtocol.serve(
            "start.huggingface.co",
            .redirect("https://cdn-lfs.huggingface.co/repos/ab/model.bin")
        )
        ModelDownloadStubURLProtocol.serve(
            "cdn-lfs.huggingface.co", .bytes(fixture, advertiseLength: true)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        try await EmbeddingModelManager.fetch(
            urlString: "https://start.huggingface.co/model",
            dest: dest,
            authToken: nil,
            session: session
        ) { _ in }
        #expect(ModelDownloadStubURLProtocol.hits("cdn-lfs.huggingface.co") == 1)
        #expect(try Data(contentsOf: dest) == fixture)
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func lookalikeAndPlainHTTPHuggingFaceURLsAreRefused() async throws {
        ModelDownloadStubURLProtocol.reset()
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        ModelDownloadStubURLProtocol.serve(
            "huggingface.co.evil.com", .bytes(Data("nope".utf8), advertiseLength: true)
        )
        ModelDownloadStubURLProtocol.serve(
            "huggingface.co", .bytes(Data("nope".utf8), advertiseLength: true)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.fetch(
                urlString: "https://huggingface.co.evil.com/model",
                dest: dest,
                authToken: nil,
                session: session
            ) { _ in }
        }
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.fetch(
                urlString: "http://huggingface.co/litert-community/model",
                dest: dest,
                authToken: nil,
                session: session
            ) { _ in }
        }
        #expect(ModelDownloadStubURLProtocol.hits("huggingface.co.evil.com") == 0)
        #expect(ModelDownloadStubURLProtocol.hits("huggingface.co") == 0)
        #expect(!exists(dest))
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func aKnownContentLengthOverTheCapFailsBeforeTheBodyIsRead() async throws {
        ModelDownloadStubURLProtocol.reset()
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("original".utf8).write(to: dest)
        let advertised = EmbeddingModelManager.MAX_MODEL_BYTES + 1
        ModelDownloadStubURLProtocol.serve("len.huggingface.co", .lengthThenByte(advertised))
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.fetch(
                urlString: "https://len.huggingface.co/model",
                dest: dest,
                authToken: nil,
                session: session
            ) { _ in }
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(try Data(contentsOf: dest) == Data("original".utf8))
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func aFetchedBodyUnderTheCapProducesTheDestinationFile() async throws {
        ModelDownloadStubURLProtocol.reset()
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = Data("fetched-small-fixture".utf8)
        ModelDownloadStubURLProtocol.serve(
            "ok.huggingface.co", .bytes(fixture, advertiseLength: false)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        try await EmbeddingModelManager.fetch(
            urlString: "https://ok.huggingface.co/model",
            dest: dest,
            authToken: nil,
            session: session,
            maxBytes: 1024
        ) { _ in }
        #expect(try Data(contentsOf: dest) == fixture)
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func aFetchedBodyOverTheCapDeletesThePartial() async throws {
        ModelDownloadStubURLProtocol.reset()
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("original".utf8).write(to: dest)
        ModelDownloadStubURLProtocol.serve(
            "over.huggingface.co",
            .bytes(Data(repeating: 1, count: 80), advertiseLength: false)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.fetch(
                urlString: "https://over.huggingface.co/model",
                dest: dest,
                authToken: nil,
                session: session,
                maxBytes: 16
            ) { _ in }
        }
        #expect(try Data(contentsOf: dest) == Data("original".utf8))
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    private final class BodyReadFlag: @unchecked Sendable {
        private let state = Mutex(false)
        func mark() { state.withLock { $0 = true } }
        func wasRead() -> Bool { state.withLock { $0 } }
    }

    /// Marks `flag` only from `next()`, unlike `AsyncStream`'s builder, which runs at init.
    private struct OnePull: AsyncSequence, AsyncIteratorProtocol, Sendable {
        final class Gate: @unchecked Sendable {
            let flag: BodyReadFlag
            var pulled = false
            init(_ flag: BodyReadFlag) { self.flag = flag }
        }

        let gate: Gate
        func makeAsyncIterator() -> OnePull { self }
        mutating func next() async -> UInt8? {
            gate.flag.mark()
            if gate.pulled { return nil }
            gate.pulled = true
            return nil
        }
    }

    private func unreadBody(_ flag: BodyReadFlag) -> OnePull {
        OnePull(gate: OnePull.Gate(flag))
    }

    private func assertKeepsOriginal(dest: URL, original: Data) throws {
        let part = dest.appendingPathExtension("part")
        #expect(exists(part) == false)
        let got = try Data(contentsOf: dest)
        #expect(got == original)
    }

    @Test func bodyOfMaxBytesIsKeptAndOnePastDoesNotReplaceDest() async throws {
        let cap: Int64 = 48
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exact = Data(repeating: 0x5A, count: Int(cap))
        try await EmbeddingModelManager.writeCappedDownload(
            stream(exact), to: dest, maxBytes: cap, contentLength: -1, onProgress: ignoreProgress
        )
        #expect(try Data(contentsOf: dest) == exact)
        #expect(!exists(dest.appendingPathExtension("part")))

        try original.write(to: dest)
        let over = Data(repeating: 0x5A, count: Int(cap) + 1)
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(over), to: dest, maxBytes: cap, contentLength: -1, onProgress: ignoreProgress
            )
        }
        try assertKeepsOriginal(dest: dest, original: original)

        ModelDownloadStubURLProtocol.reset()
        let fetched = Data(repeating: 0x11, count: Int(cap))
        ModelDownloadStubURLProtocol.serve(
            "exact-cap.huggingface.co", .bytes(fetched, advertiseLength: false)
        )
        ModelDownloadStubURLProtocol.serve(
            "over-cap.huggingface.co", .bytes(over, advertiseLength: false)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (dir2, dest2) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir2) }
        try await fetch("https://exact-cap.huggingface.co/model", dest: dest2, session: session, maxBytes: cap)
        #expect(try Data(contentsOf: dest2) == fetched)
        #expect(!exists(dest2.appendingPathExtension("part")))

        try original.write(to: dest2)
        await #expect(throws: (any Error).self) {
            try await fetch("https://over-cap.huggingface.co/model", dest: dest2, session: session, maxBytes: cap)
        }
        try assertKeepsOriginal(dest: dest2, original: original)
    }

    @Test func lyingContentLengthOfTenDoesNotKeepAnOverCapBody() async throws {
        let cap: Int64 = 32
        let original = Data("original-model".utf8)
        let body = Data(repeating: 0xAB, count: Int(cap) + 1)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        try Data("stale-partial".utf8).write(to: dest.appendingPathExtension("part"))
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(body), to: dest, maxBytes: cap, contentLength: 10, onProgress: ignoreProgress
            )
        }
        try assertKeepsOriginal(dest: dest, original: original)

        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "lie.huggingface.co", .lyingLength(advertised: 10, body: body)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (dir2, dest2) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir2) }
        try original.write(to: dest2)
        try Data("stale-partial".utf8).write(to: dest2.appendingPathExtension("part"))
        await #expect(throws: (any Error).self) {
            try await fetch("https://lie.huggingface.co/model", dest: dest2, session: session, maxBytes: cap)
        }
        try assertKeepsOriginal(dest: dest2, original: original)
    }

    @Test func contentLengthAboveMaxModelBytesDoesNotReadTheBody() async throws {
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        let flag = BodyReadFlag()
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                unreadBody(flag),
                to: dest,
                maxBytes: EmbeddingModelManager.MAX_MODEL_BYTES,
                contentLength: EmbeddingModelManager.MAX_MODEL_BYTES + 1,
                onProgress: ignoreProgress
            )
        }
        #expect(flag.wasRead() == false)
        try assertKeepsOriginal(dest: dest, original: original)

        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "maxlen.huggingface.co",
            .lengthThenByte(EmbeddingModelManager.MAX_MODEL_BYTES + 1)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            try await fetch("https://maxlen.huggingface.co/model", dest: dest, session: session)
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        try assertKeepsOriginal(dest: dest, original: original)
    }

    @Test func refusedRedirectTargetsAreNotRequestedAndDoNotReplaceDest() async throws {
        let original = Data("original-model".utf8)
        let refused: [(source: String, target: String, host: String)] = [
            ("r-evil.huggingface.co", "https://evil.example", "evil.example"),
            ("r-ip.huggingface.co", "https://127.0.0.1/", "127.0.0.1"),
            ("r-http.huggingface.co", "http://cdn-lfs.huggingface.co/", "cdn-lfs.huggingface.co"),
            ("r-look.huggingface.co", "https://huggingface.co.evil.com/", "huggingface.co.evil.com"),
            ("r-glue.huggingface.co", "https://evilhuggingface.co/", "evilhuggingface.co"),
            ("r-nest.huggingface.co", "https://cdn-lfs.huggingface.co.evil.com/", "cdn-lfs.huggingface.co.evil.com"),
            ("r-user.huggingface.co", "https://huggingface.co@evil.example/model", "evil.example"),
        ]
        ModelDownloadStubURLProtocol.reset()
        for row in refused {
            ModelDownloadStubURLProtocol.serve(row.source, .redirect(row.target))
            ModelDownloadStubURLProtocol.serve(row.host, .bytes(Data("pwned".utf8), advertiseLength: true))
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for row in refused {
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            try original.write(to: dest)
            let before = ModelDownloadStubURLProtocol.hits(row.host)
            await #expect(throws: (any Error).self) {
                try await fetch("https://\(row.source)/start", dest: dest, session: session)
            }
            #expect(ModelDownloadStubURLProtocol.hits(row.host) == before, "\(row.target)")
            try assertKeepsOriginal(dest: dest, original: original)
        }
    }

    @Test func allowedHuggingFaceRedirectsAreFetched() async throws {
        let fixture = Data("lfs-ok".utf8)
        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "cdn-lfs.huggingface.co", .bytes(fixture, advertiseLength: true)
        )
        ModelDownloadStubURLProtocol.serve(
            "cdn-lfs.huggingface.co.", .bytes(fixture, advertiseLength: true)
        )
        let dotted = try #require(URL(string: "https://cdn-lfs.huggingface.co./"))
        let dottedHost = try #require(dotted.host)
        if dottedHost.hasSuffix(".") {
            #expect(EmbeddingModelManager.allowsModelDownloadURL(dotted))
        } else {
            #expect(EmbeddingModelManager.allowsModelDownloadURL(dotted))
        }
        #expect(EmbeddingModelManager.allowsModelDownloadURL(
            try #require(URL(string: "https://CDN-LFS.HUGGINGFACE.CO/"))
        ))
        #expect(EmbeddingModelManager.allowsModelDownloadURL(
            try #require(URL(string: "https://user:pass@cdn-lfs.huggingface.co/x"))
        ))
        let hops: [(source: String, target: String, host: String)] = [
            ("a-cdn.huggingface.co", "https://cdn-lfs.huggingface.co/", "cdn-lfs.huggingface.co"),
            ("a-case.huggingface.co", "https://CDN-LFS.HUGGINGFACE.CO/", "cdn-lfs.huggingface.co"),
            ("a-dot.huggingface.co", "https://cdn-lfs.huggingface.co./file", "cdn-lfs.huggingface.co."),
            ("a-auth.huggingface.co", "https://user:pass@cdn-lfs.huggingface.co/x", "cdn-lfs.huggingface.co"),
        ]
        for hop in hops {
            ModelDownloadStubURLProtocol.serve(hop.source, .redirect(hop.target))
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for hop in hops {
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            let beforeDotted = ModelDownloadStubURLProtocol.hits("cdn-lfs.huggingface.co.")
            let beforePlain = ModelDownloadStubURLProtocol.hits("cdn-lfs.huggingface.co")
            try await fetch("https://\(hop.source)/start", dest: dest, session: session)
            let gained = (ModelDownloadStubURLProtocol.hits("cdn-lfs.huggingface.co.") - beforeDotted)
                + (ModelDownloadStubURLProtocol.hits("cdn-lfs.huggingface.co") - beforePlain)
            #expect(gained == 1, "\(hop.target)")
            #expect(try Data(contentsOf: dest) == fixture, "\(hop.target)")
            #expect(!exists(dest.appendingPathExtension("part")))
        }
    }

    @Test func hostileNamesAreNotTreatedAsHuggingFace() async throws {
        let homograph = "https://hugg\u{0456}ngface.co/model"
        let longHost = "https://" + String(repeating: "b", count: 300) + "/x"
        let rawNUL = "https://hug\u{0000}gingface.co/x"
        #expect(URL(string: rawNUL).map(EmbeddingModelManager.allowsModelDownloadURL) != true)
        let samples = [
            homograph,
            "https://evil.example%00.huggingface.co/x",
            "https://huggingface.co%00/x",
            "https://127.0.0.1%00.huggingface.co/x",
            "https://./",
            "https://[::1]/",
            "https://[2001:db8::1]/",
            "https://[::ffff:127.0.0.1]/",
            "https://[::1.huggingface.co]/",
            longHost,
        ]
        for raw in samples {
            let url = try #require(URL(string: raw))
            #expect(EmbeddingModelManager.allowsModelDownloadURL(url) == false, "\(raw)")
        }
        let parsedLong = try #require(URL(string: longHost))
        #expect(parsedLong.host?.count == 300)

        let original = Data("original-model".utf8)
        ModelDownloadStubURLProtocol.reset()
        for (index, raw) in samples.enumerated() {
            let source = "h\(index).huggingface.co"
            ModelDownloadStubURLProtocol.serve(source, .redirect(raw))
            if let host = URL(string: raw)?.host?.lowercased() {
                ModelDownloadStubURLProtocol.serve(host, .bytes(Data("pwned".utf8), advertiseLength: true))
            }
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for (index, raw) in samples.enumerated() {
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            try original.write(to: dest)
            let host = URL(string: raw)?.host?.lowercased()
            let before = host.map { ModelDownloadStubURLProtocol.hits($0) } ?? 0
            await #expect(throws: (any Error).self) {
                try await fetch("https://h\(index).huggingface.co/start", dest: dest, session: session)
            }
            if let host {
                #expect(ModelDownloadStubURLProtocol.hits(host) == before, "\(raw)")
            }
            try assertKeepsOriginal(dest: dest, original: original)
        }
    }

    @Test func cancellationMidBodyKeepsExistingDestination() async throws {
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        let part = dest.appendingPathExtension("part")
        let (body, continuation) = AsyncStream<UInt8>.makeStream()
        let task = Task {
            try await EmbeddingModelManager.writeCappedDownload(
                body, to: dest, maxBytes: 1_000_000, contentLength: -1, onProgress: ignoreProgress
            )
        }
        continuation.yield(0x61)
        #expect(await waitUntil { exists(part) })
        task.cancel()
        continuation.finish()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(!exists(part))
        #expect(try Data(contentsOf: dest) == original)
    }

    @Test func fetchCancellationMidBodyDropsThePartialAndKeepsDest() async throws {
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        let part = dest.appendingPathExtension("part")
        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "hang.huggingface.co", .bytesThenHang(Data([0x11, 0x22, 0x33]))
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let task = Task {
            try await fetch(
                "https://hang.huggingface.co/model",
                dest: dest,
                session: session,
                maxBytes: 1_000_000
            )
        }
        let appeared = await waitUntil { exists(part) }
        task.cancel()
        do {
            _ = try await firstResult(task, within: .seconds(4))
            Issue.record("cancelled fetch returned without throwing")
        } catch is CancellationError {
        } catch is DownloadWaitTimeout {
            Issue.record("cancelled fetch did not finish")
        } catch {
            Issue.record("cancelled fetch threw \(error)")
        }
        #expect(appeared)
        #expect(!exists(part))
        #expect(try Data(contentsOf: dest) == original)
    }

    @Test func emptyBodyLeavesNoFileAndDoesNotReplaceDestination() async throws {
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        try Data("stale-partial".utf8).write(to: dest.appendingPathExtension("part"))
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(Data()), to: dest, maxBytes: 64, contentLength: -1, onProgress: ignoreProgress
            )
        }
        try assertKeepsOriginal(dest: dest, original: original)

        let (dir2, dest2) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir2) }
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(Data()), to: dest2, maxBytes: 64, contentLength: 0, onProgress: ignoreProgress
            )
        }
        #expect(!exists(dest2))
        #expect(!exists(dest2.appendingPathExtension("part")))

        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "empty.huggingface.co", .bytes(Data(), advertiseLength: true)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (dir3, dest3) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir3) }
        try original.write(to: dest3)
        await #expect(throws: (any Error).self) {
            try await fetch("https://empty.huggingface.co/model", dest: dest3, session: session)
        }
        try assertKeepsOriginal(dest: dest3, original: original)
    }

    @Test func zeroAndNegativeCapsRefuseWithoutLeavingAFile() async throws {
        let original = Data("keep-me".utf8)
        for cap in [Int64(0), Int64(-1)] {
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            try original.write(to: dest)
            try Data("stale-partial".utf8).write(to: dest.appendingPathExtension("part"))
            await #expect(throws: (any Error).self) {
                try await EmbeddingModelManager.writeCappedDownload(
                    stream(Data([0xEE])),
                    to: dest,
                    maxBytes: cap,
                    contentLength: -1,
                    onProgress: ignoreProgress
                )
            }
            try assertKeepsOriginal(dest: dest, original: original)
        }

        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "cap0.huggingface.co", .bytes(Data([0x01]), advertiseLength: false)
        )
        ModelDownloadStubURLProtocol.serve(
            "capneg.huggingface.co", .bytes(Data([0x01]), advertiseLength: false)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for (host, cap) in [("cap0.huggingface.co", Int64(0)), ("capneg.huggingface.co", Int64(-1))] {
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            try original.write(to: dest)
            await #expect(throws: (any Error).self) {
                try await fetch("https://\(host)/model", dest: dest, session: session, maxBytes: cap)
            }
            try assertKeepsOriginal(dest: dest, original: original)
        }
    }

    @Test func largeInt64LengthsDoNotTrap() async throws {
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let one = Data([0x07])
        try await EmbeddingModelManager.writeCappedDownload(
            stream(one),
            to: dest,
            maxBytes: Int64.max,
            contentLength: Int64.max,
            onProgress: ignoreProgress
        )
        #expect(try Data(contentsOf: dest) == one)
        #expect(!exists(dest.appendingPathExtension("part")))

        let original = Data("keep-me".utf8)
        try original.write(to: dest)
        let overFlag = BodyReadFlag()
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                unreadBody(overFlag),
                to: dest,
                maxBytes: 0,
                contentLength: Int64.max,
                onProgress: ignoreProgress
            )
        }
        #expect(overFlag.wasRead() == false)
        try assertKeepsOriginal(dest: dest, original: original)

        let negativeFlag = BodyReadFlag()
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                unreadBody(negativeFlag),
                to: dest,
                maxBytes: -1,
                contentLength: Int64.max,
                onProgress: ignoreProgress
            )
        }
        #expect(negativeFlag.wasRead() == false)
        try assertKeepsOriginal(dest: dest, original: original)

        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "intmax.huggingface.co", .lengthThenByte(Int64.max)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        await #expect(throws: (any Error).self) {
            try await fetch("https://intmax.huggingface.co/model", dest: dest, session: session)
        }
        try assertKeepsOriginal(dest: dest, original: original)
    }

    @Test func chunkBoundaryAtSixtyFourKibibytes() async throws {
        let cap = Int64(64 * 1024)
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exact = Data(repeating: 0xCD, count: Int(cap))
        try await EmbeddingModelManager.writeCappedDownload(
            stream(exact), to: dest, maxBytes: cap, contentLength: -1, onProgress: ignoreProgress
        )
        #expect(try Data(contentsOf: dest) == exact)
        #expect(!exists(dest.appendingPathExtension("part")))

        try original.write(to: dest)
        let over = Data(repeating: 0xCD, count: Int(cap) + 1)
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(over), to: dest, maxBytes: cap, contentLength: -1, onProgress: ignoreProgress
            )
        }
        try assertKeepsOriginal(dest: dest, original: original)

        let (dir2, dest2) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir2) }
        await #expect(throws: (any Error).self) {
            try await EmbeddingModelManager.writeCappedDownload(
                stream(over), to: dest2, maxBytes: cap, contentLength: 10, onProgress: ignoreProgress
            )
        }
        #expect(!exists(dest2))
        #expect(!exists(dest2.appendingPathExtension("part")))
    }

    @Test func twoHopRedirectStopsBeforeTheEvilHost() async throws {
        let original = Data("original-model".utf8)
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "huggingface.co",
            .redirect("https://cdn-lfs.huggingface.co/repos/ab/model.bin")
        )
        ModelDownloadStubURLProtocol.serve(
            "cdn-lfs.huggingface.co",
            .redirect("https://evil.example")
        )
        ModelDownloadStubURLProtocol.serve(
            "evil.example", .bytes(Data("pwned".utf8), advertiseLength: true)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        await #expect(throws: (any Error).self) {
            try await fetch("https://huggingface.co/model", dest: dest, session: session)
        }
        #expect(ModelDownloadStubURLProtocol.hits("evil.example") == 0)
        #expect(ModelDownloadStubURLProtocol.hits("huggingface.co") == 1)
        #expect(ModelDownloadStubURLProtocol.hits("cdn-lfs.huggingface.co") == 1)
        try assertKeepsOriginal(dest: dest, original: original)
    }

    @Test func realHostsWithAPortAndATrailingDotAreFetched() async throws {
        let rows = [
            "https://huggingface.co/x",
            "https://cdn-lfs.huggingface.co:443/model",
            "https://CDN-LFS.HUGGINGFACE.CO./model",
        ]
        let fixture = Data("hf-name-fixture".utf8)
        ModelDownloadStubURLProtocol.reset()
        var keysByRaw: [String: [String]] = [:]
        for raw in rows {
            let url = try #require(URL(string: raw))
            #expect(EmbeddingModelManager.allowsModelDownloadURL(url), "\(raw)")
            let host = try #require(url.host).lowercased()
            var bare = host
            while bare.hasSuffix(".") { bare.removeLast() }
            let keys = host == bare ? [host] : [host, bare]
            keysByRaw[raw] = keys
            for key in keys {
                ModelDownloadStubURLProtocol.serve(key, .bytes(fixture, advertiseLength: true))
            }
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for raw in rows {
            let keys = try #require(keysByRaw[raw])
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            let before = keys.map { ModelDownloadStubURLProtocol.hits($0) }
            try await fetch(raw, dest: dest, session: session)
            let gained = zip(keys, before).reduce(0) { sum, pair in
                sum + (ModelDownloadStubURLProtocol.hits(pair.0) - pair.1)
            }
            #expect(gained == 1, "\(raw)")
            #expect(try Data(contentsOf: dest) == fixture, "\(raw)")
            #expect(!exists(dest.appendingPathExtension("part")))
        }
    }

    @Test func nonDNSAndLookalikeHostsAreNotRequested() async throws {
        let original = Data("original-model".utf8)
        // Percent-encoded ü stays in `URL.host` (a literal ü is rewritten to punycode).
        let refused = [
            "https://huggingface.co@evil.example/x",
            "https://huggingface.co.evil.com/x",
            "https://evilhuggingface.co/x",
            "https://.huggingface.co/x",
            "https://cdn..huggingface.co/x",
            "http://huggingface.co/x",
            "https://user:pass@evil.example/x",
            "https://cdn-lfs.huggingface.co@evil.example/x",
            "https://cdn%20lfs.huggingface.co/x",
            "https://evil.example%5C.huggingface.co/x",
            "https://cdn_lfs.huggingface.co/x",
            "https://m%C3%BCnchen.huggingface.co/x",
        ]
        ModelDownloadStubURLProtocol.reset()
        for (index, raw) in refused.enumerated() {
            let source = "adv\(index).huggingface.co"
            ModelDownloadStubURLProtocol.serve(source, .redirect(raw))
            if let host = URL(string: raw)?.host?.lowercased() {
                ModelDownloadStubURLProtocol.serve(host, .bytes(Data("pwned".utf8), advertiseLength: true))
            }
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for (index, raw) in refused.enumerated() {
            let url = try #require(URL(string: raw), "\(raw)")
            let host = url.host?.lowercased()
            #expect(EmbeddingModelManager.allowsModelDownloadURL(url) == false, "\(raw) host=\(host ?? "nil")")
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            try original.write(to: dest)
            let beforeDirect = host.map { ModelDownloadStubURLProtocol.hits($0) } ?? 0
            await #expect(throws: (any Error).self) {
                try await fetch(raw, dest: dest, session: session)
            }
            if let host {
                #expect(ModelDownloadStubURLProtocol.hits(host) == beforeDirect, "direct \(raw)")
            }
            try assertKeepsOriginal(dest: dest, original: original)

            let source = "adv\(index).huggingface.co"
            let (dir2, dest2) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir2) }
            try original.write(to: dest2)
            let beforeRedirect = host.map { ModelDownloadStubURLProtocol.hits($0) } ?? 0
            await #expect(throws: (any Error).self) {
                try await fetch("https://\(source)/start", dest: dest2, session: session)
            }
            if let host {
                #expect(ModelDownloadStubURLProtocol.hits(host) == beforeRedirect, "redirect \(raw)")
            }
            try assertKeepsOriginal(dest: dest2, original: original)
        }
    }

    @Test func hyphenLabelsThatStayUnderTheSuffixDoNotLeaveIt() async throws {
        let raws = [
            "https://-cdn.huggingface.co/x",
            "https://cdn-.huggingface.co/x",
        ]
        let fixture = Data("hyphen-fixture".utf8)
        let original = Data("original-model".utf8)
        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(
            "evil.example", .bytes(Data("pwned".utf8), advertiseLength: true)
        )
        for raw in raws {
            let url = try #require(URL(string: raw))
            let host = try #require(url.host).lowercased()
            #expect(host.hasSuffix(".huggingface.co"), "\(raw)")
            ModelDownloadStubURLProtocol.serve(host, .bytes(fixture, advertiseLength: true))
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        for raw in raws {
            let url = try #require(URL(string: raw))
            let host = try #require(url.host).lowercased()
            let allowed = EmbeddingModelManager.allowsModelDownloadURL(url)
            print("hyphen-label host=\(host) allowed=\(allowed)")
            let (dir, dest) = try scratch()
            defer { try? FileManager.default.removeItem(at: dir) }
            try original.write(to: dest)
            let before = ModelDownloadStubURLProtocol.hits(host)
            let beforeEvil = ModelDownloadStubURLProtocol.hits("evil.example")
            if allowed {
                try await fetch(raw, dest: dest, session: session)
                #expect(ModelDownloadStubURLProtocol.hits(host) == before + 1, "\(raw)")
                #expect(try Data(contentsOf: dest) == fixture, "\(raw)")
            } else {
                await #expect(throws: (any Error).self) {
                    try await fetch(raw, dest: dest, session: session)
                }
                #expect(ModelDownloadStubURLProtocol.hits(host) == before, "\(raw)")
                try assertKeepsOriginal(dest: dest, original: original)
            }
            #expect(ModelDownloadStubURLProtocol.hits("evil.example") == beforeEvil, "\(raw)")
            #expect(!exists(dest.appendingPathExtension("part")))
        }
    }

    @Test func aLiteralNonASCIILetterRewrittenToPunycodeDoesNotLeaveTheSuffix() async throws {
        let raw = "https://münchen.huggingface.co/x"
        let url = try #require(URL(string: raw))
        let host = try #require(url.host).lowercased()
        let allowed = EmbeddingModelManager.allowsModelDownloadURL(url)
        print("rewritten-idn host=\(host) allowed=\(allowed)")
        #expect(host.unicodeScalars.allSatisfy { $0.value < 128 }, "\(host)")
        #expect(host == "huggingface.co" || host.hasSuffix(".huggingface.co"), "\(host)")
        let fixture = Data("idn-fixture".utf8)
        let original = Data("original-model".utf8)
        ModelDownloadStubURLProtocol.reset()
        ModelDownloadStubURLProtocol.serve(host, .bytes(fixture, advertiseLength: true))
        ModelDownloadStubURLProtocol.serve(
            "evil.example", .bytes(Data("pwned".utf8), advertiseLength: true)
        )
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (dir, dest) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try original.write(to: dest)
        if allowed {
            try await fetch(raw, dest: dest, session: session)
            #expect(ModelDownloadStubURLProtocol.hits(host) == 1, "\(raw)")
            #expect(ModelDownloadStubURLProtocol.hits("evil.example") == 0)
            #expect(try Data(contentsOf: dest) == fixture)
        } else {
            await #expect(throws: (any Error).self) {
                try await fetch(raw, dest: dest, session: session)
            }
            #expect(ModelDownloadStubURLProtocol.hits(host) == 0, "\(raw)")
            #expect(ModelDownloadStubURLProtocol.hits("evil.example") == 0)
            try assertKeepsOriginal(dest: dest, original: original)
        }
        #expect(!exists(dest.appendingPathExtension("part")))
    }
}
