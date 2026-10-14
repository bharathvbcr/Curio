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
///   "Definitive-vs-transient deletion"). A redirect into a non-public host is not followed;
/// - deletes ONLY a row that, at delete time, still has the probed URL and is still sweepable
///   (`SweepableRow`, decided in the same store turn as the delete) — it skips one that became curated or re-pointed
///   while the cycle was running;
/// - deletes through the injected `Deleter` — in production the repository, so the local delete,
///   the best-effort cloud delete and the change notification all happen in one place.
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

    private let store: BookmarkStore
    private let deleter: Deleter
    /// Read once per cycle. Production hops to `TokenStore.getUserId` (the store is an actor, so a
    /// synchronous `@Sendable` closure cannot call it). Not cached at init.
    private let currentUserId: @Sendable () async -> String?
    private let defaults: UserDefaults
    private let maxChecksPerCycle: Int
    private let interRequestDelayMs: UInt64
    private let session: URLSession

    private static let logger = Logger(subsystem: "com.curio.app", category: "BookmarkSweeper")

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

    /// Test seam: inject the deleter, the signed-in user, the cursor suite and the session.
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
        interRequestDelayMs: UInt64 = LinkSweeper.defaultInterRequestDelayMs
    ) {
        self.store = store
        self.deleter = deleter
        self.currentUserId = currentUserId
        self.defaults = defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.maxChecksPerCycle = maxChecksPerCycle
        self.interRequestDelayMs = interRequestDelayMs

        // A dedicated session mirroring the sweeper's own short-timeout OkHttpClient (independent of
        // the app's primary/metadata sessions). Checks are cheap; 5s connect + 5s overall.
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.requestTimeout
            config.timeoutIntervalForResource = Self.requestTimeout
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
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
    /// HTTP 404/410. Any transport error (connection refused / unresolved host / offline) is
    /// TRANSIENT and treated as intact (`false`) so a temporary network blip never deletes the
    /// user's bookmark.
    ///
    /// The GET confirmation exists because some servers/CDNs answer 404 to HEAD while serving
    /// GET normally — deletion is irreversible, so a single ambiguous verdict must not decide it.
    ///
    /// Resilient: never throws — logs + returns `false` on any failure (CONVENTIONS §3).
    private func checkUrlIsBroken(_ url: URL) async -> Bool {
        guard await headVerdict(url) == true else { return false }

        // HEAD said 404/410 — confirm with a GET before destroying data.
        var get = URLRequest(url: url)
        get.httpMethod = "GET"
        get.timeoutInterval = Self.requestTimeout
        do {
            // Inspect the status only; the byte stream is dropped without draining, so large
            // bodies transfer nothing meaningful.
            let (bytes, response) = try await session.bytes(for: get, delegate: PublicRedirectGuard())
            guard let http = response as? HTTPURLResponse else { return false }
            _ = bytes // stream abandoned; connection closes when the sequence deallocates
            return http.statusCode == 404 || http.statusCode == 410
        } catch {
            // A failing GET after a dead HEAD is ambiguous — keep the bookmark.
            Self.logger.debug("GET confirmation failed for dead-link check; keeping bookmark.")
            return false
        }
    }

    /// HEAD probe: `true` only for 404/410, `false` for anything else (including transport errors).
    private func headVerdict(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = Self.requestTimeout

        do {
            let (_, response) = try await session.data(for: request, delegate: PublicRedirectGuard())
            guard let http = response as? HTTPURLResponse else { return false }
            let code = http.statusCode
            return code == 404 || code == 410
        } catch {
            // Connection refused / unresolved host / offline are TRANSIENT — treat as intact.
            return false
        }
    }
}

/// Refuses to follow a redirect into a non-public host. The redirect response itself (a 3xx) is then
/// the final answer, which is not 404/410, so a LAN device answering 404 can never condemn a
/// public link.
private final class PublicRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, PublicHostPolicy.isPublicHTTPURL(url) else { return nil }
        return request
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
