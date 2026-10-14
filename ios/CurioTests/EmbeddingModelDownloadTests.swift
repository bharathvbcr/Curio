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
    }

    private struct State {
        var routes: [String: Route] = [:]
        var hits: [String: Int] = [:]
    }

    private static let state = Mutex(State())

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
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        }
    }

    override func stopLoading() {}
}

@Suite("Embedding model download cap")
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
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(ModelDownloadStubURLProtocol.hits("evil.example") == 0)
        #expect(ModelDownloadStubURLProtocol.hits("redir.huggingface.co") == 1)
        #expect(try Data(contentsOf: dest) == Data("original".utf8))
        #expect(!exists(dest.appendingPathExtension("part")))
    }

    @Test func aRedirectToTheHuggingFaceLfsHostIsAllowed() async throws {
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
}
