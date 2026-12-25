import Darwin
import Foundation
import os

/// Background stale-link cleanup. Direct port of `background/BookmarkSweeperWorker.kt` (scheduled by
/// `BookmarkSweeperScheduler` — Android replaced its old foreground `Service` loop with a periodic
/// WorkManager job, explicitly mirroring this iOS BGTask design).
///
/// This `actor` performs **exactly one bounded cycle** per invocation and `BackgroundTaskCoordinator`
/// re-arms the next cycle via a self-resubmitted BGTask (+6h) — the same "periodicity owned by the
/// scheduler, not an in-process loop" shape as the Android worker's 6h `PeriodicWorkRequest`.
///
/// What a cycle does (preserved verbatim):
/// - reads **all** bookmarks on the device, across users (a deliberately device-wide sweep — the
///   Android service used `getAllBookmarksDirect()`, CONVENTIONS §6 "device-wide sweeps");
/// - keeps only rows with a non-blank URL, capped at `MAX_CHECKS_PER_CYCLE = 50`, paced by
///   `INTER_REQUEST_DELAY_MS = 250` between requests so a large library can't fire a burst of HEADs;
/// - validates that the URL uses `http`/`https`, has a non-empty non-`localhost` host, and resolves
///   exclusively to public IP addresses (blocking loopback, link-local, RFC 1918, CGNAT, multicast,
///   unspecified, and IPv6 ULA targets) before issuing `HEAD` or confirming `GET`;
/// - disables automatic HTTP redirect following via `URLSessionTaskDelegate` so a `3xx` response
///   cannot pivot background requests into private-network endpoints;
/// - issues a quick HEAD request per URL with a 5s connect/read timeout;
/// - **deletes a bookmark ONLY on a DEFINITIVE dead link (HTTP 404 or 410)**. Any thrown error /
///   connection failure / blocked private URL / other status leaves the bookmark intact — a
///   transient offline blip or local bookmark must never silently delete the user's data
///   (CONVENTIONS §9 "Definitive-vs-transient deletion");
/// - mirrors each deletion to Firestore (best-effort; a Firestore failure is logged, not fatal).
///
/// PRIVACY RULE (CONVENTIONS §9): NO AI enrichment (summarize / classify / tag) runs here — that calls
/// the xAI Grok cloud API and may only run in the foreground with the user present. This actor performs
/// offline maintenance only, with no third-party content processing.
///
/// `actor` per CONVENTIONS §5; never logs secrets / bodies (§3).
actor LinkSweeper {

    /// Cloud-delete seam so the sweeper can be exercised in tests with an in-memory store and no
    /// Firestore handle. `FirebaseSyncManager` conforms for production.
    protocol CloudMirror: Sendable {
        func deleteBookmarks(ids: [String]) async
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
    private let cloudMirror: CloudMirror
    /// The app's shared semantic index. The sweeper deletes straight from `store`, bypassing
    /// `BookmarkRepositoryImpl.deleteBookmarks`, so it must evict dead bookmarks' vectors itself.
    private let vectorIndex: VectorIndex?
    private let session: URLSession
    private let hostResolver: @Sendable (String) async -> [String]

    private static let logger = Logger(subsystem: "com.curio.app", category: "BookmarkSweeper")
    private static let redirectDelegate = RedirectBlockerDelegate()

    // MARK: - Constants (companion object)

    /// Bound the work per cycle so a large library can't fire a burst of HEADs.
    private static let maxChecksPerCycle = 50
    /// Pace requests between HEAD checks. Mirrors `INTER_REQUEST_DELAY_MS = 250L`.
    private static let interRequestDelayMs: UInt64 = 250
    /// Quick HEAD-check connect/read timeout. Mirrors OkHttp `connectTimeout(5s)` / `readTimeout(5s)`.
    private static let requestTimeout: TimeInterval = 5

    /// Test seam: inject the cloud mirror, vector index, session, and/or DNS resolver directly.
    init(
        store: BookmarkStore,
        cloudMirror: CloudMirror,
        vectorIndex: VectorIndex? = nil,
        session: URLSession? = nil,
        hostResolver: (@Sendable (String) async -> [String])? = nil
    ) {
        self.store = store
        self.cloudMirror = cloudMirror
        self.vectorIndex = vectorIndex
        self.hostResolver = hostResolver ?? Self.resolveHostIPs

        // A dedicated session mirroring the sweeper's own short-timeout OkHttpClient (independent of
        // the app's primary/metadata sessions). HEAD checks are cheap; 5s connect + 5s overall.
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

    /// Performs one bounded sweep cycle. Port of the body of `startSweeperLoop`'s `while` block (a
    /// single iteration). The 6h cadence is handled by the BGTask scheduler, not here.
    ///
    /// - Parameter isStopped: cancellation probe (the Android service's `isRunning` flag); checked at
    ///   the head of each iteration so the cycle stops promptly when the BGTask expires.
    func runOneCycle(
        isStopped: @Sendable () -> Bool = { false },
        onProgress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async {
        Self.logger.debug("Background bookmarks sweeping and link validation cycle started…")

        // Bound the work: only rows with a URL, capped per cycle, paced between requests. Device-wide
        // (all users) exactly like the Android `getAllBookmarksDirect()` sweep.
        let toCheck = Array(await store.getAllBookmarksDirect()
            .filter { bookmark in
                // Mirrors Kotlin `!it.url.isNullOrBlank()` — nil OR blank (whitespace-only) is skipped.
                guard let u = bookmark.url else { return false }
                return !u.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .prefix(Self.maxChecksPerCycle))

        let total = toCheck.count
        for (index, entity) in toCheck.enumerated() {
            if isStopped() { break }
            onProgress(index, total)
            guard let urlString = entity.url else { continue }

            // Only delete on a DEFINITIVE dead link (404/410). A connection failure is usually
            // transient (device offline / DNS hiccup) and must NOT delete the user's bookmark — doing
            // so was silent data loss whenever the device was offline.
            if await checkUrlIsBroken(urlString) {
                Self.logger.warning("Dead bookmark link (404/410 on HEAD and GET). Removing.")
                await store.deleteBookmarks(ids: [entity.id])
                // Keep the shared in-memory index coherent so semantic search / RAG never return the
                // deleted bookmark's vector (mirrors BookmarkRepositoryImpl.deleteBookmarks).
                await vectorIndex?.remove(userId: entity.userId, ids: [entity.id])
                // Best-effort cloud mirror of the deletion; a Firestore failure is logged, not fatal.
                await cloudMirror.deleteBookmarks(ids: [entity.id])

                // NOTE: AI enrichment (summarize / classify / tag) is intentionally NOT run here. It
                // calls the xAI Grok cloud API, so per Curio's privacy model it must only run on a
                // visible screen with the user present — never from background work. Enrichment is
                // triggered from the foreground. This sweep performs offline maintenance only.
            }

            // Pace between requests so a large library can't fire a burst of HEADs.
            try? await Task.sleep(nanoseconds: Self.interRequestDelayMs * 1_000_000)
        }
    }

    /// Returns `true` ONLY for a link confirmed dead by BOTH a HEAD and a confirming GET on
    /// HTTP 404/410. Non-HTTP(S) schemes, private/loopback hosts, and transport errors are treated
    /// as intact (`false`) so local bookmarks or transient network blips never delete user data.
    ///
    /// The GET confirmation exists because some servers/CDNs answer 404 to HEAD while serving
    /// GET normally — deletion is irreversible, so a single ambiguous verdict must not decide it.
    ///
    /// Resilient: never throws — logs + returns `false` on any failure (CONVENTIONS §3).
    private func checkUrlIsBroken(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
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
            if (200..<300).contains(http.statusCode) || http.statusCode == 206 { return false }
            let confirmed = http.statusCode == 404 || http.statusCode == 410
            if !confirmed { return false }
            _ = bytes // stream abandoned; connection closes when the sequence deallocates
            return true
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

    /// Validates that `url` uses `http`/`https`, has a non-empty non-localhost host, and resolves
    /// exclusively to public IP addresses.
    private func isSafePublicURL(_ url: URL) async -> Bool {
        guard let host = Self.normalizedAllowedHost(for: url) else { return false }

        if Self.isIPLiteral(host) {
            return Self.isPublicIPAddress(host)
        }

        let resolvedIPs = await hostResolver(host)
        return !resolvedIPs.isEmpty && resolvedIPs.allSatisfy { Self.isPublicIPAddress($0) }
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

/// Adapts the bookmark cloud mirror to the sweeper's delete-only seam.
struct FirestoreDeleteMirror: LinkSweeper.CloudMirror {
    let mirror: any BookmarkCloudMirror
    func deleteBookmarks(ids: [String]) async {
        await mirror.deleteBookmarks(ids: ids)
    }
}
