import Foundation
import Combine
import os

/// Offline-first single source of truth for bookmarks + Spaces. Direct port of
/// `class BookmarkRepositoryImpl : BookmarkRepository` in `data/repo/BookmarkRepositoryImpl.kt`.
///
/// This is the heaviest data-layer file: reactive streams, the 3-phase X sync (Firebase pull → X
/// paginated fetch → Firebase push), the serialized OAuth refresh, 429 backoff, best-effort cloud
/// mirror, Spaces / Smart-Spaces, source persistence, embeddings, deep analysis, and curation.
///
/// Concurrency model (CONVENTIONS §5, §11; DESIGN §7):
/// - The repository is an **`actor`**. Its isolation replaces the Kotlin `Mutex` (OAuth refresh)
///   and `ConcurrentHashMap` (`cursors`) — both become plain actor-isolated state.
/// - Heavy stores/clients are themselves actors (`BookmarkStore`/`SpaceStore` are `@ModelActor`s,
///   the API clients and `FirebaseSyncManager` are actors), so this actor mostly orchestrates.
/// - Reactive reads (`getBookmarksFlow` / `getSpacesFlow`) are exposed as Combine `AnyPublisher`s
///   backed by per-`userId` `CurrentValueSubject`s that re-emit on every write the repository
///   performs. The repository is the single offline-first writer path (all mutations funnel through
///   it), so a repo-write-driven re-emit faithfully reproduces Room's hot `Flow` re-emission without
///   a separate SwiftData change observer (CONVENTIONS §11).
/// - The fire-and-forget cloud mirror (`mirrorScope` in Kotlin) becomes a tracked tree of detached
///   `Task`s, cancelled in `close()` / `deinit`. A timed-out / failed mirror must never mask a real
///   X error (X-authoritative precedence).
///
/// Fidelity invariants preserved (CONVENTIONS §7, §10, Repository cross-cutting):
/// - merge-bias asymmetry (cloud pull = local wins, cloud only fills blank gaps; X fetch = fresh
///   wins for media/author, and local analysis stays only when the post text is unchanged);
/// - X-authoritative sync precedence (a Firebase-only "success" never masks an X failure);
/// - single-use rotated refresh token (serialize + re-read stored token + persist rotated);
/// - 429 epoch-seconds math in two places (`Int64`, `> 1_000_000` ⇒ absolute else relative,
///   fallback `900`);
/// - per-page durability + cursor resume;
/// - notes / embeddings / incrementReferenceCount / rule application are NOT mirrored to cloud;
/// - rethrow `CancellationError` everywhere a Kotlin `if (e is CancellationException) throw e` sat.
actor BookmarkRepositoryImpl: BookmarkRepository {

    // MARK: - Dependencies

    private let api: XBookmarksApi
    private let store: BookmarkStore
    private let spaceStore: SpaceStore
    private let tokenStore: TokenStore
    private let firebaseSyncManager: any BookmarkCloudMirror
    private let authApi: XAuthApi
    let vectorIndex: VectorIndex

    private static let logger = Logger(subsystem: "com.curio.app", category: "BookmarkRepo")

    // MARK: - Actor-isolated state (replaces Kotlin ConcurrentHashMap / Mutex)

    /// Per-user pagination cursor saved when a sync stops at the page cap so a follow-up "load more"
    /// can resume. Actor isolation replaces the Kotlin `ConcurrentHashMap<String, String>`.
    private var cursors: [String: String] = [:]

    /// Per-user logout generation counter. Bumped by `clearUserData(userId:)` so any in-flight
    /// `syncBookmarks` call that resumes after a network await aborts before writing back to disk.
    private var userEpochs: [String: UInt64] = [:]

    /// Lock guarding the two subject caches. The flow getters are `nonisolated` (a
    /// `CurrentValueSubject`/`AnyPublisher` is not `Sendable` and so cannot cross the actor boundary,
    /// which a non-`nonisolated` requirement would force), so the caches live outside actor isolation
    /// and every access — from `nonisolated` getters and actor-isolated writers alike — goes through
    /// this lock.
    private nonisolated let subjectLock = NSLock()

    /// Reactive bookmark subjects, one per observed `userId`. Re-emit on every repository write.
    private nonisolated(unsafe) var bookmarkSubjects: [String: CurrentValueSubject<[Bookmark], Never>] = [:]

    /// Reactive Space subjects, one per observed `userId`. Re-emit on every repository write.
    private nonisolated(unsafe) var spaceSubjects: [String: CurrentValueSubject<[Space], Never>] = [:]

    /// Tracked detached mirror / delete tasks, cancelled in `close()` / `deinit` (replaces the Kotlin
    /// `mirrorScope` supervisor scope). Keyed by a per-spawn id so each task can remove ITSELF on
    /// completion — `Task` exposes no `isFinished`, so a "filter out finished" sweep can't work and
    /// the map would otherwise grow unbounded (Kotlin's completed `launch` jobs are released by the
    /// runtime).
    private var backgroundTasks: [UUID: Task<Void, Never>] = [:]

    /// `true` once `close()` has run — new mirror tasks are no longer spawned (the Kotlin
    /// `mirrorScope.cancel()` makes subsequent `launch`es no-ops).
    private var isClosed = false

    /// Longest an awaited cloud delete (`deleteBookmarks(ids:awaitingCloud:)`) blocks its caller:
    /// the same bound as every other Firebase call (`Const.firebaseTimeoutMs`).
    static let defaultCloudDeleteTimeoutMs: Int64 = 15_000
    private let cloudDeleteTimeoutMs: Int64

    // MARK: - Constants (companion object)

    private enum Const {
        /// X API allows up to 100 bookmarks per page (default of 10 was the "only 10 fetched" bug).
        static let xPageSize = 100
        /// Safety cap so a single sync can't loop forever or blow the X rate-limit window.
        static let maxPagesPerSync = 10
        /// 429 backoff retry ceiling.
        static let maxRateLimitRetries = 3
        static let rateLimitBackoffBaseMs: Int64 = 1_000
        static let rateLimitMaxWaitMs: Int64 = 30_000
        /// Firebase (mock backend in this build) call bound — never blocks the X sync.
        static let firebaseTimeoutMs: Int64 = 15_000
        /// Prefix for IDs of manually-added bookmarks (not from the X API).
        static let manualBookmarkPrefix = SweepableRow.manualIdPrefix
        /// Prefix for IDs of user-created Spaces.
        static let spaceIdPrefix = "space_"
        /// Maximum characters in the extracted title snippet.
        static let titleSnippetLimit = 50
    }

    // MARK: - Init / teardown

    init(
        api: XBookmarksApi,
        store: BookmarkStore,
        spaceStore: SpaceStore,
        tokenStore: TokenStore,
        firebaseSyncManager: any BookmarkCloudMirror,
        authApi: XAuthApi,
        vectorIndex: VectorIndex? = nil,
        cloudDeleteTimeoutMs: Int64 = BookmarkRepositoryImpl.defaultCloudDeleteTimeoutMs
    ) {
        self.cloudDeleteTimeoutMs = cloudDeleteTimeoutMs
        self.api = api
        self.store = store
        self.spaceStore = spaceStore
        self.tokenStore = tokenStore
        self.firebaseSyncManager = firebaseSyncManager
        self.authApi = authApi
        self.vectorIndex = vectorIndex ?? VectorIndex(store: store)
    }

    deinit {
        for task in backgroundTasks.values { task.cancel() }
    }

    /// Cancels the background mirror tasks and clears the in-memory vector index. Must be called
    /// when the repository is no longer needed (e.g. from `AppEnvironment.close()`) to avoid
    /// leaking detached work or cached vectors. Port of Kotlin `close()` (`mirrorScope.cancel()`).
    func close() async {
        isClosed = true
        for task in backgroundTasks.values { task.cancel() }
        backgroundTasks.removeAll()
        await vectorIndex.clearAll()
    }

    // MARK: - Reads / streams

    nonisolated func getBookmarksFlow(userId: String) -> AnyPublisher<[Bookmark], Never> {
        bookmarkSubject(for: userId).eraseToAnyPublisher()
    }

    func getBookmarkById(id: String) async -> Bookmark? {
        await store.getBookmarkById(id: id)
    }

    func getBookmarkById(id: String, userId: String) async -> Bookmark? {
        await store.getBookmarkById(id: id, userId: userId)
    }

    /// Searches across text/title/summary/OCR for `userId`. Blank query ⇒ all bookmarks newest-first
    /// (the store treats blank as "all", matching the Kotlin `if (query.isBlank()) getBookmarks else
    /// search`). Plain `suspend` (no `Result`) ⇒ `async` (no throws).
    func searchBookmarks(userId: String, query: String) async -> [Bookmark] {
        // The Kotlin impl branched on `query.isBlank()`; `BookmarkStore.search` already returns all
        // rows for a blank query, but we keep the explicit branch for byte-identical behavior on a
        // whitespace-only query (which `isEmpty` would NOT treat as blank).
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return await store.getBookmarks(userId: userId)
        }
        return await store.search(userId: userId, query: query)
    }

    // MARK: - Sync / clear

    /// 3-phase X sync. Throws `RateLimitError` on 429 (the only typed failure surfaced here). The
    /// Kotlin `Result<Unit>` collapses to `async throws` (no return) per CONVENTIONS §3.
    ///
    /// **Single-flight per `(userId, fetchNextPage)`**: overlapping identical requests (pull to
    /// refresh + launch sync + foreground sync) share ONE run and its outcome instead of paging
    /// the X API, merging and pushing to the cloud several times concurrently (each extra run costs
    /// rate-limit budget and interleaves its page cursor writes with the others'). The run is
    /// unstructured: cancelling the request that started it cancels the run; a caller that only
    /// joined waits for the run to end and then reports its own cancellation. A joiner that was
    /// NOT cancelled but sees the run end in `CancellationError` (its starter gave up) must not
    /// inherit that cancellation and silently get no sync: it loops and starts a fresh run, which
    /// it then owns (or joins one another waiter started first). Re-running costs one extra run
    /// only when the starter was cancelled, and each pass needs a new external cancellation to
    /// repeat, so the loop is bounded. The alternative — cancelling the shared run only when its
    /// last waiter leaves — would need waiter counting and would let a cancelled starter's own
    /// call keep running to completion; re-running keeps the rule "cancel means stop" local.
    func syncBookmarks(userId: String, fetchNextPage: Bool) async throws {
        var key = syncKey(userId: userId, fetchNextPage: fetchNextPage)
        while let running = inFlightSyncs[key] {
            do {
                try await running.value
            } catch is CancellationError {
                // Our own cancellation is reported; the starter's is not ours to inherit.
                try Task.checkCancellation()
                key = syncKey(userId: userId, fetchNextPage: fetchNextPage)
                continue
            }
            try Task.checkCancellation()
            return
        }
        // The task is registered before this method first suspends, and its body can only start on
        // this actor after that, so the self-removal in `finishSync` always follows the insert.
        let runKey = key
        let run = Task {
            do {
                try await self.performSync(
                    userId: userId, fetchNextPage: fetchNextPage, syncEpoch: runKey.epoch
                )
            } catch {
                self.finishSync(runKey)
                throw error
            }
            self.finishSync(runKey)
        }
        inFlightSyncs[runKey] = run
        try await withTaskCancellationHandler {
            try await run.value
        } onCancel: {
            run.cancel()
        }
        try Task.checkCancellation()
    }

    /// `epoch` is part of the key so a sync requested after a logout and re-login never joins a run
    /// that started before the wipe: that run stops at its next `isSyncStillActive` check without
    /// having synced anything for the new session.
    private struct SyncKey: Hashable {
        let userId: String
        let fetchNextPage: Bool
        let epoch: UInt64
    }

    private func syncKey(userId: String, fetchNextPage: Bool) -> SyncKey {
        SyncKey(userId: userId, fetchNextPage: fetchNextPage, epoch: userEpochs[userId, default: 0])
    }

    /// The sync run currently executing for each key. Cleared by the run itself, before it
    /// completes, so a request arriving after completion always starts a fresh run.
    private var inFlightSyncs: [SyncKey: Task<Void, Error>] = [:]

    private func finishSync(_ key: SyncKey) {
        inFlightSyncs[key] = nil
    }

    private func performSync(userId: String, fetchNextPage: Bool, syncEpoch: UInt64) async throws {
        var firebaseSyncSuccess = false
        var xSyncSuccess = false
        var lastError: Error?
        // X is the source of truth; Firebase is a best-effort mirror. Track the X failure separately
        // so a Firebase pull that merely timed out can't mask a real X sync error and report a false
        // "success" to the user.
        var xSyncError: Error?

        // 1. Firebase pull (bounded — a hung Firestore call must not block the X sync).
        //    `pullBookmarks` is resilient/non-throwing; the local merge (store read + write) can
        //    throw and then sets `lastError` without touching the rows, as in the Kotlin catch.
        //    The wrapper's `nil` distinctly signals *timeout* (mirrors `cloudBookmarks == null`); a
        //    successful-but-empty pull is `[]`.
        let cloudBookmarks: [Bookmark]? = try await withTimeout(Const.firebaseTimeoutMs) {
            await self.firebaseSyncManager.pullBookmarks(userId: userId)
        }
        guard try await isSyncStillActive(userId: userId, epoch: syncEpoch) else { return }
        if cloudBookmarks == nil {
            Self.logger.warning("Firebase pull timed out after \(Const.firebaseTimeoutMs)ms; continuing with X sync")
            firebaseSyncSuccess = true
        } else if let pulled = cloudBookmarks, !pulled.isEmpty {
            // Spaces are not mirrored, so a pulled spaceId can name a Space this device has never
            // seen (fresh install, another device's user Space). Adopting it would orphan the row —
            // in no Space, yet skipped by every unfiled-only filer — so only a Space that exists
            // here for this user is kept; anything else arrives unfiled. (Rows that already exist
            // locally keep their own spaceId in `mergeCloudPull`, so this only decides cloud-only
            // inserts.) Mirrors Android's `knownSpaceIds` filter.
            let knownSpaceIds = Set(await spaceStore.getSpacesDirect(userId: userId).map(\.id))
            let cloud = pulled.map { cb in
                guard let spaceId = cb.spaceId, !knownSpaceIds.contains(spaceId) else { return cb }
                return cb.withSpaceId(nil)
            }
            guard try await isSyncStillActive(userId: userId, epoch: syncEpoch) else { return }
            do {
                // Read, merge and write in ONE store turn: a local edit landing between a separate
                // read and write would be overwritten by a row built from the pre-edit copy. A failed
                // read throws instead of looking like "no local rows" — otherwise the cloud copy
                // would be inserted over everything the read could not see.
                try await store.mergeUpsert(ids: cloud.map { $0.id }) { existingById in
                    Self.mergeCloudPull(existingById: existingById, fresh: cloud, userId: userId)
                }
                firebaseSyncSuccess = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.logger.error("Cloud pull merge failed; local rows left untouched: \(error.localizedDescription)")
                lastError = error
            }
        } else {
            firebaseSyncSuccess = true
        }

        // 2. X Bookmarks API — paginate through ALL pages (follow meta.next_token until exhausted or
        //    the per-sync page cap), pulling up to X_PAGE_SIZE per request.
        do {
            let initialToken = await tokenStore.getAccessToken()
            if let initialToken {
                // A full sync starts from the beginning; "load more" resumes from the saved cursor.
                var paginationToken: String? = fetchNextPage ? cursors[userId] : nil
                if fetchNextPage && paginationToken == nil {
                    // Nothing left to page through.
                    xSyncSuccess = true
                } else {
                    var currentToken = initialToken
                    var pagesFetched = 0
                    var totalFetched = 0
                    repeat {
                        // Fetch a page, transparently refreshing an expired access token on 401. The
                        // refreshed token carries to later pages.
                        let page = try await getBookmarksWithAuthRetry(
                            accessToken: currentToken,
                            userId: userId,
                            paginationToken: paginationToken
                        )
                        currentToken = page.accessToken
                        let response = page.response

                        // includes-join lookups: media_key -> media, author_id -> user.
                        let mediaByKey = Dictionary(
                            (response.includes?.media ?? []).map { ($0.mediaKey, $0) },
                            uniquingKeysWith: { a, _ in a }
                        )
                        let usersById = Dictionary(
                            (response.includes?.users ?? []).map { ($0.id, $0) },
                            uniquingKeysWith: { a, _ in a }
                        )

                        let entities: [Bookmark] = (response.data ?? []).map { dto in
                            // A present-but-malformed timestamp falls back to now (not 1970).
                            let epochMs = dto.createdAt.flatMap { Self.parseRfc3339ToEpoch($0) }
                                ?? Self.nowMillis()
                            // Prefer the long-form note_tweet body over the truncated `text`.
                            let bodyText: String = {
                                if let nt = dto.noteTweet?.text, !nt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    return nt
                                }
                                return dto.text
                            }()
                            // Prefer the API's expanded (de-t.co'd) URL; fall back to a regex scan.
                            let expandedUrl = dto.entities?.urls?
                                .lazy
                                .compactMap { u -> String? in
                                    guard let e = u.expandedUrl,
                                          !e.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                                    return e
                                }
                                .first
                            let urlAndTitle = extractUrlAndTitle(bodyText)
                            let imageUrl: String? = dto.attachments?.mediaKeys?
                                .lazy
                                .compactMap { key -> String? in
                                    guard let media = mediaByKey[key] else { return nil }
                                    return media.url ?? media.previewImageUrl
                                }
                                .first
                            let altText: String? = dto.attachments?.mediaKeys?
                                .lazy
                                .compactMap { key -> String? in
                                    guard let a = mediaByKey[key]?.altText,
                                          !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                                    return a
                                }
                                .first
                            let author = dto.authorId.flatMap { usersById[$0] }
                            return Bookmark(
                                id: dto.id,
                                text: bodyText,
                                createdAt: epochMs,
                                userId: userId,
                                title: urlAndTitle.title,
                                url: expandedUrl ?? urlAndTitle.url,
                                imageUrl: imageUrl,
                                authorName: author?.name,
                                authorUsername: author?.username,
                                imageAltText: altText
                            )
                        }

                        let loadingOlder = fetchNextPage || pagesFetched > 0
                        // Persist each page as it arrives so partial progress survives a later
                        // rate-limit or network error mid-pagination. Read, merge and write happen
                        // in one store turn (see the cloud-pull merge above).
                        guard try await isSyncStillActive(userId: userId, epoch: syncEpoch) else { return }
                        let outcome = try await store.mergeUpsertOutcome(
                            ids: entities.map { $0.id },
                            savedAtExtremesFor: userId,
                            dropEmbeddingOnTextChange: true
                        ) { existingById, extremes in
                            let assigned = SavedAtAssigner.assign(
                                orderedIds: entities.map(\.id),
                                existingSavedAt: Self.savedAtLookup(existingById: existingById, extremes: extremes),
                                now: Self.nowMillis(),
                                loadingOlder: loadingOlder
                            )
                            // X fetch: fresh wins for media/author. Analysis stays only when the
                            // post text is unchanged; curation, source, OCR, and savedAt stay.
                            return entities.map { entity -> Bookmark in
                                let fresh = entity.withSavedAt(assigned[entity.id] ?? entity.savedAt)
                                guard let existing = existingById[fresh.id] else { return fresh }
                                return Self.mergeXFetch(fresh: fresh, existing: existing)
                            }
                        }
                        // A changed post text dropped the stored vector; the in-memory copy goes too.
                        await vectorIndex.remove(userId: userId, ids: outcome.droppedEmbeddingIds)
                        let merged = outcome.written
                        totalFetched += merged.count
                        pagesFetched += 1

                        paginationToken = response.meta?.nextToken
                    } while paginationToken != nil && pagesFetched < Const.maxPagesPerSync

                    // Save the cursor if we stopped at the page cap so a follow-up sync can resume;
                    // clear it once we've reached the end.
                    guard try await isSyncStillActive(userId: userId, epoch: syncEpoch) else { return }
                    if let token = paginationToken {
                        cursors[userId] = token
                    } else {
                        cursors.removeValue(forKey: userId)
                    }

                    Self.logger.debug("X sync fetched \(totalFetched) bookmarks across \(pagesFetched) page(s)")
                    xSyncSuccess = true
                }
            } else {
                xSyncSuccess = true
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError {
            if let status = error.statusCode {
                Self.logger.error("HTTP \(status) on X API")
                if status == 429 {
                    let secondsLeft = Self.rateLimitSecondsFromHeader(error.headers["x-rate-limit-reset"])
                    // The 429 path notifies subscribers of any per-page durability writes already
                    // made before throwing the typed rate-limit signal.
                    notifyChange(userId: userId)
                    throw RateLimitError(resetTimeSeconds: secondsLeft)
                }
            }
            lastError = error
            xSyncError = error
        } catch {
            Self.logger.error("X API sync error: \(error.localizedDescription)")
            lastError = error
            xSyncError = error
        }

        // 3. Firebase push (bounded for the same reason as the pull). The store read and the resilient
        //    (non-throwing) `pushBookmarks` cannot throw, so the Kotlin try/catch collapses to a plain
        //    sequence here — a cooperative cancellation surfaces through the `await`s. The `withTimeout`
        //    bound returns `nil` on timeout (swallowed, matching `withTimeoutOrNull`).
        guard try await isSyncStillActive(userId: userId, epoch: syncEpoch) else { return }
        let local = await store.getBookmarksByUserDirect(userId: userId)
        if !local.isEmpty {
            _ = try await withTimeout(Const.firebaseTimeoutMs) {
                await self.firebaseSyncManager.pushBookmarks(userId: userId, bookmarks: local)
                return ()
            }
        }

        // Re-emit the merged library after a sync so subscribers refresh.
        guard try await isSyncStillActive(userId: userId, epoch: syncEpoch) else { return }
        notifyChange(userId: userId)

        // Result resolution (X-authoritative precedence).
        if xSyncSuccess {
            return
        } else if let xSyncError {
            // X is authoritative: if it failed, surface that even if the cloud mirror "succeeded".
            throw xSyncError
        } else if firebaseSyncSuccess {
            return
        } else {
            throw lastError ?? SyncError.failed
        }
    }

    func clearAll(userId: String) async {
        guard await persist("clearBookmarks", { try await store.clearBookmarks(userId: userId) }) else { return }
        await vectorIndex.clear(userId: userId)
        cursors.removeValue(forKey: userId)
        notifyChange(userId: userId)
    }

    /// Cancels in-flight sync/cloud-mirror work and wipes all local bookmarks, spaces, and
    /// pagination cursors for `userId`. Unlike `close()`, keeps the repository usable for a
    /// subsequent sign-in in the same process.
    func clearUserData(userId: String) async {
        userEpochs[userId, default: 0] &+= 1
        for task in backgroundTasks.values { task.cancel() }
        backgroundTasks.removeAll()
        // A failed wipe is logged; the rest of the cleanup still runs.
        _ = await persist("clearUserData", { try await store.clearBookmarks(userId: userId) })
        await vectorIndex.clear(userId: userId)
        await spaceStore.clearSpaces(userId: userId)
        cursors.removeValue(forKey: userId)
        notifyChange(userId: userId)
        notifySpaceChange(userId: userId)
    }

    /// Whether a sync that started in `epoch` may still write for `userId`: no logout since, and
    /// `userId` is still the signed-in account. Throws `CancellationError` when the run itself was
    /// cancelled, so a joiner of a cancelled run can tell "stopped" from "nothing left to do". The
    /// epoch is checked after the token read, which suspends.
    private func isSyncStillActive(userId: String, epoch: UInt64) async throws -> Bool {
        let signedInUser = await tokenStore.getUserId()
        try Task.checkCancellation()
        return signedInUser == userId && userEpochs[userId, default: 0] == epoch
    }

    // MARK: - Analysis / OCR

    func updateAnalysisAndTags(
        id: String,
        summary: String?,
        category: String?,
        tags: [String],
        entities: String?
    ) async {
        let encodedTags = TagCodec.encode(tags)
        guard await persist("updateAnalysis", {
            try await store.updateAnalysis(
                id: id, summary: summary, tags: encodedTags, category: category,
                isAnalyzed: true, entities: entities
            )
        }) else { return }
        mirrorToCloud(id)
        notifyChange(forBookmarkId: id)
    }

    func updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Bool) async {
        guard await persist("updateOcr", { try await store.updateOcr(id: id, ocrText: ocrText, isOcrScheduled: isOcrScheduled) }) else { return }
        mirrorToCloud(id)
        notifyChange(forBookmarkId: id)
    }

    // MARK: - CRUD

    /// Manually adds a bookmark (assigns a `manual_<uuid>` id). Throws on failure (collapses Kotlin
    /// `Result<Bookmark>`).
    func addBookmark(userId: String, text: String) async throws -> Bookmark {
        do {
            let urlAndTitle = extractUrlAndTitle(text)
            let now = Self.nowMillis()
            let bookmark = Bookmark(
                id: "\(Const.manualBookmarkPrefix)\(UUID().uuidString)",
                text: text,
                createdAt: now,
                userId: userId,
                title: urlAndTitle.title,
                url: urlAndTitle.url,
                savedAt: now
            )
            try await store.insertBookmarks([bookmark])
            // Mirror fire-and-forget: the local insert already succeeded; a blocking inline push
            // would hang the add whenever Firestore is slow/unreachable (offline).
            mirrorToCloud(bookmark.id)
            notifyChange(userId: userId)
            return bookmark
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.error("Failed to add bookmark: \(error.localizedDescription)")
            throw error
        }
    }

    func deleteBookmarks(ids: [String]) async {
        await deleteBookmarks(ids: ids, awaitingCloud: false)
    }

    func deleteBookmarks(ids: [String], awaitingCloud: Bool) async {
        guard !ids.isEmpty else { return }
        // Resolve existing bookmark IDs and their owning userIds BEFORE the local delete using a
        // lightweight projection query so we avoid hydrating full text/OCR/summary columns. A failed
        // read must not look like "already gone": the cloud delete would be skipped for rows the
        // local delete then removes, and the next pull would bring them back.
        let userIdsByBookmarkId: [String: String]
        do {
            userIdsByBookmarkId = try await store.getUserIdsByBookmarkIds(ids: ids)
        } catch {
            Self.logger.error("Delete aborted; could not read the rows: \(error.localizedDescription)")
            return
        }
        let resolvedIds = Array(userIdsByBookmarkId.keys)
        let affectedUsers = Set(userIdsByBookmarkId.values)
        guard await persist("deleteBookmarks", { try await store.deleteBookmarks(ids: ids) }) else { return }
        // Keep the in-memory VectorIndex coherent: remove per owning user where resolved, and
        // fall back to a cross-user removal for any IDs whose owner couldn't be resolved.
        var idsByUser: [String: [String]] = [:]
        for (bookmarkId, userId) in userIdsByBookmarkId {
            idsByUser[userId, default: []].append(bookmarkId)
        }
        for (userId, userIds) in idsByUser {
            await vectorIndex.remove(userId: userId, ids: userIds)
        }
        let unresolvedIds = ids.filter { userIdsByBookmarkId[$0] == nil }
        if !unresolvedIds.isEmpty {
            await vectorIndex.remove(ids: unresolvedIds)
        }
        // Fire-and-forget cloud delete — never block the local delete on a slow/unreachable Firestore.
        // FirebaseSyncManager.deleteBookmarks(ids:) already chunks into 500-document Firestore batches.
        var cloud: Task<Void, Never>?
        if !resolvedIds.isEmpty {
            cloud = spawnBackground { [firebaseSyncManager] in
                await firebaseSyncManager.deleteBookmarks(ids: resolvedIds)
            }
        }
        for user in affectedUsers { notifyChange(userId: user) }
        if awaitingCloud { await awaitCloudDelete(cloud) }
    }

    /// Port of `BookmarkDao.deleteIfStillSweepable` (`BookmarkDao.kt:127`) + the sweeper's cloud
    /// delete (`BookmarkLinkSweeper.kt:89`): the local delete is conditional and atomic; only a row
    /// that was actually removed is cloud-deleted and announced.
    func deleteIfStillSweepable(id: String, url: String, userId: String, awaitingCloud: Bool) async -> Bool {
        var removed: Bookmark?
        guard await persist("deleteIfStillSweepable", {
            removed = try await store.deleteIfStillSweepable(id: id, url: url, userId: userId)
        }), let removed else { return false }
        await vectorIndex.remove(userId: removed.userId, ids: [removed.id])
        let cloud = spawnBackground { [firebaseSyncManager] in
            await firebaseSyncManager.deleteBookmarks(ids: [removed.id])
        }
        notifyChange(userId: removed.userId)
        if awaitingCloud { await awaitCloudDelete(cloud) }
        return true
    }

    /// Waits for a spawned cloud delete, bounded: Firestore's write completion is documented not to
    /// fire offline, so an unbounded wait would hold a BGTask open until the system kills it.
    /// A timeout leaves the delete running in the background (it is tracked and cancelled on `close()`).
    private func awaitCloudDelete(_ cloud: Task<Void, Never>?) async {
        guard let cloud else { return }
        do {
            if try await withTimeout(cloudDeleteTimeoutMs, { await cloud.value }) == nil {
                Self.logger.warning("Cloud delete still pending after \(self.cloudDeleteTimeoutMs)ms; continuing")
            }
        } catch {
            Self.logger.debug("Cloud delete wait cancelled")
        }
    }

    func updateCategoryForIds(ids: [String], category: String) async {
        guard await persist("updateCategoryForIds", { try await store.updateCategoryForIds(ids: ids, category: category) }) else { return }
        for id in ids { mirrorToCloud(id) }
        notifyChange(forBookmarkIds: ids)
    }

    func updateCreatedAt(id: String, createdAt: Int64) async {
        guard await persist("updateCreatedAt", { try await store.updateCreatedAt(id: id, createdAt: createdAt) }) else { return }
        mirrorToCloud(id)
        notifyChange(forBookmarkId: id)
    }

    /// Atomically swaps two bookmarks' date-added position (`savedAt`) inside a single DB transaction (the store
    /// performs both mutations then exactly one `save()` — TOCTOU guarantee preserved).
    func swapAddedAt(id1: String, ts1: Int64, id2: String, ts2: Int64) async {
        guard await persist("swapAddedAt", { try await store.swapAddedAt(id1: id1, ts1: ts1, id2: id2, ts2: ts2) }) else { return }
        mirrorToCloud(id1)
        mirrorToCloud(id2)
        notifyChange(forBookmarkIds: [id1, id2])
    }

    // MARK: - Phase 8 — source resolution

    func updateSourceInfo(
        id: String,
        sourceType: SourceType?,
        sourceId: String?,
        sourceTitle: String?,
        sourceAuthors: String?,
        sourceAbstract: String?,
        sourceExtra: String?,
        referenceCount: Int
    ) async {
        guard await persist("updateSourceInfo", {
            try await store.updateSourceInfo(
                id: id,
                sourceType: sourceType?.rawValue,
                sourceId: sourceId,
                sourceTitle: sourceTitle,
                sourceAuthors: sourceAuthors,
                sourceAbstract: sourceAbstract,
                sourceExtra: sourceExtra,
                referenceCount: referenceCount
            )
        }) else { return }
        mirrorToCloud(id)
        notifyChange(forBookmarkId: id)
    }

    /// Increments the reference count for every row sharing `sourceId` for `userId`. NOT mirrored to
    /// cloud (matches Kotlin — no `mirrorToCloud` call).
    func incrementReferenceCount(sourceId: String, userId: String) async {
        guard await persist("incrementReferenceCount", { try await store.incrementReferenceCount(sourceId: sourceId, userId: userId) }) else { return }
        notifyChange(userId: userId)
    }

    /// Collapses duplicate bookmarks that resolved to the same primary source into the oldest one
    /// (`createdAt`, then `id`), folding the dropped rows' curation into it via `BookmarkMerge`.
    /// Read, fold and delete are ONE store turn and one save (`BookmarkStore.foldBySource`), so an
    /// edit made while the library is being folded is never overwritten by a stale copy. Rows with a
    /// blank `sourceId` have no source and are skipped. Port of Android `deduplicateBySource`.
    func deduplicateBySource(userId: String) async {
        var applied = BookmarkFoldPlan.empty
        guard await persist("deduplicateBySource", {
            applied = try await store.foldBySource(userId: userId, plan: BookmarkMerge.planSourceFold)
        }) else { return }
        await vectorIndex.remove(userId: userId, ids: applied.dropIds)
        mirrorFold(applied)
        if !applied.keepers.isEmpty {
            Self.logger.debug("Deduped \(applied.keepers.count) source group(s), dropped \(applied.dropIds.count) row(s)")
            notifyChange(userId: userId)
        }
    }

    /// `keeperId` absorbs `duplicateIds` (rows of another user are never folded). Read, fold and
    /// delete are ONE store turn and one save (`BookmarkStore.foldByIds`): a failure between two
    /// saves would leave the folded curation on the keeper AND the duplicates alive, and a retry
    /// would fold the same notes in twice; rows read in an earlier turn would lose an interleaved edit.
    func mergeDuplicates(keeperId: String, duplicateIds: [String]) async -> Bookmark? {
        let others = duplicateIds.filter { $0 != keeperId }
        guard !others.isEmpty else { return await store.getBookmarkById(id: keeperId) }
        var applied = BookmarkFoldPlan.empty
        guard await persist("mergeDuplicates", {
            applied = try await store.foldByIds(
                keeperId: keeperId, duplicateIds: others,
                plan: { BookmarkMerge.planPairFold(keeperId: keeperId, rows: $0) }
            )
        }) else { return nil }
        await vectorIndex.remove(ids: applied.dropIds)
        mirrorFold(applied)
        guard let merged = applied.keepers.first else { return await store.getBookmarkById(id: keeperId) }
        notifyChange(userId: merged.userId)
        return merged
    }

    /// Tells the cloud mirror what a committed fold did, or the next pull resurrects the dropped
    /// rows and overwrites the keepers' merged curation: keepers re-pushed, dropped documents
    /// deleted. Same fire-and-forget mechanism as `deleteBookmarks` / `mirrorToCloud`: never block
    /// the local merge on Firestore.
    private func mirrorFold(_ plan: BookmarkFoldPlan) {
        guard !plan.dropIds.isEmpty else { return }
        let dropped = plan.dropIds
        spawnBackground { [firebaseSyncManager] in
            await firebaseSyncManager.deleteBookmarks(ids: dropped)
        }
        for keeper in plan.keepers { mirrorToCloud(keeper.id) }
    }

    func restoreBookmarks(_ bookmarks: [Bookmark], embeddings: [String: Data]) async {
        guard !bookmarks.isEmpty else { return }
        guard await persist("restoreBookmarks", { try await store.insertBookmarks(bookmarks) }) else { return }
        // Undo must re-publish what it brings back: the delete / merge it reverses was mirrored.
        for id in Set(bookmarks.map(\.id)) { mirrorToCloud(id) }
        let updates = embeddings.map { ($0.key, $0.value) }
        await updateEmbeddings(updates: updates)
        var users = Set(bookmarks.map(\.userId))
        for id in embeddings.keys {
            if let row = await store.getBookmarkById(id: id) { users.insert(row.userId) }
        }
        for user in users { notifyChange(userId: user) }
    }

    func embedding(for id: String) async -> Data? {
        await store.embedding(id: id)
    }

    // MARK: - Phase 10 — embeddings

    /// NOT mirrored to cloud (matches Kotlin — embeddings stay on-device).
    func updateEmbedding(id: String, embedding: Data) async {
        guard await persist("updateEmbedding", { try await store.updateEmbedding(id: id, embedding: embedding) }) else { return }
        await indexEmbeddings([(id, embedding)])
    }

    /// Bulk-write embeddings in a single store transaction (exactly one `save()`). NOT mirrored.
    func updateEmbeddings(updates: [(String, Data)]) async {
        guard !updates.isEmpty else { return }
        guard await persist("updateEmbeddings", { try await store.updateEmbeddings(updates: updates) }) else { return }
        await indexEmbeddings(updates)
    }

    /// Carries just-stored vectors into the in-memory `VectorIndex`, per owning user. Uses the
    /// lightweight (id, userId) projection to avoid hydrating full bookmark columns. If the owners
    /// cannot be read, the whole cache is dropped: the next query reloads it from the store.
    private func indexEmbeddings(_ updates: [(String, Data)]) async {
        guard let userById = try? await store.getUserIdsByBookmarkIds(ids: updates.map { $0.0 }) else {
            await vectorIndex.clearAll()
            return
        }
        var grouped: [String: [(String, Data)]] = [:]
        var unknownIds: [String] = []
        for (id, data) in updates {
            if let userId = userById[id] {
                grouped[userId, default: []].append((id, data))
            } else {
                unknownIds.append(id)
            }
        }
        for (userId, userUpdates) in grouped {
            await vectorIndex.upsertBatch(userId: userId, updates: userUpdates)
        }
        if !unknownIds.isEmpty {
            await vectorIndex.remove(ids: unknownIds)
        }
    }

    func getBookmarksWithEmbeddings(userId: String) async -> [(String, Data)] {
        let rows = await store.getIdsAndEmbeddings(userId: userId)
        return rows.compactMap { row in
            guard let bytes = row.embedding else { return nil }
            return (row.id, bytes)
        }
    }

    nonisolated func semanticTopK(
        userId: String,
        query: [Float],
        k: Int,
        minSimilarity: Float
    ) async throws -> [String] {
        try await vectorIndex.topK(
            userId: userId,
            query: query,
            k: k,
            minSimilarity: minSimilarity
        )
    }

    nonisolated func semanticTopKScored(
        userId: String,
        query: [Float],
        k: Int,
        minSimilarity: Float
    ) async throws -> [VectorMatch] {
        try await vectorIndex.topKScored(
            userId: userId,
            query: query,
            k: k,
            minSimilarity: minSimilarity
        )
    }

    nonisolated func hasIndexedEmbeddings(userId: String) async throws -> Bool {
        try await vectorIndex.hasEmbeddings(userId: userId)
    }

    func getUnembeddedAnalyzed(userId: String) async -> [Bookmark] {
        await store.getUnembedded(userId: userId)
    }

    func getAllUnembedded(userId: String) async -> [Bookmark] {
        await store.getAllUnembedded(userId: userId)
    }

    func clearAllEmbeddings() async {
        guard await persist("clearAllEmbeddings", { try await store.clearAllEmbeddings() }) else { return }
        await vectorIndex.clearAll()
    }

    // MARK: - Phase 9 — deep analysis

    func updateDeepSummary(id: String, deepSummary: String) async {
        guard await persist("updateDeepSummary", { try await store.updateDeepSummary(id: id, deepSummary: deepSummary, isDeepAnalyzed: true) }) else { return }
        mirrorToCloud(id)
        notifyChange(forBookmarkId: id)
    }

    // MARK: - Phase 12 — personal curation

    func setFavorite(id: String, isFavorite: Bool) async {
        await setFavorite(ids: [id], isFavorite: isFavorite)
    }

    func setFavorite(id: String, userId: String, isFavorite: Bool) async {
        var updated = false
        guard await persist("updateFavorite", {
            updated = try await store.updateFavorite(id: id, userId: userId, isFavorite: isFavorite)
        }), updated else { return }
        mirrorToCloud(id, expectedUserId: userId)
        notifyChange(userId: userId)
    }

    func setSavedForLater(id: String, isSavedForLater: Bool) async {
        await setSavedForLater(ids: [id], isSavedForLater: isSavedForLater)
    }

    func setFavorite(ids: [String], isFavorite: Bool) async {
        let targets = Array(Set(ids))
        guard !targets.isEmpty else { return }
        guard await persist("updateFavorite", { try await store.updateFavorite(ids: targets, isFavorite: isFavorite) }) else { return }
        for id in targets { mirrorToCloud(id) }
        notifyChange(forBookmarkIds: targets)
    }

    func setSavedForLater(ids: [String], isSavedForLater: Bool) async {
        let targets = Array(Set(ids))
        guard !targets.isEmpty else { return }
        guard await persist("updateSavedForLater", { try await store.updateSavedForLater(ids: targets, isSavedForLater: isSavedForLater) }) else { return }
        for id in targets { mirrorToCloud(id) }
        notifyChange(forBookmarkIds: targets)
    }

    /// Sets (or clears, when nil/blank) the user's personal note. Local-only — intentionally NOT
    /// mirrored to cloud.
    func updateNotes(id: String, notes: String?) async {
        // Blank in → cleared (nil) so an empty editor removes the note rather than storing "".
        let trimmed = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        guard await persist("updateNotes", { try await store.updateNotes(id: id, notes: normalized) }) else { return }
        notifyChange(forBookmarkId: id)
    }

    func updateNotes(id: String, userId: String, notes: String?) async {
        let trimmed = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        var updated = false
        guard await persist("updateNotes", {
            updated = try await store.updateNotes(id: id, userId: userId, notes: normalized)
        }), updated else { return }
        notifyChange(userId: userId)
    }

    // MARK: - Spaces

    nonisolated func getSpacesFlow(userId: String) -> AnyPublisher<[Space], Never> {
        spaceSubject(for: userId).eraseToAnyPublisher()
    }

    func createSpace(
        userId: String,
        name: String,
        color: Int64,
        icon: String,
        description: String,
        rules: SpaceRules,
        isPinned: Bool
    ) async -> Space {
        let space = Space(
            id: "\(Const.spaceIdPrefix)\(UUID().uuidString)",
            userId: userId,
            name: name,
            color: color,
            icon: icon,
            createdAt: Self.nowMillis(),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            isPinned: isPinned,
            // New Spaces sort newest-first by default (sortIndex 0); pinning/manual order layer on top.
            sortIndex: 0,
            rules: rules
        )
        await spaceStore.upsertSpace(space)
        notifySpaceChange(userId: userId)
        return space
    }

    func updateSpace(
        id: String,
        name: String,
        color: Int64,
        icon: String,
        description: String,
        rules: SpaceRules,
        isPinned: Bool
    ) async {
        guard let existing = await spaceStore.getSpaceById(id: id) else { return }
        let updated = Space(
            id: existing.id,
            userId: existing.userId,
            name: name,
            color: color,
            icon: icon,
            createdAt: existing.createdAt,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            isPinned: isPinned,
            sortIndex: existing.sortIndex,
            rules: rules
        )
        await spaceStore.upsertSpace(updated)
        notifySpaceChange(userId: existing.userId)
    }

    func reorderSpaces(ids: [String]) async {
        let unique = ids.reduce(into: [String]()) { list, id in
            if !list.contains(id) { list.append(id) }
        }
        guard !unique.isEmpty else { return }
        var touchedUsers = Set<String>()
        var pairs: [(String, Int)] = []
        for (index, id) in unique.enumerated() {
            if let space = await spaceStore.getSpaceById(id: id) {
                touchedUsers.insert(space.userId)
                pairs.append((id, index))
            }
        }
        await spaceStore.setSortIndexes(pairs)
        for user in touchedUsers { notifySpaceChange(userId: user) }
    }

    /// Deletes a Space. NO FK cascade — membership is manually nulled first so no bookmark points at
    /// a removed Space (CONVENTIONS §6).
    func deleteSpace(id: String) async {
        // Resolve owner BEFORE deletion so we can re-emit the right user's bookmark + Space streams.
        let owner = await spaceStore.getSpaceById(id: id)?.userId
        // Unfile members first so no bookmark points at a removed Space.
        guard await persist("clearSpace", { try await store.clearSpace(spaceId: id) }) else { return }
        await spaceStore.deleteSpace(id: id)
        if let owner {
            notifyChange(userId: owner)
            notifySpaceChange(userId: owner)
        }
    }

    func setSpacePinned(id: String, pinned: Bool) async {
        let owner = await spaceStore.getSpaceById(id: id)?.userId
        await spaceStore.setPinned(id: id, pinned: pinned)
        if let owner { notifySpaceChange(userId: owner) }
    }

    func assignToSpace(ids: [String], spaceId: String?) async {
        guard await persist("updateSpaceForIds", { try await store.updateSpaceForIds(ids: ids, spaceId: spaceId) }) else { return }
        notifyChange(forBookmarkIds: ids)
    }

    // MARK: - Smart Spaces — rule-driven auto-filing

    /// Files `bookmark` into the FIRST auto-file Smart Space whose rules match it, returning that
    /// Space's id (or nil). Only considers currently-unfiled bookmarks — a manual filing is never
    /// overridden.
    func fileByRules(bookmark: Bookmark) async -> String? {
        // Never override a manual filing; AI category Spaces are fair game for Smart-Space rules.
        if !CategorySpaces.bookmarkEligibleForRuleFiling(bookmark.spaceId) { return nil }
        let spaces = await spaceStore.getSpacesDirect(userId: bookmark.userId)
        guard let match = spaces
            .filter({ $0.rules.autoFile && $0.rules.matches(bookmark) })
            .max(by: { $0.rules.matchScore(bookmark) < $1.rules.matchScore(bookmark) })
        else {
            return nil
        }
        guard await persist("fileByRules", { try await store.updateSpaceForIds(ids: [bookmark.id], spaceId: match.id) }) else {
            return nil
        }
        notifyChange(userId: bookmark.userId)
        return match.id
    }

    /// Files every unfiled bookmark matching `spaceId`'s rules into it, REGARDLESS of the Space's
    /// auto-file toggle (the explicit "Apply rules now" action). Returns the number filed.
    func applySpaceRules(spaceId: String) async -> Int {
        guard let space = await spaceStore.getSpaceById(id: spaceId) else { return 0 }
        let rules = space.rules
        if !rules.isActive { return 0 }
        // Explicit action: file eligible bookmarks this Space's rules match, ignoring autoFile.
        // Eligible = unfiled or in an AI category Space — not bookmarks the user filed manually.
        let candidates = await store.getRuleFilingCandidates(userId: space.userId)
        let matches = candidates.filter { rules.matches($0) }.map { $0.id }
        if !matches.isEmpty {
            guard await persist("applySpaceRules", { try await store.updateSpaceForIds(ids: matches, spaceId: spaceId) }) else {
                return 0
            }
            notifyChange(userId: space.userId)
        }
        return matches.count
    }

    /// Backfill across all of `userId`'s auto-file Smart Spaces: every eligible bookmark is filed into
    /// the highest-scoring Space whose rules match. Idempotent; safe on every login. Returns the
    /// number filed.
    func applyRulesToLibrary(userId: String) async -> Int {
        let smartSpaces = await spaceStore.getSpacesDirect(userId: userId)
            .filter { $0.rules.autoFile && $0.rules.isActive }
        if smartSpaces.isEmpty { return 0 }
        var assignments: [String: String?] = [:]
        let candidates = await store.getRuleFilingCandidates(userId: userId)
        for bookmark in candidates {
            guard let target = smartSpaces
                .filter({ $0.rules.matches(bookmark) })
                .max(by: { $0.rules.matchScore(bookmark) < $1.rules.matchScore(bookmark) })
            else { continue }
            assignments[bookmark.id] = target.id
        }
        guard !assignments.isEmpty else { return 0 }
        guard await persist("applyRulesToLibrary", { try await store.updateSpaces(assignments: assignments) }) else {
            return 0
        }
        notifyChange(userId: userId)
        return assignments.count
    }

    /// Ensures the canonical default Space for an AI `category` exists for `userId` (creating it from
    /// `CategorySpaces` the first time) and returns its id (deterministic so re-analysis is
    /// idempotent). Returns nil when `category` is blank. An existing Space (incl. a renamed one) is
    /// left untouched.
    func ensureCategorySpace(userId: String, category: String) async -> String? {
        let key = category.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.isEmpty { return nil }
        // Deterministic id so re-analysis is idempotent and never spawns duplicates.
        let id = "\(CategorySpaces.spaceIdPrefix)\(userId)_\(key)"
        if await spaceStore.getSpaceById(id: id) == nil {
            let meta = CategorySpaces.forCategory(key)
            let space = Space(
                id: id,
                userId: userId,
                name: meta.name,
                color: meta.color,
                icon: meta.icon,
                createdAt: Self.nowMillis()
            )
            await spaceStore.upsertSpace(space)
            notifySpaceChange(userId: userId)
        }
        return id
    }

    /// Backfills Space membership for already-analysed bookmarks: any item with an AI category but no
    /// Space yet is filed into its category's default Space (created on demand). Idempotent.
    func backfillCategorySpaces(userId: String) async {
        let all = await store.getBookmarksByUserDirect(userId: userId)
        // Unfiled (spaceId nil/blank) AND has a non-blank category, grouped by trimmed-lowercased key.
        var unfiledByCategory: [String: [Bookmark]] = [:]
        for b in all {
            let isUnfiled = (b.spaceId == nil || b.spaceId == "")
            guard isUnfiled else { continue }
            guard let category = b.category,
                  !category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let key = category.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            unfiledByCategory[key, default: []].append(b)
        }
        var touched = false
        for (category, items) in unfiledByCategory {
            guard let spaceId = await ensureCategorySpace(userId: userId, category: category) else { continue }
            guard await persist("backfillCategorySpaces", { try await store.updateSpaceForIds(ids: items.map { $0.id }, spaceId: spaceId) }) else {
                continue
            }
            touched = true
        }
        if touched {
            notifyChange(userId: userId)
            notifySpaceChange(userId: userId)
        }
    }

    // MARK: - Semantic auto-organisation (embedding-driven)

    func organizeByEmbedding(userId: String) async -> OrganizeResult {
        let rows = await store.getSpaceEmbeddings(userId: userId).compactMap { row -> (String, String?, [Float])? in
            guard let emb = Self.toOrganizerEmbedding(row.embedding) else { return nil }
            return (row.id, row.spaceId, emb)
        }
        let unfiled = rows.filter { $0.1 == nil }.map { ($0.0, $0.2) }
        if unfiled.isEmpty { return .empty }

        let filedBySpace = Dictionary(grouping: rows.filter { $0.1 != nil }, by: { $0.1! })
        var centroids: [String: [Float]] = [:]
        var memberCounts: [String: Int] = [:]
        for (spaceId, members) in filedBySpace {
            if let centroid = SemanticOrganizer.meanVector(members.map { $0.2 }) {
                centroids[spaceId] = centroid
                memberCounts[spaceId] = members.count
            }
        }

        let plan = SemanticOrganizer.buildPlan(
            unfiled: unfiled,
            spaceCentroids: centroids,
            spaceMemberCounts: memberCounts
        )

        var autoFiled = 0
        let autoBySpace = Dictionary(grouping: plan.autoFile, by: { $0.spaceId })
        for (spaceId, items) in autoBySpace {
            guard await persist("organizeByEmbedding", { try await store.updateSpaceForIds(ids: items.map { $0.bookmarkId }, spaceId: spaceId) }) else {
                continue
            }
            autoFiled += items.count
        }

        var newSpaces = 0
        var takenNames = Set(
            (await spaceStore.getSpacesDirect(userId: userId)).map { $0.name.lowercased() }
        )
        for (index, cluster) in plan.clusters.enumerated() {
            // A failed read means the cluster can't be named or filed this pass; don't create an
            // empty-named Space for members we could not see.
            guard let members = try? await store.getBookmarksByIds(ids: cluster.bookmarkIds) else {
                Self.logger.error("organizeByEmbedding: could not read cluster members; skipping cluster")
                continue
            }
            let name = Self.deriveClusterName(members: members, taken: takenNames, index: index)
            takenNames.insert(name.lowercased())
            let palette = Self.clusterPalette[index % Self.clusterPalette.count]
            let space = await createSpace(
                userId: userId,
                name: name,
                color: palette.color,
                icon: palette.icon,
                description: "Auto-created from similar bookmarks",
                rules: .empty,
                isPinned: false
            )
            guard await persist("organizeByEmbedding", { try await store.updateSpaceForIds(ids: cluster.bookmarkIds, spaceId: space.id) }) else {
                continue
            }
            newSpaces += 1
        }

        if autoFiled > 0 || newSpaces > 0 {
            notifyChange(userId: userId)
            notifySpaceChange(userId: userId)
        }

        let nameById = Dictionary(
            uniqueKeysWithValues: (await spaceStore.getSpacesDirect(userId: userId)).map { ($0.id, $0.name) }
        )
        let suggestions = plan.suggestions.compactMap { a -> SpaceSuggestion? in
            guard let nm = nameById[a.spaceId] else { return nil }
            return SpaceSuggestion(bookmarkId: a.bookmarkId, spaceId: a.spaceId, spaceName: nm, score: a.score)
        }
        return OrganizeResult(autoFiled: autoFiled, newSpaces: newSpaces, suggestions: suggestions)
    }

    // MARK: - Private — local writes

    /// Runs one local store write. A failure (already rolled back by the store) is logged and
    /// reported as `false` so the caller skips everything that assumes the write happened — the
    /// cloud mirror, the follow-up re-emit and dependent work — instead of publishing a change the
    /// device does not have. The protocol's mutators are non-throwing by contract (Kotlin parity);
    /// the throwing entry points (`addBookmark`, `syncBookmarks`) call the store directly and
    /// propagate instead.
    private func persist(_ what: String, _ body: () async throws -> Void) async -> Bool {
        do {
            try await body()
            return true
        } catch {
            Self.logger.error("Local write failed (\(what, privacy: .public)): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Private — cloud mirror

    /// Fire-and-forget cloud mirror for a single bookmark id. Port of Kotlin `mirrorToCloud`. Spawns
    /// a detached, tracked task (no-op after `close()`).
    private func mirrorToCloud(_ id: String, expectedUserId: String? = nil) {
        spawnBackground { [store, firebaseSyncManager, tokenStore] in
            guard !Task.isCancelled else { return }
            let bookmark: Bookmark?
            if let expectedUserId {
                bookmark = await store.getBookmarkById(id: id, userId: expectedUserId)
            } else {
                bookmark = await store.getBookmarkById(id: id)
            }
            guard let b = bookmark, !Task.isCancelled else { return }
            guard await tokenStore.getUserId() == b.userId else { return }
            await firebaseSyncManager.pushBookmark(userId: b.userId, bookmark: b)
        }
    }

    /// Spawns a tracked detached task; logs+swallows (resilient), rethrow-aware of cancellation. The
    /// task removes itself from `backgroundTasks` on completion. No-op once `isClosed`.
    @discardableResult
    private func spawnBackground(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        let id = UUID()
        let task = Task.detached { [weak self] in
            await body()
            await self?.removeBackgroundTask(id)
        }
        // No suspension between the spawn above and this insert (actor-isolated sync code), so the
        // task's self-removal — which must hop back onto this actor — can never precede the insert.
        backgroundTasks[id] = task
        return task
    }

    /// Removes a completed mirror task so the tracking map doesn't grow unbounded.
    private func removeBackgroundTask(_ id: UUID) {
        backgroundTasks[id] = nil
    }

    // MARK: - Private — auth retry / refresh (single-use rotated token; actor-serialized)

    /// One fetched page + the (possibly refreshed) access token to reuse for later pages. Port of the
    /// Kotlin private `data class BookmarksPage`.
    private struct BookmarksPage {
        let response: BookmarksResponse
        let accessToken: String
    }

    /// Fetches one page. On 401 refreshes the access token ONCE then retries. On 429 retries with
    /// exponential backoff honoring `x-rate-limit-reset` when sooner than the ceiling, else rethrows
    /// so the caller can surface a `RateLimitError`. Returns the (possibly refreshed) token.
    private func getBookmarksWithAuthRetry(
        accessToken: String,
        userId: String,
        paginationToken: String?
    ) async throws -> BookmarksPage {
        var token = accessToken
        var attempt = 0
        var alreadyRefreshed = false
        while true {
            try Task.checkCancellation()
            do {
                let response = try await api.getBookmarks(
                    authHeader: "Bearer \(token)",
                    userId: userId,
                    maxResults: Const.xPageSize,
                    paginationToken: paginationToken
                )
                return BookmarksPage(response: response, accessToken: token)
            } catch let error as APIError {
                guard let status = error.statusCode else { throw error }
                if status == 401 {
                    if alreadyRefreshed { throw error } // give up on second 401
                    alreadyRefreshed = true
                    // Refresh the access token once, then retry on the new token. A refresh that
                    // "failed" because THIS task was cancelled must surface as cancellation (the
                    // Kotlin path rethrows CancellationException), not as the original 401.
                    guard let refreshed = await refreshAccessTokenSafely(staleToken: token) else {
                        try Task.checkCancellation()
                        throw error
                    }
                    token = refreshed
                } else if status == 429 && attempt < Const.maxRateLimitRetries {
                    let resetWaitMs = Self.rateLimitWaitMs(error.headers["x-rate-limit-reset"])
                    // Exponential backoff, but never wait less than the server's reset window.
                    let backoffMs = max(Const.rateLimitBackoffBaseMs << attempt, resetWaitMs)
                    if backoffMs > Const.rateLimitMaxWaitMs { throw error } // too long to block — surface it
                    Self.logger.warning("429 rate-limited; backoff \(backoffMs)ms (attempt \(attempt + 1))")
                    try await Task.sleep(nanoseconds: UInt64(max(0, backoffMs)) * 1_000_000)
                    attempt += 1
                } else {
                    throw error
                }
            }
        }
    }

    /// Milliseconds to wait for a 429, derived from the `x-rate-limit-reset` header (bug-24: parse as
    /// `Int64`; absolute epoch when `> 1_000_000`, else relative seconds).
    private static func rateLimitWaitMs(_ header: String?) -> Int64 {
        guard let header, let resetEpochSeconds = Int64(header) else { return 0 }
        if resetEpochSeconds > 1_000_000 {
            let resetMs = resetEpochSeconds * 1000
            return max(0, resetMs - nowMillis())
        } else {
            return resetEpochSeconds * 1000
        }
    }

    /// Seconds-left value surfaced in `RateLimitError` from the 429 reset header. Mirrors the Kotlin
    /// inline math in `syncBookmarks`: absolute epoch (`> 1_000_000`) ⇒ remaining seconds (fallback
    /// 900 if absent/past); relative positive ⇒ as-is; else fallback 900.
    private static func rateLimitSecondsFromHeader(_ header: String?) -> Int64 {
        let resetEpochSeconds = header.flatMap { Int64($0) } ?? 0
        if resetEpochSeconds > 1_000_000 {
            let resetMs = resetEpochSeconds * 1000
            let delayMs = max(0, resetMs - nowMillis())
            // Convert back to seconds for the caller; fall back to 900s if absent/in the past.
            return delayMs > 0 ? delayMs / 1000 : 900
        } else if resetEpochSeconds > 0 {
            return resetEpochSeconds
        } else {
            return 900
        }
    }

    /// The in-flight refresh, if any. Concurrent 401 handlers await this single task instead of
    /// each running their own refresh — the iOS analogue of the Kotlin `refreshMutex` critical
    /// section. Actor isolation alone is NOT enough: it is released at every `await`, so without
    /// this slot two concurrent 401s could both pass the stale-token check and both consume the
    /// single-use rotated refresh token (the second consumption kills the session).
    private var inFlightRefresh: Task<String?, Never>?

    /// Refreshes the token exactly once per herd and collapses a thundering herd: if the stored
    /// token was already rotated while we were busy, return that freshly-stored token instead of
    /// consuming the (now-invalid) refresh token a second time. Late arrivals join the in-flight
    /// refresh and share its result, exactly like Kotlin's `refreshMutex.withLock` losers.
    private func refreshAccessTokenSafely(staleToken: String) async -> String? {
        if let existing = inFlightRefresh {
            return await existing.value
        }
        // Unstructured on purpose: a cancelled caller must not cancel the refresh other callers
        // are awaiting (the caller re-checks its own cancellation after joining).
        let task = Task<String?, Never> {
            let current = await tokenStore.getAccessToken()
            if let current, !current.isEmpty, current != staleToken {
                return current
            }
            return await refreshAccessToken()
        }
        inFlightRefresh = task
        let result = await task.value
        inFlightRefresh = nil
        return result
    }

    /// Exchanges the stored refresh token for a fresh access token and persists the rotated
    /// credentials. Returns the new access token, or nil if no refresh token is available or the
    /// refresh fails (the user must re-login).
    private func refreshAccessToken() async -> String? {
        guard let refresh = await tokenStore.getRefreshToken(),
              !refresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        // X_CLIENT_ID with CLIENT_ID fallback is resolved inside CurioConfig.clientID (DESIGN Auth /
        // Platform). A blank id means OAuth is not configured.
        let clientId = CurioConfig.clientID
        if clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Self.logger.error("No OAuth client ID configured; cannot refresh token")
            return nil
        }
        do {
            let resp = try await authApi.refreshToken(
                grantType: "refresh_token",
                clientId: clientId,
                refreshToken: refresh
            )
            // X rotates refresh tokens; persist the new one (the consumed one stays if the server
            // did not rotate). Compare-and-set against the refresh token this request spent: if the
            // user signed out or switched account while the request was in flight, the result is
            // dropped instead of resurrecting the session or binding it to another account.
            let stored = try await tokenStore.rotateTokens(
                consumedRefresh: refresh,
                access: resp.accessToken,
                refresh: resp.refreshToken
            )
            guard stored else {
                Self.logger.warning("Token refresh result discarded: the session changed while refreshing")
                return nil
            }
            Self.logger.debug("X access token refreshed")
            return resp.accessToken
        } catch is CancellationError {
            // The Kotlin code rethrows CancellationException; here `refreshAccessToken` is non-throwing
            // (called from a non-throwing context), so a cancellation is observed as the task being
            // cancelled — return nil and let the surrounding cancellation check surface it.
            return nil
        } catch {
            Self.logger.error("Token refresh failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Private — parsing helpers

    /// Parses an RFC-3339 timestamp to epoch milliseconds, or `nil` when it is malformed — callers
    /// supply their own fallback. A `0` sentinel used to leak through and date the bookmark
    /// 1970-01-01 (sorting + citation exports). Port of Android `parseRfc3339ToEpoch`.
    ///
    /// Tries fractional seconds first (X `created_at` is e.g. `2021-01-06T18:40:40.000Z`) and then
    /// without, matching `java.time.Instant.parse`, which accepts both. Formatters are built per
    /// call: `ISO8601DateFormatter` is not `Sendable` and this is a pure static function.
    static func parseRfc3339ToEpoch(_ iso: String) -> Int64? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let withoutFraction = ISO8601DateFormatter()
        withoutFraction.formatOptions = [.withInternetDateTime]
        guard let date = withFraction.date(from: iso) ?? withoutFraction.date(from: iso) else { return nil }
        return Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Extracts the first URL and a title snippet from free text. The URL comes from
    /// [CapturedLink.first] (Kotlin `firstCapturedLink`). The title is still the text before that
    /// URL: `take(50)` plus `"..."` when it is longer, or `"Curio Saved Link"` when the URL is
    /// the whole note.
    private func extractUrlAndTitle(_ text: String) -> (title: String?, url: String?) {
        let url = CapturedLink.first(in: text)
        let title: String?
        if let url {
            let before = String(text[..<(text.range(of: url)?.lowerBound ?? text.startIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty {
                let snippet = String(before.prefix(Const.titleSnippetLimit))
                title = before.count > Const.titleSnippetLimit ? "\(snippet)..." : snippet
            } else {
                title = "Curio Saved Link"
            }
        } else {
            let snippet = String(text.prefix(Const.titleSnippetLimit))
            title = text.count > Const.titleSnippetLimit ? "\(snippet)..." : snippet
        }
        return (title, url)
    }

    /// Current Unix epoch milliseconds (`System.currentTimeMillis()` analogue).
    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    // MARK: - Private — merge bias (asymmetric)

    /// Local value wins; the cloud value only fills a gap. A blank local value (nil, empty or
    /// whitespace) yields to a non-blank cloud one, and a blank cloud value never erases local
    /// content. The push payload omits several fields by design (body text, author, alt text), so a
    /// pulled document is routinely blank where the local row is rich. Port of Android `pick`.
    private static func pick(_ local: String?, _ cloud: String?) -> String? {
        func isBlank(_ s: String?) -> Bool { s?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true }
        if isBlank(local), !isBlank(cloud) { return cloud }
        return local ?? cloud
    }

    /// Pure reconciliation of one cloud pull against the local rows (port of Android
    /// `mergeCloudPull`). Contract:
    /// - A cloud-only row is materialised only when it carries displayable content (text, title or
    ///   url): the push payload omits body text, so a row empty on all three is an orphaned
    ///   tombstone that would otherwise be re-inserted as an empty card.
    /// - For a row that exists locally the LOCAL side wins (there is no `updatedAt` column, so
    ///   recency cannot be compared): content fields use [pick]; `isFavorite` / `isSavedForLater`
    ///   keep the local value (explicit user intent; an OR-merge resurrected unfavourited items
    ///   forever); `isDeepAnalyzed` / `isOcrScheduled` / `isAnalyzed` are monotonic; `referenceCount`
    ///   takes the max; `spaceId` and `notes` are local-only and never overwritten; a non-zero
    ///   `savedAt` and a non-zero `createdAt` (the post time) stay local too, the cloud only fills a
    ///   zero one (docs/design/sync-last-writer-wins.md, "createdAt rule").
    /// This is the cloud-pull half of the merge-bias asymmetry (see [mergeXFetch]).
    static func mergeCloudPull(existingById: [String: Bookmark], fresh: [Bookmark], userId: String) -> [Bookmark] {
        fresh.compactMap { cloud in
            guard let existing = existingById[cloud.id] else {
                let displayable = !cloud.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !(cloud.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    || !(cloud.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return displayable ? cloud : nil
            }
            return mergeCloudPull(fresh: cloud, existing: existing, userId: userId)
        }
    }

    static func mergeCloudPull(fresh: Bookmark, existing: Bookmark, userId: String) -> Bookmark {
        Bookmark(
            id: fresh.id,
            text: pick(existing.text, fresh.text) ?? "",
            createdAt: existing.createdAt != 0 ? existing.createdAt : fresh.createdAt,
            userId: userId,
            title: pick(existing.title, fresh.title),
            url: pick(existing.url, fresh.url),
            summary: pick(existing.summary, fresh.summary),
            tags: existing.tags.isEmpty ? fresh.tags : existing.tags,
            category: pick(existing.category, fresh.category),
            imageUrl: pick(existing.imageUrl, fresh.imageUrl),
            ocrText: pick(existing.ocrText, fresh.ocrText),
            isOcrScheduled: existing.isOcrScheduled || fresh.isOcrScheduled,
            isAnalyzed: existing.isAnalyzed || fresh.isAnalyzed,
            sourceType: existing.sourceType ?? fresh.sourceType,
            sourceId: existing.sourceId ?? fresh.sourceId,
            sourceTitle: pick(existing.sourceTitle, fresh.sourceTitle),
            sourceAuthors: pick(existing.sourceAuthors, fresh.sourceAuthors),
            sourceAbstract: pick(existing.sourceAbstract, fresh.sourceAbstract),
            sourceExtra: pick(existing.sourceExtra, fresh.sourceExtra),
            referenceCount: max(existing.referenceCount, fresh.referenceCount),
            entities: pick(existing.entities, fresh.entities),
            isDeepAnalyzed: existing.isDeepAnalyzed || fresh.isDeepAnalyzed,
            deepSummary: pick(existing.deepSummary, fresh.deepSummary),
            isFavorite: existing.isFavorite,
            isSavedForLater: existing.isSavedForLater,
            authorName: pick(existing.authorName, fresh.authorName),
            authorUsername: pick(existing.authorUsername, fresh.authorUsername),
            imageAltText: pick(existing.imageAltText, fresh.imageAltText),
            spaceId: existing.spaceId,
            notes: existing.notes,
            savedAt: existing.savedAt != 0 ? existing.savedAt : fresh.savedAt
        )
    }

    /// Synthetic `existingSavedAt` keys carrying the library's stored `savedAt` extremes into
    /// `SavedAtAssigner` (Android `SAVED_AT_ANCHOR_OLDEST/NEWEST`, `BookmarkRepositoryImpl.kt:116`).
    /// X ids are numeric, so these can never collide with a real bookmark id.
    static let savedAtAnchorOldest = "anchor:oldest-savedAt"
    static let savedAtAnchorNewest = "anchor:newest-savedAt"

    /// The assigner's `existingSavedAt` input: the page's stored rows plus the library's extremes.
    /// The assigner derives its oldest/newest anchors from this map, but a page's own ids are mostly
    /// new — so without the extremes page 2 anchors to "now" and lands ABOVE page 1.
    static func savedAtLookup(
        existingById: [String: Bookmark], extremes: BookmarkStore.SavedAtExtremes
    ) -> [String: Int64] {
        var lookup = existingById.mapValues(\.savedAt)
        if let oldest = extremes.oldest { lookup[savedAtAnchorOldest] = oldest }
        if let newest = extremes.newest { lookup[savedAtAnchorNewest] = newest }
        return lookup
    }

    /// X-fetch merge: fresh wins for media/author, and title/url keep the local value where present.
    /// Curation, source, OCR, Space, and notes stay. Analysis stays only when `fresh.text` and
    /// `existing.text` are the same Unicode scalars — `String.==` folds canonical equivalents, and
    /// a composed "café" is not the decomposed one. A different body drops summary, tags, category,
    /// entities, and deep analysis. This value has no embedding; `BookmarkModel.apply` leaves the
    /// stored vector. Mirrors Kotlin `mergeXFetch` aside from `updatedAt`, which iOS does not store.
    static func mergeXFetch(fresh: Bookmark, existing: Bookmark) -> Bookmark {
        let textChanged = !fresh.text.unicodeScalars.elementsEqual(existing.text.unicodeScalars)
        return Bookmark(
            id: fresh.id,
            text: fresh.text,
            createdAt: fresh.createdAt,
            userId: fresh.userId,
            title: existing.title ?? fresh.title,
            url: existing.url ?? fresh.url,
            summary: textChanged ? nil : existing.summary,
            tags: textChanged ? [] : existing.tags,
            category: textChanged ? nil : existing.category,
            imageUrl: fresh.imageUrl ?? existing.imageUrl,
            ocrText: existing.ocrText,
            isOcrScheduled: existing.isOcrScheduled,
            isAnalyzed: textChanged ? false : existing.isAnalyzed,
            sourceType: existing.sourceType,
            sourceId: existing.sourceId,
            sourceTitle: existing.sourceTitle,
            sourceAuthors: existing.sourceAuthors,
            sourceAbstract: existing.sourceAbstract,
            sourceExtra: existing.sourceExtra,
            referenceCount: existing.referenceCount,
            entities: textChanged ? nil : existing.entities,
            isDeepAnalyzed: textChanged ? false : existing.isDeepAnalyzed,
            deepSummary: textChanged ? nil : existing.deepSummary,
            isFavorite: existing.isFavorite,
            isSavedForLater: existing.isSavedForLater,
            authorName: fresh.authorName ?? existing.authorName,
            authorUsername: fresh.authorUsername ?? existing.authorUsername,
            imageAltText: fresh.imageAltText ?? existing.imageAltText,
            spaceId: existing.spaceId,
            notes: existing.notes,
            savedAt: existing.savedAt != 0 ? existing.savedAt : fresh.savedAt
        )
    }

    // MARK: - Private — reactive subjects

    /// Returns (creating + seeding once) the bookmark subject for `userId`. The seed is an
    /// asynchronous store read; the subject starts empty and is populated immediately after creation.
    private nonisolated func bookmarkSubject(for userId: String) -> CurrentValueSubject<[Bookmark], Never> {
        subjectLock.lock()
        if let subject = bookmarkSubjects[userId] {
            subjectLock.unlock()
            return subject
        }
        let subject = CurrentValueSubject<[Bookmark], Never>([])
        bookmarkSubjects[userId] = subject
        subjectLock.unlock()
        // Seed asynchronously (the store actor read can't be awaited synchronously here).
        Task { await self.reloadBookmarks(userId: userId) }
        return subject
    }

    /// Returns (creating + seeding once) the Space subject for `userId`.
    private nonisolated func spaceSubject(for userId: String) -> CurrentValueSubject<[Space], Never> {
        subjectLock.lock()
        if let subject = spaceSubjects[userId] {
            subjectLock.unlock()
            return subject
        }
        let subject = CurrentValueSubject<[Space], Never>([])
        spaceSubjects[userId] = subject
        subjectLock.unlock()
        Task { await self.reloadSpaces(userId: userId) }
        return subject
    }

    /// Re-queries the store and re-emits the user's bookmark list (the hot-flow re-emission). Called
    /// after every repository write touching `userId`'s bookmarks.
    private func notifyChange(userId: String) {
        guard subjectLock.withLock({ bookmarkSubjects[userId] != nil }) else { return }
        Task { await self.reloadBookmarks(userId: userId) }
    }

    /// Re-emits the streams affected by a single bookmark id (resolves its userId then re-queries).
    private func notifyChange(forBookmarkId id: String) {
        Task {
            if let b = await self.store.getBookmarkById(id: id) {
                self.notifyChange(userId: b.userId)
            }
        }
    }

    /// Re-emits the streams affected by a set of bookmark ids (resolves their distinct userIds
    /// via a single lightweight projection query).
    private func notifyChange(forBookmarkIds ids: [String]) {
        guard !ids.isEmpty else { return }
        Task {
            let userIdsByBookmarkId = (try? await self.store.getUserIdsByBookmarkIds(ids: ids)) ?? [:]
            for user in Set(userIdsByBookmarkId.values) {
                self.notifyChange(userId: user)
            }
        }
    }

    /// Re-queries and re-emits the user's Space list.
    private func notifySpaceChange(userId: String) {
        guard subjectLock.withLock({ spaceSubjects[userId] != nil }) else { return }
        Task { await self.reloadSpaces(userId: userId) }
    }

    /// Fetches the user's bookmarks (newest-first) and pushes them onto the subject.
    private func reloadBookmarks(userId: String) async {
        guard let subject = subjectLock.withLock({ bookmarkSubjects[userId] }) else { return }
        let rows = await store.getBookmarks(userId: userId)
        subject.send(rows)
    }

    /// Fetches the user's Spaces (with derived membership counts injected) and pushes them onto the
    /// subject. The `SpaceStore` returns `count = 0` (a transient field); the repository fills the
    /// count via a per-Space bookmark query, matching the Android split where the DAO returns plain
    /// entities and the repository derives counts.
    private func reloadSpaces(userId: String) async {
        guard let subject = subjectLock.withLock({ spaceSubjects[userId] }) else { return }
        let spaces = await spaceStore.getSpacesDirect(userId: userId)
        // Derive membership counts from the user's full bookmark set (one fetch, in-memory tally) so
        // we issue a single store read rather than N.
        let all = await store.getBookmarksByUserDirect(userId: userId)
        var countBySpace: [String: Int] = [:]
        for b in all {
            guard let sid = b.spaceId, !sid.isEmpty else { continue }
            countBySpace[sid, default: 0] += 1
        }
        let withCounts = spaces.map { space -> Space in
            Space(
                id: space.id,
                userId: space.userId,
                name: space.name,
                color: space.color,
                icon: space.icon,
                createdAt: space.createdAt,
                count: countBySpace[space.id] ?? 0,
                description: space.description,
                isPinned: space.isPinned,
                sortIndex: space.sortIndex,
                rules: space.rules
            )
        }
        subject.send(withCounts)
    }
}

// MARK: - Cluster Space naming (ports BookmarkRepositoryImpl.kt helpers)

private extension BookmarkRepositoryImpl {
    struct ClusterPaletteEntry {
        let color: Int64
        let icon: String
    }

    static func toOrganizerEmbedding(_ data: Data) -> [Float]? {
        guard data.count >= 4 else { return nil }
        let emb = VectorSearch.dataToFloatArray(data)
        guard !emb.isEmpty, VectorSearch.normalizeL2(emb) != nil else { return nil }
        return emb
    }

    static let clusterPalette: [ClusterPaletteEntry] = [
        ClusterPaletteEntry(color: 0xFF1E88E5, icon: "hub"),
        ClusterPaletteEntry(color: 0xFF8E24AA, icon: "workspaces"),
        ClusterPaletteEntry(color: 0xFF43A047, icon: "folder"),
        ClusterPaletteEntry(color: 0xFFFF9800, icon: "bolt"),
        ClusterPaletteEntry(color: 0xFF00BCD4, icon: "star"),
        ClusterPaletteEntry(color: 0xFF673AB7, icon: "science"),
        ClusterPaletteEntry(color: 0xFFFF5722, icon: "rocket"),
        ClusterPaletteEntry(color: 0xFF3F51B5, icon: "label"),
    ]

    static let nameStopwords: Set<String> = [
        "the", "and", "for", "with", "from", "that", "this", "are", "was", "how", "why",
        "new", "using", "use", "via", "into", "your", "our", "you", "https", "http",
        "com", "www", "about", "what", "when", "will", "can", "has", "have"
    ]

    static func deriveClusterName(members: [Bookmark], taken: Set<String>, index: Int) -> String {
        let topTag = members.flatMap { $0.tags }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 2 }
            .map { $0.lowercased() }
            .reduce(into: [String: Int]()) { counts, tag in counts[tag, default: 0] += 1 }
            .max(by: { $0.value < $1.value })?.key

        let base: String
        if let topTag {
            base = topTag.prefix(1).uppercased() + topTag.dropFirst()
        } else if let keyword = topKeyword(members: members) {
            base = keyword
        } else {
            base = "Group \(index + 1)"
        }

        var name = base
        var n = 2
        while taken.contains(name.lowercased()) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }

    static func topKeyword(members: [Bookmark]) -> String? {
        let words = members.flatMap { b -> [String] in
            [b.title, b.sourceTitle, b.summary, b.text]
                .compactMap { $0 }
                .joined(separator: " ")
                .components(separatedBy: CharacterSet.letters.inverted)
        }
        .map { $0.lowercased() }
        .filter { $0.count > 3 && !nameStopwords.contains($0) }

        // A trailing closure directly in a `guard let … = reduce(into:) { … }` condition is a parse
        // ambiguity, so bind the frequency map first, then pick the mode.
        let counts = words.reduce(into: [String: Int]()) { counts, w in counts[w, default: 0] += 1 }
        guard let best = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        return best.prefix(1).uppercased() + best.dropFirst()
    }
}
