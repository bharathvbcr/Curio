import Darwin
import Foundation
import Synchronization

/// Numeric address strings for one host. `PageTitleFetcher` calls this before it connects.
protocol PageHostResolving: Sendable {
    func addresses(for host: String) async throws -> [String]
}

/// `getaddrinfo` failed, or a result could not be rendered as a numeric host.
struct PageHostResolveError: Error, Sendable {
    let code: Int32
}

/// System lookup. Runs off the cooperative pool: `getaddrinfo` blocks, a dispatch queue does not stall Swift tasks.
struct SystemPageHostResolver: PageHostResolving {
    func addresses(for host: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                switch Self.lookup(host) {
                case let .success(addresses):
                    continuation.resume(returning: addresses)
                case let .failure(error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `AF_UNSPEC` so every family is checked. `ai_flags` stays 0: on Darwin that selects `AI_DEFAULT`, which still
    /// returns usable private addresses (loopback, RFC 1918). The list is freed on every path, including failure.
    private static func lookup(_ host: String) -> Result<[String], PageHostResolveError> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &head)
        defer {
            if let head {
                freeaddrinfo(head)
            }
        }
        guard status == 0 else {
            return .failure(PageHostResolveError(code: status))
        }
        var addresses: [String] = []
        var node = head
        while let current = node {
            node = current.pointee.ai_next
            guard let sa = current.pointee.ai_addr else {
                return .failure(PageHostResolveError(code: EAI_FAIL))
            }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let nameStatus = getnameinfo(
                sa,
                current.pointee.ai_addrlen,
                &buffer,
                socklen_t(buffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard nameStatus == 0 else {
                return .failure(PageHostResolveError(code: nameStatus))
            }
            addresses.append(String(cString: buffer))
        }
        return .success(addresses)
    }
}

/// Fetches an https page title with an overall deadline, a hard byte cap, and a redirect guard.
/// The hostname is resolved before the first connection and again on every redirect hop.
enum PageTitleFetcher {
    static let byteCap = 512 * 1024
    /// Longest the connection may sit idle between packets.
    static let timeout: TimeInterval = 5
    /// Longest the whole fetch may take, however slowly a server drips bytes.
    static let resourceDeadline: TimeInterval = 10
    static let maxTitleLength = 300

    /// A session of its own: no cookies, no credentials, no cache, and a resource deadline, so a
    /// page fetch shares nothing with the rest of the app and cannot be held open by a slow drip.
    static func makeSession(
        protocolClasses: [AnyClass] = [],
        resourceDeadline: TimeInterval = PageTitleFetcher.resourceDeadline
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = resourceDeadline
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        return URLSession(configuration: config)
    }

    static func title(
        for raw: String,
        session: URLSession? = nil,
        resolver: any PageHostResolving = SystemPageHostResolver(),
        resolveTimeout: Duration = .seconds(2)
    ) async -> String? {
        guard let url = URL(string: raw), isFetchable(url), let host = url.host else { return nil }
        // Resolve before the session exists so a refused name never reaches URLProtocol.
        guard await addressesAreAllPublic(host: host, resolver: resolver, timeout: resolveTimeout) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let owned = session == nil
        let session = session ?? makeSession()
        defer { if owned { session.finishTasksAndInvalidate() } }
        let redirects = RedirectGuard(resolver: resolver, resolveTimeout: resolveTimeout)
        // A redirect lookup started from the session delegate is not a child of this task.
        // Cancel it on the way out so a late answer cannot open the next hop.
        defer { redirects.cancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await withTaskCancellationHandler {
                try await session.bytes(for: request, delegate: redirects)
            } onCancel: {
                redirects.cancel()
            }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            var data = Data()
            data.reserveCapacity(min(byteCap, 16_384))
            for try await byte in bytes {
                data.append(byte)
                if data.count >= byteCap { break }
            }
            return parseTitle(String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }

    /// Textual gate for the first request and every redirect hop: https and a public-looking host.
    /// This does not resolve. Callers resolve before connecting and pass each address to `PublicHostPolicy.isPublicHost`.
    static func isFetchable(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https" else { return false }
        return PublicHostPolicy.isPublicHTTPURL(url)
    }

    /// First finisher wins. A lookup that ignores cancellation can finish later; its result is not read.
    private static func addressesAreAllPublic(
        host: String,
        resolver: any PageHostResolving,
        timeout: Duration
    ) async -> Bool {
        let winner = await withTaskGroup(of: ResolvedHost.self) { group in
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .stop
            }
            group.addTask {
                await lookup(host: host, resolver: resolver)
            }
            let winner = await group.next() ?? .stop
            group.cancelAll()
            return winner
        }
        guard !Task.isCancelled else { return false }
        guard case let .addresses(addresses) = winner, !addresses.isEmpty else { return false }
        return addresses.allSatisfy(PublicHostPolicy.isPublicHost)
    }

    /// Resolves off to the side of the task group so a lookup that ignores cancellation cannot hold the group open.
    private static func lookup(host: String, resolver: any PageHostResolving) async -> ResolvedHost {
        let gate = LookupGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ResolvedHost, Never>) in
                guard gate.begin(continuation) else {
                    continuation.resume(returning: .stop)
                    return
                }
                let worker = Task {
                    let value: ResolvedHost
                    do {
                        value = .addresses(try await resolver.addresses(for: host))
                    } catch {
                        value = .stop
                    }
                    gate.finish(value)
                }
                gate.attach(worker)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private enum ResolvedHost: Sendable {
        case addresses([String])
        case stop
    }

    /// Resumes its continuation once. A late `finish` after cancel or timeout is dropped.
    private final class LookupGate: Sendable {
        private struct State: Sendable {
            var continuation: CheckedContinuation<ResolvedHost, Never>?
            var worker: Task<Void, Never>?
            var finished = false
        }

        private let state = Mutex(State())

        func begin(_ continuation: CheckedContinuation<ResolvedHost, Never>) -> Bool {
            state.withLock { s in
                if s.finished { return false }
                s.continuation = continuation
                return true
            }
        }

        func attach(_ worker: Task<Void, Never>) {
            let cancelNow = state.withLock { s -> Bool in
                if s.finished { return true }
                s.worker = worker
                return false
            }
            if cancelNow { worker.cancel() }
        }

        func finish(_ value: ResolvedHost) {
            let pending = take()
            pending?.worker?.cancel()
            pending?.continuation?.resume(returning: value)
        }

        func cancel() {
            let pending = take()
            pending?.worker?.cancel()
            pending?.continuation?.resume(returning: .stop)
        }

        private func take() -> (continuation: CheckedContinuation<ResolvedHost, Never>?, worker: Task<Void, Never>?)? {
            state.withLock { s in
                if s.finished { return nil }
                s.finished = true
                let pending = (continuation: s.continuation, worker: s.worker)
                s.continuation = nil
                s.worker = nil
                return pending
            }
        }
    }

    /// Declines a redirect the fetcher would not have started. The handler is invoked exactly once, off this queue.
    /// `cancel()` is tied to `title()`: the lookup task is unstructured, so parent cancellation would otherwise miss it.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        private struct State: Sendable {
            var cancelled = false
            var lookup: Task<Void, Never>?
        }

        private let resolver: any PageHostResolving
        private let resolveTimeout: Duration
        private let state = Mutex(State())

        init(resolver: any PageHostResolving, resolveTimeout: Duration) {
            self.resolver = resolver
            self.resolveTimeout = resolveTimeout
            super.init()
        }

        /// Idempotent. In-flight redirect resolution stops, and a later answer cannot follow the hop.
        func cancel() {
            let lookup = state.withLock { s -> Task<Void, Never>? in
                s.cancelled = true
                let lookup = s.lookup
                s.lookup = nil
                return lookup
            }
            lookup?.cancel()
        }

        private func track(_ lookup: Task<Void, Never>) {
            let cancelNow = state.withLock { s -> Bool in
                if s.cancelled { return true }
                s.lookup = lookup
                return false
            }
            if cancelNow { lookup.cancel() }
        }

        /// `true` only when this guard has not been cancelled. Clears the tracked lookup.
        private func shouldFollow(_ allowed: Bool) -> Bool {
            state.withLock { s in
                s.lookup = nil
                return allowed && !s.cancelled
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url, PageTitleFetcher.isFetchable(url), let host = url.host else {
                completionHandler(nil)
                return
            }
            if state.withLock({ $0.cancelled }) {
                completionHandler(nil)
                return
            }
            let resolver = resolver
            let resolveTimeout = resolveTimeout
            let lookup = Task {
                let allowed = await PageTitleFetcher.addressesAreAllPublic(
                    host: host,
                    resolver: resolver,
                    timeout: resolveTimeout
                )
                let follow = self.shouldFollow(allowed) && !Task.isCancelled
                completionHandler(follow ? request : nil)
            }
            track(lookup)
        }
    }

    static func parseTitle(_ html: String) -> String? {
        if let property = metaContent(html, key: "og:title").flatMap(clean) { return property }
        guard let regex = try? NSRegularExpression(
            pattern: "<title\\b[^>]*>(.*?)</title>",
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              let body = Range(match.range(at: 1), in: html) else { return nil }
        return clean(String(html[body]))
    }

    /// The `content` of the first `<meta>` whose `property` or `name` is `key`, with the closing
    /// quote matching the opening one so an apostrophe inside double quotes survives.
    private static func metaContent(_ html: String, key: String) -> String? {
        guard let tags = try? NSRegularExpression(
            pattern: "<meta\\b(?:[^>\"']|\"[^\"]*\"|'[^']*')*>",
            options: .caseInsensitive
        ), let attributes = try? NSRegularExpression(
            pattern: "([A-Za-z_:][-A-Za-z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))"
        ) else { return nil }
        let whole = NSRange(html.startIndex..<html.endIndex, in: html)
        for tag in tags.matches(in: html, range: whole) {
            guard let tagRange = Range(tag.range, in: html) else { continue }
            let text = String(html[tagRange])
            var values: [String: String] = [:]
            let inner = NSRange(text.startIndex..<text.endIndex, in: text)
            for attribute in attributes.matches(in: text, range: inner) {
                guard let name = Range(attribute.range(at: 1), in: text) else { continue }
                let value = (2...4).lazy
                    .compactMap { Range(attribute.range(at: $0), in: text) }
                    .first
                    .map { String(text[$0]) } ?? ""
                let attributeName = text[name].lowercased()
                if values[attributeName] == nil { values[attributeName] = value }
            }
            let label = (values["property"] ?? values["name"])?.lowercased()
            if label == key, let content = values["content"], clean(content) != nil { return content }
        }
        return nil
    }

    private static func clean(_ raw: String) -> String? {
        // A page controls its title: drop C0/C1 controls and bidi embeddings/overrides/isolates so
        // a stored title can't hide text or reorder what the desk shows (e.g. "invoice" + U+202E + "fdp.exe" rendering as "invoiceexe.pdf").
        var visible = String.UnicodeScalarView()
        visible.append(contentsOf: decodeEntities(raw).unicodeScalars.filter { !isHiddenControl($0) })
        let words = String(visible).split(whereSeparator: \.isWhitespace)
        let collapsed = words.joined(separator: " ")
        let clipped = String(collapsed.prefix(maxTitleLength)).trimmingCharacters(in: .whitespaces)
        return clipped.isEmpty ? nil : clipped
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”"
    ]

    /// One pass, so `&amp;lt;` becomes `&lt;` and not `<`.
    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&"),
              let regex = try? NSRegularExpression(pattern: "&(#[xX][0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[A-Za-z]{2,8});") else {
            return text
        }
        var result = ""
        var cursor = text.startIndex
        let whole = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, range: whole) {
            guard let full = Range(match.range, in: text), let body = Range(match.range(at: 1), in: text) else { continue }
            result += text[cursor..<full.lowerBound]
            result += replacement(for: String(text[body])) ?? String(text[full])
            cursor = full.upperBound
        }
        result += text[cursor...]
        return result
    }

    /// Whitespace controls (tab, newline, …) are kept so the split above turns them into spaces.
    private static func isHiddenControl(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return false }
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    private static func replacement(for entity: String) -> String? {
        guard entity.hasPrefix("#") else { return namedEntities[entity] }
        let digits = entity.dropFirst()
        let scalar: UInt32?
        if digits.first == "x" || digits.first == "X" {
            scalar = UInt32(digits.dropFirst(), radix: 16)
        } else {
            scalar = UInt32(digits)
        }
        guard let scalar, let unicode = Unicode.Scalar(scalar) else { return nil }
        return String(Character(unicode))
    }
}
