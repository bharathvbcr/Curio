import Darwin
import Foundation
import os

/// Background stale-link cleanup. Port of `background/BookmarkLinkSweeper.kt` (scheduled by
/// `BookmarkSweeperScheduler` — Android replaced its old foreground `Service` loop with a periodic
/// WorkManager job, explicitly mirroring this iOS BGTask design). The rules below are identical on
/// both platforms.
///
/// This `actor` performs **exactly one bounded cycle** per invocation and `BackgroundTaskCoordinator`
/// re-arms the next cycle via a self-resubmitted BGTask (+6h) — the same "periodicity owned by the
/// scheduler, not an in-process loop" shape as the Android worker's 6h `PeriodicWorkRequest`.
///
/// What a cycle does:
/// - reads the signed-in user's id once, at the start, and selects only that user's bookmarks
///   (`getBookmarksByUserDirect`). Signed out (nil, empty, or whitespace-only, including NBSP-only)
///   returns immediately: no bookmark read and no cursor read or write. The id is not cached at
///   init and is not read again mid-cycle, so a cycle that started as account A finishes A's batch
///   even if the user signs out, and never starts deleting as B;
/// - considers only rows it may ever delete: a URL on a public http(s) host (`PublicHostPolicy`),
///   not manually added (`manual_` id) and not curated (notes, favourite, saved-for-later or a
///   Space). Rows it may not delete are never probed either;
/// - checks at most `maxChecksPerCycle` (50) of them, in id order starting after the cursor
///   persisted in `UserDefaults`, wrapping around — so a large library is covered over successive
///   cycles instead of re-checking the same first rows forever. Requests are paced by
///   `interRequestDelayMs` (250) so a large library can't fire a burst;
/// - **deletes a bookmark ONLY on a DEFINITIVE dead link: HTTP 404/410 on BOTH a HEAD and a
///   confirming GET**. Any thrown error / connection failure / other status leaves the bookmark
///   intact — a transient offline blip must never silently delete the user's data (CONVENTIONS §9
///   "Definitive-vs-transient deletion");
/// - before the HEAD and again before the confirming GET, resolves the host and requires every
///   address to be public (`isSafePublicURL`), so a public-looking name that points at loopback,
///   LAN, link-local, CGNAT or ULA addresses is never requested;
/// - never follows a redirect: the `3xx` itself is the final answer, which is not 404/410, so a
///   redirect can neither pivot a request into the private network nor condemn a link;
/// - deletes ONLY a row that, at delete time, still has the probed URL and is still sweepable
///   (`SweepableRow`, decided in the same store turn as the delete) — it skips one that became curated or re-pointed
///   while the cycle was running;
/// - deletes through the injected `Deleter` — in production the repository, so the local delete,
///   the `VectorIndex` eviction, the best-effort cloud delete and the change notification all
///   happen in one place.
///
/// PRIVACY RULE (CONVENTIONS §9): NO AI enrichment (summarize / classify / tag) runs here — that calls
/// the xAI Grok cloud API and may only run in the foreground with the user present. This actor performs
/// offline maintenance only, with no third-party content processing.
///
/// `actor` per CONVENTIONS §5; never logs secrets / bodies (§3).
actor LinkSweeper {

    /// Delete seam. Production passes the repository (`RepositoryDeleter`) so removal also mirrors
    /// to the cloud and notifies observers; tests pass a recording double.
    protocol Deleter: Sendable {
        /// Removes the row only if it still has `url`, is still sweepable (`SweepableRow`), and its
        /// stored userId equals the trimmed `userId`, decided atomically at delete time.
        /// Cloud-deletes and notifies only a row it removed. Returns whether one was removed.
        func deleteIfStillSweepable(id: String, url: String, userId: String) async -> Bool
    }

    /// Blocks all automatic HTTP redirects so a `3xx` response from a public host cannot pivot
    /// background sweeper requests to loopback, link-local, or private-network endpoints.
    private final class RedirectBlockerDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let store: BookmarkStore
    private let deleter: Deleter
    /// Read once per cycle. Production hops to `TokenStore.getUserId` (the store is an actor, so a
    /// synchronous `@Sendable` closure cannot call it). Not cached at init.
    private let currentUserId: @Sendable () async -> String?
    private let defaults: UserDefaults
    private let maxChecksPerCycle: Int
    private let interRequestDelayMs: UInt64
    private let session: URLSession
    private let hostResolver: @Sendable (String) async -> [String]

    private static let logger = Logger(subsystem: "com.curio.app", category: "BookmarkSweeper")
    private static let redirectDelegate = RedirectBlockerDelegate()

    // MARK: - Constants (companion object)

    /// Bound the work per cycle so a large library can't fire a burst of requests.
    static let defaultMaxChecksPerCycle = 50
    /// Pace requests between checks. Mirrors `INTER_REQUEST_DELAY_MS = 250L`.
    static let defaultInterRequestDelayMs: UInt64 = 250
    /// Quick-check connect/read timeout. Mirrors OkHttp `connectTimeout(5s)` / `readTimeout(5s)`.
    private static let requestTimeout: TimeInterval = 5
    /// Per-user cursor. The legacy device-wide key `curio.sweeper.cursor` is never read or written.
    private static func cursorKey(for userId: String) -> String {
        "curio.sweeper.cursor.v2.\(userId)"
    }

    /// Nil, empty, and whitespace-only (including NBSP) are signed out. The stored row's userId is
    /// not trimmed; only this returned id is.
    private static func signedInUserId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Test seam: inject the deleter, the signed-in user, the cursor suite, the session and the DNS
    /// resolver.
    ///
    /// - Parameter currentUserId: signed-in id for this cycle. No default — a forgotten provider
    ///   must not sweep every user, and a nil default must not look like "sweep whoever".
    /// - Parameter defaultsSuite: `UserDefaults` suite holding the rotation cursor (`nil` = standard).
    ///   A suite NAME rather than an instance, because `UserDefaults` is not `Sendable`.
    init(
        store: BookmarkStore,
        deleter: Deleter,
        currentUserId: @escaping @Sendable () async -> String?,
        defaultsSuite: String? = nil,
        session: URLSession? = nil,
        maxChecksPerCycle: Int = LinkSweeper.defaultMaxChecksPerCycle,
        interRequestDelayMs: UInt64 = LinkSweeper.defaultInterRequestDelayMs,
        hostResolver: (@Sendable (String) async -> [String])? = nil
    ) {
        self.store = store
        self.deleter = deleter
        self.currentUserId = currentUserId
        self.defaults = defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.maxChecksPerCycle = maxChecksPerCycle
        self.interRequestDelayMs = interRequestDelayMs
        self.hostResolver = hostResolver ?? Self.resolveHostIPs

        // A dedicated session mirroring the sweeper's own short-timeout OkHttpClient (independent of
        // the app's primary/metadata sessions). Checks are cheap; 5s connect + 5s overall.
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.requestTimeout
            config.timeoutIntervalForResource = Self.requestTimeout
            config.waitsForConnectivity = false
            self.session = URLSession(
                configuration: config,
                delegate: Self.redirectDelegate,
                delegateQueue: nil
            )
        }
    }

    /// Performs one bounded sweep cycle. The 6h cadence is handled by the BGTask scheduler, not here.
    ///
    /// - Parameter isStopped: cancellation probe; checked at the head of each iteration so the cycle
    ///   stops promptly when the BGTask expires.
    func runOneCycle(
        isStopped: @Sendable () -> Bool = { false },
        onProgress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async {
        Self.logger.debug("Background bookmarks sweeping and link validation cycle started…")

        // One read for the whole cycle. A later sign-in must not retarget deletes already in flight.
        guard let userId = Self.signedInUserId(await currentUserId()) else {
            Self.logger.debug("No signed-in user — skipping link sweep")
            return
        }

        let toCheck = await nextBatch(userId: userId)
        let total = toCheck.count
        var lastChecked: String?
        defer { if let lastChecked { defaults.set(lastChecked, forKey: Self.cursorKey(for: userId)) } }

        for (index, entry) in toCheck.enumerated() {
            if isStopped() { break }
            onProgress(index, total)
            lastChecked = entry.bookmark.id

            if await checkUrlIsBroken(entry.url), let probedURL = entry.bookmark.url {
                // The batch was chosen minutes ago; the deleter re-checks curation, the URL and the
                // user at delete time in the same store turn as the delete, so a row edited meanwhile
                // survives (and is not mirrored). The repository owns the local delete, the cloud
                // delete and the change notification; a failed local delete is logged there and the
                // cloud delete is skipped, so nothing is removed remotely that is still local.
                if await deleter.deleteIfStillSweepable(id: entry.bookmark.id, url: probedURL, userId: userId) {
                    Self.logger.warning("Dead bookmark link (404/410 on HEAD and GET). Removed.")
                }

                // NOTE: AI enrichment (summarize / classify / tag) is intentionally NOT run here. It
                // calls the xAI Grok cloud API, so per Curio's privacy model it must only run on a
                // visible screen with the user present — never from background work. Enrichment is
                // triggered from the foreground. This sweep performs offline maintenance only.
            }

            // Pace between requests so a large library can't fire a burst of requests.
            try? await Task.sleep(nanoseconds: interRequestDelayMs * 1_000_000)
        }
    }

    /// The next window of this user's sweepable rows (with their parsed URLs), in id order starting
    /// after that user's cursor and wrapping around. A cursor id absent from this batch starts at 0.
    private func nextBatch(userId: String) async -> [(bookmark: Bookmark, url: URL)] {
        let sweepable = await store.getBookmarksByUserDirect(userId: userId)
            .compactMap { bookmark in Self.sweepableURL(bookmark).map { (bookmark: bookmark, url: $0) } }
            .sorted { $0.bookmark.id < $1.bookmark.id }
        guard !sweepable.isEmpty else { return [] }

        let start = defaults.string(forKey: Self.cursorKey(for: userId))
            .flatMap { cursor in sweepable.firstIndex { $0.bookmark.id > cursor } } ?? 0
        return (0..<min(maxChecksPerCycle, sweepable.count)).map { sweepable[(start + $0) % sweepable.count] }
    }

    /// The row's URL when the sweeper may check (and so possibly delete) it, else nil. The rule for
    /// which rows are sweepable is `SweepableRow`, the same one `BookmarkStore.deleteIfStillSweepable`
    /// re-applies at delete time; this adds only the URL policy (public http(s) host).
    private static func sweepableURL(_ bookmark: Bookmark) -> URL? {
        guard SweepableRow.isSweepable(bookmark) else { return nil }
        guard let text = bookmark.url?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), PublicHostPolicy.isPublicHTTPURL(url) else { return nil }
        return url
    }

    /// Returns `true` ONLY for a link confirmed dead by BOTH a HEAD and a confirming GET on
    /// HTTP 404/410. A host that does not resolve to public addresses only and any transport error
    /// (connection refused / unresolved host / offline) are treated as intact (`false`), so a local
    /// address or a temporary network blip never deletes the user's bookmark.
    ///
    /// The GET confirmation exists because some servers/CDNs answer 404 to HEAD while serving
    /// GET normally — deletion is irreversible, so a single ambiguous verdict must not decide it.
    ///
    /// Resilient: never throws — logs + returns `false` on any failure (CONVENTIONS §3).
    private func checkUrlIsBroken(_ url: URL) async -> Bool {
        guard await isSafePublicURL(url) else { return false }
        guard await headVerdict(url) == true else { return false }

        // Re-validate before the confirming GET to narrow DNS rebinding windows.
        guard await isSafePublicURL(url) else { return false }

        // HEAD said 404/410 — confirm with a GET before destroying data.
        var get = URLRequest(url: url)
        get.httpMethod = "GET"
        get.timeoutInterval = Self.requestTimeout
        do {
            // Inspect the status only; the byte stream is dropped without draining, so large
            // bodies transfer nothing meaningful. Per-task delegate enforces redirect blocking
            // even when an injected URLSession is used.
            let (bytes, response) = try await session.bytes(for: get, delegate: Self.redirectDelegate)
            guard let http = response as? HTTPURLResponse else { return false }
            _ = bytes // stream abandoned; connection closes when the sequence deallocates
            return http.statusCode == 404 || http.statusCode == 410
        } catch {
            // A failing GET after a dead HEAD is ambiguous — keep the bookmark.
            Self.logger.debug("GET confirmation failed for dead-link check; keeping bookmark.")
            return false
        }
    }

    /// HEAD probe: `true` only for 404/410, `false` for anything else (including redirects and
    /// transport errors).
    private func headVerdict(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = Self.requestTimeout

        do {
            let (_, response) = try await session.data(for: request, delegate: Self.redirectDelegate)
            guard let http = response as? HTTPURLResponse else { return false }
            let code = http.statusCode
            return code == 404 || code == 410
        } catch {
            // Connection refused / unresolved host / offline are TRANSIENT — treat as intact.
            return false
        }
    }

    // MARK: - URL & IP Safety Validation

    /// Validates that `url` passes `PublicHostPolicy` (which never resolves names) and that its host
    /// resolves exclusively to public IP addresses.
    private func isSafePublicURL(_ url: URL) async -> Bool {
        guard PublicHostPolicy.isPublicHTTPURL(url),
              let host = Self.normalizedAllowedHost(for: url) else { return false }

        if Self.isIPLiteral(host) {
            return Self.isPublicResolvedAddress(host)
        }

        let resolvedIPs = await hostResolver(host)
        return !resolvedIPs.isEmpty && resolvedIPs.allSatisfy { Self.isPublicResolvedAddress($0) }
    }

    /// Both range lists must agree: `PublicHostPolicy` also decodes NAT64 / 6to4 / IPv4-compatible
    /// forms, `isPublicIPAddress` also rejects 192.0.0.0/24 and 198.18.0.0/15.
    private static func isPublicResolvedAddress(_ ip: String) -> Bool {
        PublicHostPolicy.isPublicHost(ip) && isPublicIPAddress(ip)
    }

    /// Returns a normalized host if `url` has an `http`/`https` scheme and a non-empty,
    /// non-`localhost` host; otherwise returns `nil`.
    static func normalizedAllowedHost(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard var host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIndex = host.firstIndex(of: "%") {
            host = String(host[..<zoneIndex])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let lowercased = host.lowercased()
        guard !lowercased.isEmpty,
              lowercased != "localhost",
              !lowercased.hasSuffix(".localhost") else {
            return nil
        }
        return lowercased
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            return true
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return true
        }
        return false
    }

    /// Returns `true` iff `ip` parses as a valid IPv4 or IPv6 address outside loopback,
    /// link-local, RFC 1918 private, CGNAT (`100.64.0.0/10`), IPv6 ULA (`fc00::/7`),
    /// multicast, unspecified, and reserved ranges.
    static func isPublicIPAddress(_ ip: String) -> Bool {
        var addr4 = in_addr()
        if inet_pton(AF_INET, ip, &addr4) == 1 {
            let value = UInt32(bigEndian: addr4.s_addr)
            let b0 = UInt8((value >> 24) & 0xFF)
            let b1 = UInt8((value >> 16) & 0xFF)
            let b2 = UInt8((value >> 8) & 0xFF)
            let b3 = UInt8(value & 0xFF)
            return isPublicIPv4(b0, b1, b2, b3)
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, ip, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            guard bytes.count == 16 else { return false }

            // Unspecified ::/128 or loopback ::1/128
            let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
            if first15Zero && (bytes[15] == 0 || bytes[15] == 1) {
                return false
            }

            // IPv4-mapped IPv6 ::ffff:0:0/96
            let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 }
                && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isIPv4Mapped {
                return isPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
            }

            if (bytes[0] & 0xFE) == 0xFC { return false }                          // fc00::/7 (ULA)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return false }      // fe80::/10 (Link-local)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return false }      // fec0::/10 (Deprecated site-local)
            if bytes[0] == 0xFF { return false }                                   // ff00::/8 (Multicast)
            return true
        }

        return false
    }

    private static func isPublicIPv4(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        _ = b3
        if b0 == 0 { return false }                                                // 0.0.0.0/8 ("This network")
        if b0 == 10 { return false }                                               // 10.0.0.0/8 (RFC 1918)
        if b0 == 100 && (b1 & 0xC0) == 64 { return false }                         // 100.64.0.0/10 (CGNAT)
        if b0 == 127 { return false }                                              // 127.0.0.0/8 (Loopback)
        if b0 == 169 && b1 == 254 { return false }                                 // 169.254.0.0/16 (Link-local)
        if b0 == 172 && (b1 & 0xF0) == 16 { return false }                         // 172.16.0.0/12 (RFC 1918)
        if b0 == 192 && b1 == 0 && b2 == 0 { return false }                        // 192.0.0.0/24 (IETF protocol)
        if b0 == 192 && b1 == 168 { return false }                                 // 192.168.0.0/16 (RFC 1918)
        if b0 == 198 && (b1 & 0xFE) == 18 { return false }                         // 198.18.0.0/15 (Benchmarking)
        if b0 >= 224 { return false }                                              // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return true
    }

    /// Resolves `host` via POSIX `getaddrinfo` on a background task, returning IPv4/IPv6 strings.
    static func resolveHostIPs(_ host: String) async -> [String] {
        await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM

            var result: UnsafeMutablePointer<addrinfo>?
            let status = host.withCString { getaddrinfo($0, nil, &hints, &result) }
            guard status == 0, let first = result else { return [] }
            defer { freeaddrinfo(first) }

            var addresses: [String] = []
            var current: UnsafeMutablePointer<addrinfo>? = first
            while let info = current {
                defer { current = info.pointee.ai_next }
                guard let sa = info.pointee.ai_addr else { continue }
                switch Int32(info.pointee.ai_family) {
                case AF_INET:
                    var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_addr
                    }
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        addresses.append(String(cString: buffer))
                    }
                case AF_INET6:
                    var addr = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        $0.pointee.sin6_addr
                    }
                    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        addresses.append(String(cString: buffer))
                    }
                default:
                    continue
                }
            }
            return addresses
        }.value
    }
}

/// Adapts the bookmark repository to the sweeper's delete-only seam.
///
/// The cloud delete is AWAITED (bounded by the repository's Firebase timeout): the sweep runs inside
/// a BGTask that calls `setTaskCompleted` as soon as `runOneCycle` returns, and a fire-and-forget
/// delete still in flight would be suspended with the process, leaving the document for the next
/// pull to resurrect.
struct RepositoryDeleter: LinkSweeper.Deleter {
    let repository: any BookmarkRepository
    func deleteIfStillSweepable(id: String, url: String, userId: String) async -> Bool {
        await repository.deleteIfStillSweepable(id: id, url: url, userId: userId, awaitingCloud: true)
    }
}
