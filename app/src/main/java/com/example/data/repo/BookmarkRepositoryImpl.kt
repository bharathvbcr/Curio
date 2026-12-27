package com.example.data.repo

import android.util.Log
import com.example.data.embedding.VectorSearch
import com.example.data.embedding.VectorSearch.toByteArray
import com.example.data.embedding.VectorSearch.toFloatArray
import com.example.BuildConfig
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkEntity
import com.example.data.local.MANUAL_BOOKMARK_ID_PREFIX
import com.example.data.local.SQLITE_IN_CHUNK
import com.example.data.local.SourceFoldPlan
import com.example.data.local.SpaceDao
import com.example.data.local.SpaceEntity
import com.example.domain.model.BookmarkMerge
import com.example.domain.model.CategorySpaces
import com.example.domain.model.SavedAtAssigner
import com.example.domain.model.Space
import com.example.domain.model.SpaceRules
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.BookmarksResponse
import com.example.data.remote.RotateOutcome
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.domain.model.Bookmark
import com.example.domain.model.SourceType
import com.example.domain.repo.BookmarkRepository
import com.example.domain.repo.EmbeddingInvalidationSource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import retrofit2.HttpException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CopyOnWriteArraySet

// bug-24: was Int — overflows post-2038 (2^31 = Jan 19 2038). Unix reset timestamps
// returned by the X API are seconds-since-epoch, so Long is required.
class RateLimitException(val resetTimeSeconds: Long) : Exception("X API Rate limit exceeded.")

/** A sync was requested while another one is still running; the running one is unaffected. */
class SyncInProgressException : Exception("A sync is already in progress.")

/** The X session is missing or unreadable, so no request to X can be authenticated. */
class AuthRequiredException :
    Exception("Your X session is no longer available. Sign in again to reconnect your X account.")

class BookmarkRepositoryImpl(
    private val api: XBookmarksApi,
    private val dao: BookmarkDao,
    private val spaceDao: SpaceDao,
    private val tokenStore: TokenStore,
    private val firebaseSyncManager: BookmarkCloudMirror,
    private val authApi: XAuthApi
) : BookmarkRepository, EmbeddingInvalidationSource {

    private val cursors = ConcurrentHashMap<String, String>()
    private val embeddingInvalidationListeners = CopyOnWriteArrayList<() -> Unit>()

    override fun addEmbeddingInvalidationListener(listener: () -> Unit) {
        embeddingInvalidationListeners.add(listener)
    }

    override fun removeEmbeddingInvalidationListener(listener: () -> Unit) {
        embeddingInvalidationListeners.remove(listener)
    }

    private fun notifyEmbeddingsInvalidated() {
        embeddingInvalidationListeners.forEach { it() }
    }

    private val activeSyncJobs = ConcurrentHashMap<String, CopyOnWriteArraySet<Job>>()

    // Serializes token refresh. X rotates the refresh token on every use, so two concurrent
    // 401s must not both call refresh with the same (now single-use) token — the loser would
    // invalidate the session. Holders re-check the stored token under the lock.
    private val refreshMutex = Mutex()

    // Held for the whole of a sync; see [syncBookmarks].
    private val syncGuard = Mutex()

    // Cloud mirroring is best-effort and must never block a local write. The mock
    // Firestore backend in this build can hang indefinitely on .set(), which would
    // otherwise leave UI "processing" spinners stuck after the local DB write already
    // completed. We fire pushes on a detached supervisor scope so writes return at
    // local-DB speed and the cloud mirror catches up (or fails) in the background.
    private val mirrorScope = kotlinx.coroutines.CoroutineScope(Dispatchers.IO + kotlinx.coroutines.SupervisorJob())

    /** Fire-and-forget cloud mirror for a single bookmark id. */
    private fun mirrorToCloud(id: String, expectedUserId: String? = null) {
        // Bounded like every other Firestore call: a hung backend must not leak a parked
        // coroutine per local write (the mock backend can hang indefinitely on .set()).
        mirrorScope.launch {
            try {
                withTimeoutOrNull(FIREBASE_TIMEOUT_MS) {
                    val entity = if (expectedUserId != null) {
                        dao.getBookmarkByIdForUser(id, expectedUserId)
                    } else {
                        dao.getBookmarkById(id)
                    }
                    entity?.let { firebaseSyncManager.pushBookmark(it.userId, it.toDomain()) }
                } ?: Log.w("BookmarkRepo", "Cloud mirror timed out for $id")
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                Log.e("BookmarkRepo", "Cloud mirror failed for $id: ${e.message}")
            }
        }
    }

    companion object {
        // X API allows up to 100 bookmarks per page; default of 10 was the cause of
        // "only 10 bookmarks fetched".
        private const val X_PAGE_SIZE = 100
        // Safety cap so a single sync can't loop forever or blow the X rate-limit window.
        private const val MAX_PAGES_PER_SYNC = 10
        // 429 backoff: retry a rate-limited page a few times with exponential backoff. If the
        // server's x-rate-limit-reset is further out than this ceiling we stop retrying and
        // surface a RateLimitException so the UI can show a countdown instead of blocking.
        private const val MAX_RATE_LIMIT_RETRIES = 3
        private const val RATE_LIMIT_BACKOFF_BASE_MS = 1_000L
        private const val RATE_LIMIT_MAX_WAIT_MS = 30_000L
        // Firebase uses mock credentials in this build; a Firestore call against a
        // non-existent backend can hang indefinitely. Bound it so it can never block
        // the X sync (the cause of "synchronizing loads continuously").
        private const val FIREBASE_TIMEOUT_MS = 15_000L
        // Prefix for IDs generated for bookmarks added manually (not from the X API).
        private const val MANUAL_BOOKMARK_PREFIX = MANUAL_BOOKMARK_ID_PREFIX
        // Prefix for IDs generated for user-created Spaces.
        private const val SPACE_ID_PREFIX = "space_"
        // Synthetic `existingSavedAt` keys carrying the library's stored savedAt extremes into
        // SavedAtAssigner. X ids are numeric, so these can never collide with a real bookmark id.
        private const val SAVED_AT_ANCHOR_OLDEST = "anchor:oldest-savedAt"
        private const val SAVED_AT_ANCHOR_NEWEST = "anchor:newest-savedAt"
        // Maximum characters in the extracted title snippet from URL/text.
        private const val TITLE_SNIPPET_LIMIT = 50

        // Appearance rotation for auto-created cluster Spaces: (packed ARGB color, icon key).
        private val CLUSTER_PALETTE = listOf(
            0xFF1E88E5L to "hub",
            0xFF8E24AAL to "workspaces",
            0xFF43A047L to "folder",
            0xFFFF9800L to "bolt",
            0xFF00BCD4L to "star",
            0xFF673AB7L to "science",
            0xFFFF5722L to "rocket",
            0xFF3F51B5L to "label"
        )
        // Words too generic to name a Space after when deriving one from bookmark text.
        private val NAME_STOPWORDS = setOf(
            "the", "and", "for", "with", "from", "that", "this", "are", "was", "how", "why",
            "new", "using", "use", "via", "into", "your", "our", "you", "https", "http",
            "com", "www", "about", "what", "when", "will", "can", "has", "have"
        )

        /**
         * Recency picks the winner side, but a blank value on the winner must never erase
         * content present on the loser: the push payload omits several fields by design and
         * device/server clocks skew, so an unguarded "cloud is newer" copy-in used to blank
         * locally-stored bodies (manual bookmarks lost their text on every sync's pull phase).
         */
        private fun pick(winner: String?, loser: String?): String? =
            if (winner.isNullOrBlank() && !loser.isNullOrBlank()) loser else winner ?: loser

        /**
         * Pure reconciliation of one cloud pull against the local rows.
         *
         * Contract:
         * - A cloud-only row (no local copy) is materialised only if it carries something
         *   displayable. The push payload deliberately omits body text, so a row that is
         *   empty on text AND title AND url is an orphaned tombstone — previously it was
         *   re-inserted as an empty card (e.g. when a best-effort cloud delete failed).
         * - Locally-explicit UI state (`isFavorite`, `isSavedForLater`) always wins over the
         *   cloud copy regardless of timestamps: explicit user intent beats recency, and a
         *   stale cloud flag means a failed mirror — the old OR-merge resurrected
         *   unfavorited/unsaved items forever.
         * - Content fields: when the cloud document is provably newer (its server `updatedAt`
         *   exceeds the local trigger-maintained stamp), the cloud side wins — except that
         *   [pick] never lets a blank winner erase real content. Otherwise the local side
         *   wins with gaps filled from the cloud.
         * - spaceId/notes are local-only and always preserved (embeddings live in `bookmark_embeddings`).
         * - `createdAt` and `savedAt`: a non-zero local value always wins; the cloud value only
         *   fills a zero one, and a cloud-only row keeps the cloud value.
         * - The merged row carries the newer of the two stamps.
         */
        internal fun mergeCloudPull(
            existingById: Map<String, BookmarkEntity>,
            fresh: List<BookmarkEntity>,
            cloudUpdatedAtById: Map<String, Long> = emptyMap(),
            fallbackNowMs: Long = System.currentTimeMillis()
        ): List<BookmarkEntity> = fresh.mapNotNull { cloud ->
            val existing = existingById[cloud.id]
            val cloudStamp = cloudUpdatedAtById[cloud.id]
            if (existing == null) {
                val displayable = cloud.text.isNotBlank() ||
                    !cloud.title.isNullOrBlank() || !cloud.url.isNullOrBlank()
                if (!displayable) return@mapNotNull null
                // New row from the cloud adopts the cloud's modification stamp so a later
                // pull can order it correctly; unknown stamps degrade to "now".
                cloud.copy(updatedAt = cloudStamp ?: fallbackNowMs)
            } else {
                val cloudNewer = cloudStamp != null && cloudStamp > existing.updatedAt
                val winner = if (cloudNewer) cloud else existing
                val loser = if (cloudNewer) existing else cloud
                cloud.copy(
                    // createdAt is the X post's date and, while savedAt is unset, the date-added
                    // fallback. A pulled document may be stale or lack the field (it then decodes
                    // to "now"), so a real local value is never replaced; only an unset one adopts
                    // the cloud's. Same rule as iOS (see the savedAt line below).
                    createdAt = if (existing.createdAt != 0L) existing.createdAt else cloud.createdAt,
                    text = pick(winner.text, loser.text) ?: "",
                    title = pick(winner.title, loser.title),
                    url = pick(winner.url, loser.url),
                    summary = pick(winner.summary, loser.summary),
                    tags = pick(winner.tags, loser.tags),
                    category = pick(winner.category, loser.category),
                    imageUrl = pick(winner.imageUrl, loser.imageUrl),
                    ocrText = pick(winner.ocrText, loser.ocrText),
                    // OR-flags stay monotonic: analysis state must never regress either way.
                    isOcrScheduled = existing.isOcrScheduled || cloud.isOcrScheduled,
                    isAnalyzed = existing.isAnalyzed || cloud.isAnalyzed,
                    sourceType = winner.sourceType ?: loser.sourceType,
                    sourceId = winner.sourceId ?: loser.sourceId,
                    sourceTitle = pick(winner.sourceTitle, loser.sourceTitle),
                    sourceAuthors = pick(winner.sourceAuthors, loser.sourceAuthors),
                    sourceAbstract = pick(winner.sourceAbstract, loser.sourceAbstract),
                    sourceExtra = pick(winner.sourceExtra, loser.sourceExtra),
                    entities = pick(winner.entities, loser.entities),
                    deepSummary = pick(winner.deepSummary, loser.deepSummary),
                    // The pull payload never carries the tweet author or image alt-text, so the
                    // cloud side is always null here — without this every pull blanked them.
                    authorName = pick(winner.authorName, loser.authorName),
                    authorUsername = pick(winner.authorUsername, loser.authorUsername),
                    imageAltText = pick(winner.imageAltText, loser.imageAltText),
                    isDeepAnalyzed = existing.isDeepAnalyzed || cloud.isDeepAnalyzed,
                    referenceCount = maxOf(existing.referenceCount, cloud.referenceCount),
                    isFavorite = existing.isFavorite,
                    isSavedForLater = existing.isSavedForLater,
                    spaceId = existing.spaceId,
                    notes = existing.notes,
                    // A real local date-added is never replaced (not by 0, not by a later cloud
                    // value); only an unset local savedAt adopts the cloud's (0 when it has none).
                    savedAt = if (existing.savedAt != 0L) existing.savedAt else cloud.savedAt,
                    updatedAt = maxOf(existing.updatedAt, cloudStamp ?: 0L)
                )
            }
        }

        /**
         * X-fetch merge of one fresh post onto the stored row. Fresh wins for media and author;
         * title and url stay local when the stored row has them. Curation, source, and OCR stay.
         * Analysis (summary, tags, category, entities, deep analysis) stays only when
         * [fresh] text is exactly [existing] text — no trim, case fold, or normalization. A
         * different body drops that analysis; nothing regenerates it. The stored embedding
         * lives in its own table, so the sync drops it alongside, in the transaction that
         * writes this row. [now] is the caller's clock.
         * A changed body stamps `updatedAt` to `max(now, stepped)`, where `stepped` is one past the
         * stored stamp and saturates at [Long.MAX_VALUE]. Plain `+ 1` wraps that value to
         * [Long.MIN_VALUE] and the stamp moves backwards. The insert trigger only stamps a null or
         * non-positive `updatedAt`, so this value is what gets stored.
         */
        internal fun mergeXFetch(
            fresh: BookmarkEntity,
            existing: BookmarkEntity,
            now: Long
        ): BookmarkEntity {
            val textChanged = fresh.text != existing.text
            val stepped = if (existing.updatedAt == Long.MAX_VALUE) Long.MAX_VALUE else existing.updatedAt + 1
            return fresh.copy(
                title = existing.title ?: fresh.title,
                url = existing.url ?: fresh.url,
                imageUrl = fresh.imageUrl ?: existing.imageUrl,
                authorName = fresh.authorName ?: existing.authorName,
                authorUsername = fresh.authorUsername ?: existing.authorUsername,
                imageAltText = fresh.imageAltText ?: existing.imageAltText,
                summary = if (textChanged) null else existing.summary,
                tags = if (textChanged) null else existing.tags,
                category = if (textChanged) null else existing.category,
                ocrText = existing.ocrText,
                isOcrScheduled = existing.isOcrScheduled,
                isAnalyzed = if (textChanged) false else existing.isAnalyzed,
                sourceType = existing.sourceType,
                sourceId = existing.sourceId,
                sourceTitle = existing.sourceTitle,
                sourceAuthors = existing.sourceAuthors,
                sourceAbstract = existing.sourceAbstract,
                sourceExtra = existing.sourceExtra,
                referenceCount = existing.referenceCount,
                entities = if (textChanged) null else existing.entities,
                isDeepAnalyzed = if (textChanged) false else existing.isDeepAnalyzed,
                deepSummary = if (textChanged) null else existing.deepSummary,
                isFavorite = existing.isFavorite,
                isSavedForLater = existing.isSavedForLater,
                spaceId = existing.spaceId,
                notes = existing.notes,
                savedAt = if (existing.savedAt != 0L) existing.savedAt else fresh.savedAt,
                updatedAt = if (textChanged) maxOf(now, stepped) else existing.updatedAt
            )
        }
    }

    override fun getBookmarksFlow(userId: String): Flow<List<Bookmark>> =
        dao.getBookmarks(userId).map { entities -> entities.map { it.toDomain() } }

    override suspend fun getBookmarkById(id: String): Bookmark? = withContext(Dispatchers.IO) {
        dao.getBookmarkById(id)?.toDomain()
    }

    override suspend fun getBookmarkById(id: String, userId: String): Bookmark? = withContext(Dispatchers.IO) {
        dao.getBookmarkByIdForUser(id, userId)?.toDomain()
    }

    override suspend fun searchBookmarks(userId: String, query: String): List<Bookmark> =
        withContext(Dispatchers.IO) {
            val entities = if (query.isBlank()) {
                dao.getBookmarks(userId).first()
            } else {
                // Escape LIKE metacharacters so "100%" finds literal "100%", not "100" + anything.
                dao.search(userId, escapeLike(query)).first()
            }
            entities.map { it.toDomain() }
        }

    /** Neutralises SQL LIKE wildcards; paired with the DAO's ESCAPE clause. */
    private fun escapeLike(raw: String): String =
        raw.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")

    /**
     * Single flight, rejecting like the view model's own Loading guard: a sync that starts while
     * another runs fails with [SyncInProgressException] instead of racing it (two syncs share the
     * pagination cursor and write the same rows). The guard is released on every exit, including
     * cancellation.
     */
    override suspend fun syncBookmarks(userId: String, fetchNextPage: Boolean): Result<Unit> {
        if (!syncGuard.tryLock()) return Result.failure(SyncInProgressException())
        try {
            return performSync(userId, fetchNextPage)
        } finally {
            syncGuard.unlock()
        }
    }

    private suspend fun performSync(userId: String, fetchNextPage: Boolean): Result<Unit> =
        withContext(Dispatchers.IO) {
            val syncJob = currentCoroutineContext()[Job]
            val userJobs = activeSyncJobs.computeIfAbsent(userId) { CopyOnWriteArraySet() }
            if (syncJob != null) userJobs.add(syncJob)
            try {
            var firebaseSyncSuccess = false
            var xSyncSuccess = false
            var lastError: Exception? = null
            // The X API is the source of truth; Firebase is a best-effort mirror. Track the X
            // failure separately so a Firebase pull that merely timed out can't mask a real X
            // sync error and report a false "success" to the user.
            var xSyncError: Exception? = null

            // 1. Firebase pull (bounded — a hung Firestore call must not block the X sync)
            try {
                val cloudPull = withTimeoutOrNull(FIREBASE_TIMEOUT_MS) {
                    firebaseSyncManager.pullBookmarks(userId)
                }
                if (cloudPull == null) {
                    Log.w("BookmarkRepo", "Firebase pull timed out after ${FIREBASE_TIMEOUT_MS}ms; continuing with X sync")
                } else if (cloudPull.bookmarks.isNotEmpty()) {
                    // Spaces are not mirrored, so a pulled spaceId can name a Space this device has
                    // never seen (fresh install, other device's user Space). Adopting it would orphan
                    // the row — in no Space, yet skipped by every unfiled-only filer — so only a Space
                    // that exists here for this user is kept; anything else arrives unfiled.
                    val knownSpaceIds = spaceDao.getSpacesDirect(userId).mapTo(HashSet()) { it.id }
                    val freshEntities = cloudPull.bookmarks.map { cb ->
                        BookmarkEntity(
                            id = cb.id, text = cb.text, createdAt = cb.createdAt, userId = userId,
                            title = cb.title, url = cb.url, summary = cb.summary,
                            tags = com.example.data.local.TagCodec.encode(cb.tags),
                            category = cb.category, imageUrl = cb.imageUrl, ocrText = cb.ocrText,
                            isOcrScheduled = cb.isOcrScheduled, isAnalyzed = cb.isAnalyzed,
                            sourceType = cb.sourceType?.name, sourceId = cb.sourceId,
                            sourceTitle = cb.sourceTitle, sourceAuthors = cb.sourceAuthors,
                            sourceAbstract = cb.sourceAbstract, sourceExtra = cb.sourceExtra,
                            referenceCount = cb.referenceCount, entities = cb.entities,
                            isDeepAnalyzed = cb.isDeepAnalyzed, deepSummary = cb.deepSummary,
                            // Only cloud-only rows use these; mergeCloudPull keeps the local values.
                            isFavorite = cb.isFavorite, isSavedForLater = cb.isSavedForLater,
                            spaceId = cb.spaceId?.takeIf { it in knownSpaceIds },
                            savedAt = cb.savedAt
                        )
                    }
                    // Logout clears the session, then cancels this job and wipes the tables: never
                    // write for a user who is no longer the signed-in one.
                    if (tokenStore.getUserId() != userId) return@withContext Result.failure(AuthRequiredException())
                    // Read, merge and write in one transaction (chunked reads stay far below SQLite's
                    // bind-variable cap): a local edit made mid-merge must not be overwritten by
                    // the stale rows the merge started from.
                    dao.upsertMerged(freshEntities.map { it.id }) { existing ->
                        val merged = mergeCloudPull(existing.associateBy { it.id }, freshEntities, cloudPull.updatedAtById)
                        currentCoroutineContext().ensureActive()
                        merged
                    }
                }
                firebaseSyncSuccess = true
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                Log.e("BookmarkRepo", "Firebase pull error: ${e.message}")
                lastError = e
            }

            // 2. X Bookmarks API — paginate through ALL pages.
            // Previously a single request with max_results=10 was issued, which is why only
            // 10 bookmarks were ever fetched. We now follow meta.next_token until exhausted
            // (or the per-sync page cap), pulling up to X_PAGE_SIZE per request.
            try {
                val initialToken = tokenStore.getAccessToken()
                if (initialToken != null) {
                    // A full sync starts from the beginning; "load more" resumes from the
                    // cursor saved when a previous sync stopped at the page cap.
                    var paginationToken: String? = if (fetchNextPage) cursors[userId] else null
                    if (fetchNextPage && paginationToken == null) {
                        // Nothing left to page through.
                        xSyncSuccess = true
                    } else {
                        var currentToken: String = initialToken
                        var pagesFetched = 0
                        var totalFetched = 0
                        do {
                            // Fetch a page, transparently refreshing an expired access token
                            // on 401 (X access tokens expire ~2h; previously this silently
                            // returned nothing). The refreshed token carries to later pages.
                            val page = getBookmarksWithAuthRetry(currentToken, userId, paginationToken)
                            currentToken = page.accessToken
                            val response = page.response

                            // includes-join lookups: media_key -> media, author_id -> user.
                            val mediaByKey = (response.includes?.media ?: emptyList())
                                .associateBy { it.mediaKey }
                            val usersById = (response.includes?.users ?: emptyList())
                                .associateBy { it.id }

                            val entities = (response.data ?: emptyList()).map { dto ->
                                // A present-but-malformed timestamp must fall back to now —
                                // parseRfc3339ToEpoch returns null on failure, and a 0 sentinel
                                // used to date the bookmark 1970 (sorting + citation exports).
                                val epochMs = dto.createdAt?.let { parseRfc3339ToEpoch(it) }
                                    ?: System.currentTimeMillis()
                                // Prefer the long-form note_tweet body over the truncated `text`.
                                val bodyText = dto.noteTweet?.text?.takeIf { it.isNotBlank() } ?: dto.text
                                // Prefer the API's expanded (de-t.co'd) URL; fall back to a regex scan.
                                val expandedUrl = dto.entities?.urls
                                    ?.firstNotNullOfOrNull { it.expandedUrl?.takeIf { u -> u.isNotBlank() } }
                                val urlAndTitle = extractUrlAndTitle(bodyText)
                                val imageUrl = dto.attachments?.mediaKeys
                                    ?.firstNotNullOfOrNull { key ->
                                        mediaByKey[key]?.let { it.url ?: it.previewImageUrl }
                                    }
                                val altText = dto.attachments?.mediaKeys
                                    ?.firstNotNullOfOrNull { key ->
                                        mediaByKey[key]?.altText?.takeIf { a -> a.isNotBlank() }
                                    }
                                val author = dto.authorId?.let { usersById[it] }
                                BookmarkEntity(
                                    id = dto.id, text = bodyText, createdAt = epochMs, userId = userId,
                                    title = urlAndTitle.first, url = expandedUrl ?: urlAndTitle.second,
                                    imageUrl = imageUrl,
                                    authorName = author?.name,
                                    authorUsername = author?.username,
                                    imageAltText = altText
                                )
                            }

                            val freshIds = entities.map { it.id }
                            // Persist each page as it arrives so partial progress survives a later
                            // rate-limit or network error mid-pagination. The stored rows are read,
                            // merged with the page and written back in ONE transaction (the read is
                            // chunked, so a future page-size bump can't cross SQLite's variable cap):
                            // an edit made mid-merge waits for the commit instead of being
                            // overwritten by the stale copy the merge started from.
                            if (tokenStore.getUserId() != userId) return@withContext Result.failure(AuthRequiredException())
                            val staleEmbeddingIds = mutableListOf<String>()
                            val merged = dao.upsertMerged(freshIds) { existingRows ->
                                val existingMap = existingRows.associateBy { it.id }
                                // Stamp date-added from X's bookmark order. Pages after the first
                                // (and "Load Older") slot below the oldest stored savedAt. The
                                // assigner derives its oldest/newest anchors from `existingSavedAt`,
                                // but a page's own ids are mostly new — so the library's stored
                                // extremes ride along under keys no X id can have, otherwise page 2
                                // would anchor to "now" and land ABOVE page 1.
                                val anchors = listOfNotNull(
                                    dao.oldestSavedAt(userId)?.let { SAVED_AT_ANCHOR_OLDEST to it },
                                    dao.newestSavedAt(userId)?.let { SAVED_AT_ANCHOR_NEWEST to it }
                                )
                                val now = System.currentTimeMillis()
                                val assigned = SavedAtAssigner.assign(
                                    orderedIds = freshIds,
                                    existingSavedAt = existingMap.mapValues { it.value.savedAt } + anchors,
                                    now = now,
                                    loadingOlder = fetchNextPage || pagesFetched > 0
                                )
                                val pageRows = entities.map { stamped ->
                                    val fresh = stamped.copy(savedAt = assigned[stamped.id] ?: stamped.savedAt)
                                    val existing = existingMap[fresh.id]
                                    if (existing != null) mergeXFetch(fresh, existing, now) else fresh
                                }
                                // A vector of the old body must not outlive it: dropped in the same
                                // transaction as the row that replaces the text.
                                pageRows.mapNotNullTo(staleEmbeddingIds) { row ->
                                    row.id.takeIf { existingMap[it]?.let { old -> old.text != row.text } == true }
                                }
                                staleEmbeddingIds.chunked(SQLITE_IN_CHUNK).forEach { dao.deleteEmbeddingsByIds(it) }
                                currentCoroutineContext().ensureActive()
                                pageRows
                            }
                            if (staleEmbeddingIds.isNotEmpty()) notifyEmbeddingsInvalidated()
                            totalFetched += merged.size
                            pagesFetched++

                            paginationToken = response.meta?.nextToken
                        } while (paginationToken != null && pagesFetched < MAX_PAGES_PER_SYNC)

                        // Save the cursor if we stopped at the page cap so a follow-up
                        // sync can resume; clear it once we've reached the end.
                        if (paginationToken != null) cursors[userId] = paginationToken
                        else cursors.remove(userId)

                        Log.d("BookmarkRepo", "X sync fetched $totalFetched bookmarks across $pagesFetched page(s)")
                        xSyncSuccess = true
                    }
                } else {
                    // No readable access token is a failed X sync, never a successful one: reporting
                    // success here told a signed-out (or undecryptable) session that all was well.
                    val missing = AuthRequiredException()
                    lastError = missing
                    xSyncError = missing
                }
            } catch (e: HttpException) {
                Log.e("BookmarkRepo", "HTTP ${e.code()} on X API")
                if (e.code() == 429) {
                    val resetHeader = e.response()?.headers()?.get("x-rate-limit-reset")
                    // bug-24: parse as Long — x-rate-limit-reset is a Unix epoch (seconds).
                    // Interpreting it as Int overflows post-2038 (2^31 = Jan 19 2038).
                    val resetEpochSeconds = resetHeader?.toLongOrNull() ?: 0L
                    val secondsLeft: Long = if (resetEpochSeconds > 1_000_000L) {
                        val resetMs = resetEpochSeconds * 1000L
                        val delayMs = maxOf(0L, resetMs - System.currentTimeMillis())
                        // Convert back to seconds for the caller; fall back to 900 s if
                        // the header is absent or already in the past.
                        if (delayMs > 0L) delayMs / 1000L else 900L
                    } else if (resetEpochSeconds > 0L) resetEpochSeconds else 900L
                    return@withContext Result.failure(RateLimitException(secondsLeft))
                } else {
                    lastError = e
                    xSyncError = e
                }
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                Log.e("BookmarkRepo", "X API sync error: ${e.message}")
                lastError = e
                xSyncError = e
            }

            // 3. Firebase push (bounded for the same reason as the pull)
            try {
                currentCoroutineContext().ensureActive()
                // A session lost on the way must not be pushed for, nor hide the X error below.
                val stillSignedIn = tokenStore.getUserId() == userId
                val local = if (stillSignedIn) dao.getBookmarksByUserDirect(userId) else emptyList()
                if (local.isNotEmpty()) withTimeoutOrNull(FIREBASE_TIMEOUT_MS) {
                    firebaseSyncManager.pushBookmarks(userId, local.map { it.toDomain() })
                }
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                Log.e("BookmarkRepo", "Firebase push error: ${e.message}")
            }

            when {
                xSyncSuccess -> Result.success(Unit)
                // X is authoritative: if it failed, surface that even if the cloud mirror "succeeded".
                xSyncError != null -> Result.failure(xSyncError)
                firebaseSyncSuccess -> Result.success(Unit)
                else -> Result.failure(lastError ?: Exception("Sync failed"))
            }
            } finally {
                if (syncJob != null) userJobs.remove(syncJob)
            }
        }

    override suspend fun clearAll(userId: String) = withContext(Dispatchers.IO) {
        dao.clearBookmarks(userId)
        cursors.remove(userId)
        notifyEmbeddingsInvalidated()
        Unit
    }

    override suspend fun clearLocalUserData(userId: String) = withContext(Dispatchers.IO) {
        // Cancel in-flight sync and cloud-mirror coroutines before purging local tables
        // so background writes cannot re-insert rows after logout.
        activeSyncJobs.remove(userId)?.forEach { it.cancel() }
        mirrorScope.coroutineContext.cancelChildren()
        dao.clearBookmarks(userId)
        spaceDao.clearSpaces(userId)
        cursors.remove(userId)
        notifyEmbeddingsInvalidated()
        Unit
    }

    override suspend fun updateAnalysisAndTags(
        id: String, summary: String?, category: String?, tags: List<String>, entities: String?
    ) = withContext(Dispatchers.IO) {
        val encoded = com.example.data.local.TagCodec.encode(tags)
        dao.updateAnalysis(id, summary, encoded, category, isAnalyzed = true, entities = entities)
        mirrorToCloud(id)
        Unit
    }

    override suspend fun updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Boolean) =
        withContext(Dispatchers.IO) {
            dao.updateOcr(id, ocrText, isOcrScheduled)
            mirrorToCloud(id)
            Unit
        }

    override suspend fun addBookmark(userId: String, text: String): Result<Bookmark> =
        withContext(Dispatchers.IO) {
            try {
                val urlAndTitle = extractUrlAndTitle(text)
                val now = System.currentTimeMillis()
                val entity = BookmarkEntity(
                    id = "$MANUAL_BOOKMARK_PREFIX${java.util.UUID.randomUUID()}",
                    text = text, createdAt = now, userId = userId,
                    title = urlAndTitle.first, url = urlAndTitle.second,
                    savedAt = now
                )
                dao.insertBookmarks(listOf(entity))
                val domain = entity.toDomain()
                // Mirror to cloud fire-and-forget: the local insert already succeeded, and a blocking
                // inline push would hang the add whenever Firestore is slow/unreachable (offline).
                mirrorToCloud(entity.id)
                Result.success(domain)
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                Log.e("BookmarkRepo", "Failed to add bookmark", e)
                Result.failure(e)
            }
        }

    override suspend fun restoreBookmarks(bookmarks: List<Bookmark>) = withContext(Dispatchers.IO) {
        if (bookmarks.isEmpty()) return@withContext
        // REPLACE-conflict upsert re-inserts each row verbatim (embedding is entity-only and
        // re-derived by the background worker, so it's intentionally dropped here).
        dao.insertBookmarks(bookmarks.map { it.toEntity() })
        bookmarks.forEach { mirrorToCloud(it.id) }
        Unit
    }

    override suspend fun deleteBookmarks(ids: List<String>) = withContext(Dispatchers.IO) {
        // Chunked: Room expands IN(...) into one bind variable per id and unbounded caller
        // lists (bulk selection, dedup sweeps) overflow SQLite's per-statement variable cap.
        ids.chunked(SQLITE_IN_CHUNK).forEach { dao.deleteBookmarks(it) }
        if (ids.isNotEmpty()) notifyEmbeddingsInvalidated()
        mirrorDeleteToCloud(ids)
        Unit
    }

    /**
     * Fire-and-forget cloud delete for the same reason as addBookmark: never block the local
     * delete on a slow/unreachable Firestore.
     */
    private fun mirrorDeleteToCloud(ids: List<String>) {
        if (ids.isEmpty()) return
        mirrorScope.launch {
            try {
                firebaseSyncManager.deleteBookmarks(ids)
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                Log.e("BookmarkRepo", "Firebase delete error: ${e.message}")
            }
        }
    }

    override suspend fun updateCategoryForIds(ids: List<String>, category: String) =
        withContext(Dispatchers.IO) {
            ids.chunked(SQLITE_IN_CHUNK).forEach { dao.updateCategoryForIds(it, category) }
            ids.forEach { mirrorToCloud(it) }
            Unit
        }

    override suspend fun updateCreatedAt(id: String, createdAt: Long) = withContext(Dispatchers.IO) {
        dao.updateCreatedAt(id, createdAt)
        mirrorToCloud(id)
        Unit
    }

    override suspend fun swapAddedAt(id1: String, ts1: Long, id2: String, ts2: Long) =
        withContext(Dispatchers.IO) {
            // dao.swapAddedAt is @Transaction — both UPDATEs run inside one SQLite transaction,
            // eliminating the TOCTOU window where a concurrent reader sees a partial swap.
            dao.swapAddedAt(id1, ts1, id2, ts2)
            mirrorToCloud(id1)
            mirrorToCloud(id2)
            Unit
        }

    // ── Phase 8: Source resolution ─────────────────────────────────────────

    override suspend fun updateSourceInfo(
        id: String, sourceType: SourceType?, sourceId: String?, sourceTitle: String?,
        sourceAuthors: String?, sourceAbstract: String?, sourceExtra: String?, referenceCount: Int
    ) = withContext(Dispatchers.IO) {
        dao.updateSourceInfo(id, sourceType?.name, sourceId, sourceTitle, sourceAuthors, sourceAbstract, sourceExtra, referenceCount)
        mirrorToCloud(id)
        Unit
    }

    /**
     * Collapses rows that resolved to the same primary source into the oldest one, folding the
     * dropped rows' curation (notes, stars, tags, Space, …) into it via [BookmarkMerge] — never
     * discarding it. The merge and the deletes commit in one Room transaction
     * ([BookmarkDao.foldBySource]); only afterwards is the cloud mirror told: the merged keepers
     * are re-pushed and the dropped documents deleted (otherwise the next pull would resurrect them).
     */
    override suspend fun deduplicateBySource(userId: String): Int = withContext(Dispatchers.IO) {
        val plan = dao.foldBySource(userId, ::planSourceFold)
        mirrorFold(plan)
        plan.dropIds.size
    }

    /**
     * Single-pair [deduplicateBySource]: [keeperId] stays and absorbs [duplicateIds] in one
     * transaction ([BookmarkDao.foldByIds]), then the cloud mirror is brought in line. Port of
     * iOS `mergeDuplicates`.
     */
    override suspend fun mergeDuplicates(keeperId: String, duplicateIds: List<String>): Bookmark? =
        withContext(Dispatchers.IO) {
            val others = duplicateIds.filter { it != keeperId }.distinct()
            if (others.isEmpty()) return@withContext dao.getBookmarkById(keeperId)?.toDomain()
            val plan = dao.foldByIds(listOf(keeperId) + others) { rows -> planPairFold(keeperId, rows) }
            mirrorFold(plan)
            plan.keepers.singleOrNull()?.toDomain() ?: dao.getBookmarkById(keeperId)?.toDomain()
        }

    /**
     * After a committed fold: drops cached vectors (rows and embeddings moved) and tells the cloud
     * mirror what happened: keepers re-pushed, dropped documents deleted.
     */
    private fun mirrorFold(plan: SourceFoldPlan) {
        if (plan.foldedInto.isEmpty()) return
        notifyEmbeddingsInvalidated()
        plan.keepers.forEach { mirrorToCloud(it.id) }
        mirrorDeleteToCloud(plan.dropIds)
    }

    /**
     * Pure planning step of [mergeDuplicates]. Rows of another user than the keeper's are never
     * folded (or deleted); a missing keeper or an empty duplicate set plans nothing.
     */
    private fun planPairFold(keeperId: String, rows: List<BookmarkEntity>): SourceFoldPlan {
        val keeper = rows.firstOrNull { it.id == keeperId } ?: return SourceFoldPlan.EMPTY
        val duplicates = rows.filter { it.id != keeperId && it.userId == keeper.userId }
        if (duplicates.isEmpty()) return SourceFoldPlan.EMPTY
        return SourceFoldPlan(listOf(foldInto(keeper, duplicates)), mapOf(keeperId to duplicates.map { it.id }))
    }

    /**
     * [BookmarkMerge.fold] on entities. Embeddings live in their own table; [BookmarkDao] carries them
     * (the keeper's wins, else a duplicate's).
     *
     * The fold is a local edit written as a whole row (REPLACE deletes the stored row first), so the
     * `updatedAt` triggers cannot see the stamp it replaces: an unstamped insert would get the device's
     * "now", which sorts BEFORE a stored stamp adopted from a cloud clock running ahead. The stamp is
     * therefore set here, strictly past every row folded in and no earlier than now.
     */
    private fun foldInto(keeper: BookmarkEntity, duplicates: List<BookmarkEntity>): BookmarkEntity =
        BookmarkMerge.fold(keeper.toDomain(), duplicates.map { it.toDomain() }).toEntity().copy(
            updatedAt = maxOf(System.currentTimeMillis(), maxOf(keeper.updatedAt, duplicates.maxOfOrNull { it.updatedAt } ?: 0L) + 1)
        )

    /**
     * Pure planning step of [deduplicateBySource]. Groups rows by [BookmarkMerge.sourceKey] — the
     * same `(sourceType, Hugging Face kind, trimmed sourceId)`, never the id alone, so a GitHub repo
     * and a Hugging Face model with one `org/name` stay apart; rows with a blank id have no source
     * and are skipped. Per group of 2+, the keeper is the oldest row (`createdAt`, then `id`, so
     * ties are deterministic) and the others — in that same order — are folded into it.
     */
    private fun planSourceFold(rows: List<BookmarkEntity>): SourceFoldPlan {
        val keepers = mutableListOf<BookmarkEntity>()
        val foldedInto = mutableMapOf<String, List<String>>()
        rows.mapNotNull { row -> BookmarkMerge.sourceKey(row.sourceType, row.sourceId, row.url)?.let { it to row } }
            .groupBy({ it.first }, { it.second })
            .forEach { (_, group) ->
                if (group.size < 2) return@forEach
                val ordered = group.sortedWith(compareBy({ it.createdAt }, { it.id }))
                val keeper = ordered.first()
                val duplicates = ordered.drop(1)
                keepers += foldInto(keeper, duplicates)
                foldedInto[keeper.id] = duplicates.map { it.id }
                Log.d("BookmarkRepo", "Deduped ${keeper.sourceType}:${keeper.sourceId}: kept ${keeper.id}, folding ${duplicates.map { it.id }}")
            }
        return SourceFoldPlan(keepers, foldedInto)
    }

    // ── Phase 10: Embeddings ────────────────────────────────────────────────

    override suspend fun updateEmbedding(id: String, embedding: ByteArray) =
        withContext(Dispatchers.IO) {
            dao.updateEmbedding(id, embedding)
            notifyEmbeddingsInvalidated()
        }

    override suspend fun updateEmbeddings(updates: List<Pair<String, ByteArray>>) =
        withContext(Dispatchers.IO) {
            dao.updateEmbeddings(updates)
            if (updates.isNotEmpty()) notifyEmbeddingsInvalidated()
        }

    override suspend fun getBookmarksWithEmbeddings(userId: String): List<Pair<String, ByteArray>> =
        withContext(Dispatchers.IO) {
            dao.getIdsAndEmbeddings(userId).mapNotNull { row ->
                val bytes = row.embedding ?: return@mapNotNull null
                row.id to bytes
            }
        }

    override suspend fun getUnembeddedAnalyzed(userId: String): List<Bookmark> =
        withContext(Dispatchers.IO) { dao.getUnembedded(userId).map { it.toDomain() } }

    override suspend fun getAllUnembedded(userId: String): List<Bookmark> =
        withContext(Dispatchers.IO) { dao.getAllUnembedded(userId).map { it.toDomain() } }

    override suspend fun clearAllEmbeddings() =
        withContext(Dispatchers.IO) {
            dao.clearAllEmbeddings()
            notifyEmbeddingsInvalidated()
        }

    // ── Phase 9: Deep analysis ──────────────────────────────────────────────

    override suspend fun updateDeepSummary(id: String, deepSummary: String) =
        withContext(Dispatchers.IO) {
            dao.updateDeepSummary(id, deepSummary, isDeepAnalyzed = true)
            mirrorToCloud(id)
            Unit
        }

    // ── Phase 12: Personal curation ─────────────────────────────────────────

    override suspend fun setFavorite(id: String, isFavorite: Boolean) = withContext(Dispatchers.IO) {
        dao.updateFavorite(id, isFavorite)
        mirrorToCloud(id)
        Unit
    }

    override suspend fun setFavorite(id: String, userId: String, isFavorite: Boolean) = withContext(Dispatchers.IO) {
        if (dao.updateFavoriteForUser(id, userId, isFavorite) > 0) {
            mirrorToCloud(id, userId)
        }
        Unit
    }

    override suspend fun setSavedForLater(id: String, isSavedForLater: Boolean) = withContext(Dispatchers.IO) {
        dao.updateSavedForLater(id, isSavedForLater)
        mirrorToCloud(id)
        Unit
    }

    override suspend fun updateNotes(id: String, notes: String?) = withContext(Dispatchers.IO) {
        // Blank in → cleared (null) so an empty editor removes the note rather than storing "".
        dao.updateNotes(id, notes?.trim()?.takeIf { it.isNotEmpty() })
        // Local-only annotation — intentionally not mirrored to the cloud.
        Unit
    }

    override suspend fun updateNotes(id: String, userId: String, notes: String?) = withContext(Dispatchers.IO) {
        // Blank in → cleared (null) so an empty editor removes the note rather than storing "".
        dao.updateNotesForUser(id, userId, notes?.trim()?.takeIf { it.isNotEmpty() })
        // Local-only annotation — intentionally not mirrored to the cloud.
        Unit
    }

    // ── Spaces ──────────────────────────────────────────────────────────────

    override fun getSpacesFlow(userId: String): Flow<List<Space>> =
        spaceDao.getSpaces(userId).map { entities -> entities.map { it.toDomain() } }

    override suspend fun createSpace(
        userId: String, name: String, color: Long, icon: String,
        description: String, rules: SpaceRules, isPinned: Boolean
    ): Space = withContext(Dispatchers.IO) {
        val entity = SpaceEntity(
            id = "$SPACE_ID_PREFIX${java.util.UUID.randomUUID()}",
            userId = userId,
            name = name,
            colorValue = color,
            iconKey = icon,
            createdAt = System.currentTimeMillis(),
            description = description.trim(),
            isPinned = isPinned,
            // New Spaces sort newest-first by default (sortIndex 0); pinning/manual order layer on top.
            sortIndex = 0,
            rulesJson = rules.toJson()
        )
        spaceDao.upsertSpace(entity)
        entity.toDomain()
    }

    override suspend fun updateSpace(
        id: String, name: String, color: Long, icon: String,
        description: String, rules: SpaceRules, isPinned: Boolean
    ) = withContext(Dispatchers.IO) {
        val existing = spaceDao.getSpaceById(id) ?: return@withContext
        spaceDao.upsertSpace(
            existing.copy(
                name = name, colorValue = color, iconKey = icon,
                description = description.trim(), rulesJson = rules.toJson(), isPinned = isPinned
            )
        )
        Unit
    }

    override suspend fun deleteSpace(id: String) = withContext(Dispatchers.IO) {
        // Unfile members first so no bookmark points at a removed Space.
        dao.clearSpace(id)
        spaceDao.deleteSpace(id)
        Unit
    }

    override suspend fun setSpacePinned(id: String, pinned: Boolean) = withContext(Dispatchers.IO) {
        spaceDao.setPinned(id, pinned)
        Unit
    }

    override suspend fun assignToSpace(ids: List<String>, spaceId: String?) = withContext(Dispatchers.IO) {
        ids.chunked(SQLITE_IN_CHUNK).forEach { dao.updateSpaceForIds(it, spaceId) }
        Unit
    }

    // ── Smart Spaces: rule-driven auto-filing ────────────────────────────────

    override suspend fun fileByRules(bookmark: Bookmark): String? = withContext(Dispatchers.IO) {
        // Never override a manual filing; AI category Spaces are fair game for Smart-Space rules.
        if (!CategorySpaces.bookmarkEligibleForRuleFiling(bookmark.spaceId)) return@withContext null
        val match = spaceDao.getSpacesDirect(bookmark.userId)
            .filter { it.rules().autoFile && it.rules().matches(bookmark) }
            .maxByOrNull { it.rules().matchScore(bookmark) }
            ?: return@withContext null
        dao.updateSpaceForIds(listOf(bookmark.id), match.id)
        match.id
    }

    override suspend fun applySpaceRules(spaceId: String): Int = withContext(Dispatchers.IO) {
        val space = spaceDao.getSpaceById(spaceId) ?: return@withContext 0
        val rules = space.rules()
        if (!rules.isActive) return@withContext 0
        // Explicit action: file eligible bookmarks this Space's rules match, ignoring autoFile.
        // Eligible = unfiled or in an AI category Space — not bookmarks the user filed manually.
        val matches = ruleFilingCandidates(space.userId)
            .filter { rules.matches(it) }
            .map { it.id }
        matches.chunked(SQLITE_IN_CHUNK).forEach { dao.updateSpaceForIds(it, spaceId) }
        matches.size
    }

    override suspend fun applyRulesToLibrary(userId: String): Int = withContext(Dispatchers.IO) {
        val smartSpaces = spaceDao.getSpacesDirect(userId).filter { it.rules().autoFile && it.rules().isActive }
        if (smartSpaces.isEmpty()) return@withContext 0
        var filed = 0
        ruleFilingCandidates(userId)
            .forEach { domain ->
                // First matching Space wins, matching the single-bookmark fileByRules() ordering.
                val target = smartSpaces
                    .filter { it.rules().matches(domain) }
                    .maxByOrNull { it.rules().matchScore(domain) }
                    ?: return@forEach
                dao.updateSpaceForIds(listOf(domain.id), target.id)
                filed++
            }
        filed
    }

    /** Unfiled bookmarks plus those in AI category Spaces — eligible for Smart-Space rule filing. */
    private suspend fun ruleFilingCandidates(userId: String): List<Bookmark> =
        dao.getBookmarksByUserDirect(userId)
            .map { it.toDomain() }
            .filter { CategorySpaces.bookmarkEligibleForRuleFiling(it.spaceId) }

    override suspend fun ensureCategorySpace(userId: String, category: String): String? =
        withContext(Dispatchers.IO) {
            val key = category.trim().lowercase()
            if (key.isEmpty()) return@withContext null
            // Deterministic id so re-analysis is idempotent and never spawns duplicates.
            val id = "${CategorySpaces.SPACE_ID_PREFIX}${userId}_$key"
            if (spaceDao.getSpaceById(id) == null) {
                val meta = com.example.domain.model.CategorySpaces.forCategory(key)
                spaceDao.upsertSpace(
                    SpaceEntity(
                        id = id, userId = userId, name = meta.name,
                        colorValue = meta.color, iconKey = meta.icon,
                        createdAt = System.currentTimeMillis()
                    )
                )
            }
            id
        }

    override suspend fun backfillCategorySpaces(userId: String) = withContext(Dispatchers.IO) {
        val unfiledByCategory = dao.getBookmarksByUserDirect(userId)
            .filter { it.spaceId.isNullOrBlank() && !it.category.isNullOrBlank() }
            .groupBy { it.category!!.trim().lowercase() }
        unfiledByCategory.forEach { (category, items) ->
            val spaceId = ensureCategorySpace(userId, category) ?: return@forEach
            items.map { it.id }.chunked(SQLITE_IN_CHUNK).forEach { dao.updateSpaceForIds(it, spaceId) }
        }
        Unit
    }

    // ── Semantic auto-organisation (embedding-driven) ────────────────────────

    override suspend fun organizeByEmbedding(userId: String): com.example.domain.model.OrganizeResult =
        withContext(Dispatchers.IO) {
            // A float vector needs ≥4 bytes; skip corrupt or zero-norm blobs (can't match or cluster).
            val rows = dao.getSpaceEmbeddings(userId).mapNotNull { row ->
                val emb = row.embedding?.toOrganizerEmbedding() ?: return@mapNotNull null
                Triple(row.id, row.spaceId?.takeIf { it.isNotBlank() }, emb)
            }
            val unfiled = rows.filter { it.second == null }.map { it.first to it.third }
            if (unfiled.isEmpty()) return@withContext com.example.domain.model.OrganizeResult.EMPTY

            // Each Space's semantic centroid = mean of its filed members' vectors.
            val filedBySpace = rows.filter { it.second != null }.groupBy { it.second!! }
            val centroids = filedBySpace.mapNotNull { (spaceId, members) ->
                com.example.data.embedding.SemanticOrganizer.meanVector(members.map { it.third })
                    ?.let { spaceId to it }
            }.toMap()
            val memberCounts = filedBySpace.mapValues { it.value.size }

            val plan = com.example.data.embedding.SemanticOrganizer.buildPlan(
                unfiled, centroids, memberCounts
            )

            // 1. Auto-file high-confidence matches — one UPDATE per target Space.
            var autoFiled = 0
            plan.autoFile.groupBy { it.spaceId }.forEach { (spaceId, items) ->
                items.map { it.bookmarkId }.chunked(SQLITE_IN_CHUNK)
                    .forEach { dao.updateSpaceForIds(it, spaceId) }
                autoFiled += items.size
            }

            // 2. Spin up a new Space for each discovered cluster, named from its members' content.
            var newSpaces = 0
            val takenNames = spaceDao.getSpacesDirect(userId).map { it.name.lowercase() }.toMutableSet()
            plan.clusters.forEachIndexed { index, cluster ->
                val members = cluster.bookmarkIds.chunked(SQLITE_IN_CHUNK)
                    .flatMap { dao.getBookmarksByIds(it) }
                    .map { it.toDomain() }
                val name = deriveClusterName(members, takenNames, index)
                takenNames += name.lowercase()
                val (color, icon) = CLUSTER_PALETTE[index % CLUSTER_PALETTE.size]
                val space = createSpace(
                    userId, name, color, icon,
                    description = "Auto-created from similar bookmarks",
                    rules = SpaceRules.EMPTY, isPinned = false
                )
                cluster.bookmarkIds.chunked(SQLITE_IN_CHUNK)
                    .forEach { dao.updateSpaceForIds(it, space.id) }
                newSpaces++
            }

            // 3. Resolve Space names for the medium-confidence suggestions the UI will surface.
            val nameById = spaceDao.getSpacesDirect(userId).associate { it.id to it.name }
            val suggestions = plan.suggestions.mapNotNull { a ->
                val nm = nameById[a.spaceId] ?: return@mapNotNull null
                com.example.domain.model.SpaceSuggestion(a.bookmarkId, a.spaceId, nm, a.score)
            }
            com.example.domain.model.OrganizeResult(autoFiled, newSpaces, suggestions)
        }

    /** Names a new cluster Space: most-common tag → most-common significant keyword → "Group N". */
    private fun deriveClusterName(
        members: List<Bookmark>,
        taken: Set<String>,
        index: Int
    ): String {
        val topTag = members.flatMap { it.tags }
            .map { it.trim() }.filter { it.length > 2 }
            .groupingBy { it.lowercase() }.eachCount()
            .maxByOrNull { it.value }?.key
        val base = topTag?.replaceFirstChar { it.uppercase() }
            ?: topKeyword(members)
            ?: "Group ${index + 1}"
        var name = base
        var n = 2
        while (taken.contains(name.lowercase())) { name = "$base $n"; n++ }
        return name
    }

    private fun topKeyword(members: List<Bookmark>): String? =
        members.flatMap { b ->
            listOfNotNull(b.title, b.sourceTitle, b.summary, b.text)
                .joinToString(" ")
                .split(Regex("[^A-Za-z]+"))
        }
            .map { it.lowercase() }
            .filter { it.length > 3 && it !in NAME_STOPWORDS }
            .groupingBy { it }.eachCount()
            .maxByOrNull { it.value }?.key
            ?.replaceFirstChar { it.uppercase() }

    /** Parses an embedding blob for auto-organisation; null when corrupt or zero-norm. */
    private fun ByteArray.toOrganizerEmbedding(): FloatArray? {
        if (size < 4) return null
        val emb = toFloatArray()
        if (emb.isEmpty() || VectorSearch.normalizeL2(emb) == null) return null
        return emb
    }

    // ── Private helpers ─────────────────────────────────────────────────────

    private data class BookmarksPage(val response: BookmarksResponse, val accessToken: String)

    /**
     * Fetches one page of bookmarks. If the access token has expired (HTTP 401), refreshes
     * it once using the stored refresh token and retries. On HTTP 429 (rate limit) it retries
     * with exponential backoff, honouring the `x-rate-limit-reset` header when it is sooner
     * than [RATE_LIMIT_MAX_WAIT_MS]; otherwise it rethrows so the caller can surface a
     * [RateLimitException]. Returns the (possibly refreshed) access token so the caller can
     * reuse it for subsequent pages.
     */
    private suspend fun getBookmarksWithAuthRetry(
        accessToken: String, userId: String, paginationToken: String?
    ): BookmarksPage {
        var token = accessToken
        var attempt = 0
        var alreadyRefreshed = false
        while (true) {
            try {
                return BookmarksPage(
                    api.getBookmarks("Bearer $token", userId, X_PAGE_SIZE, paginationToken),
                    token
                )
            } catch (e: HttpException) {
                when {
                    e.code() == 401 -> {
                        if (alreadyRefreshed) throw e // give up on second 401
                        alreadyRefreshed = true
                        // Refresh the access token once, then retry on the new token.
                        token = refreshAccessTokenSafely(token) ?: throw e
                    }
                    e.code() == 429 && attempt < MAX_RATE_LIMIT_RETRIES -> {
                        val resetWaitMs = rateLimitWaitMs(e)
                        // Exponential backoff, but never wait less than the server's reset window.
                        val backoffMs = (RATE_LIMIT_BACKOFF_BASE_MS shl attempt)
                            .coerceAtLeast(resetWaitMs)
                        if (backoffMs > RATE_LIMIT_MAX_WAIT_MS) throw e // too long to block — surface it
                        Log.w("BookmarkRepo", "429 rate-limited; backoff ${backoffMs}ms (attempt ${attempt + 1})")
                        kotlinx.coroutines.delay(backoffMs)
                        attempt++
                    }
                    else -> throw e
                }
            }
        }
    }

    /** Milliseconds to wait for a 429, derived from the `x-rate-limit-reset` header. */
    private fun rateLimitWaitMs(e: HttpException): Long {
        // bug-24: parse as Long — the header is a Unix epoch timestamp (seconds since
        // epoch). Parsing as Int overflows in January 2038 (2^31 seconds).
        val resetEpochSeconds = e.response()?.headers()?.get("x-rate-limit-reset")
            ?.toLongOrNull() ?: return 0L
        return if (resetEpochSeconds > 1_000_000L) {
            val resetMs = resetEpochSeconds * 1000L
            maxOf(0L, resetMs - System.currentTimeMillis())
        } else {
            resetEpochSeconds * 1000L
        }
    }

    /**
     * Exchanges the stored refresh token for a fresh access token and persists the rotated
     * credentials. Returns the new access token, or null if no refresh token is available
     * or the refresh fails (e.g. the refresh token itself expired — user must re-login).
     */
    /**
     * Refreshes under [refreshMutex] and collapses a thundering herd: if another coroutine
     * already rotated the token while this one waited for the lock, the freshly-stored token is
     * returned instead of consuming the (now-invalid) refresh token a second time.
     */
    private suspend fun refreshAccessTokenSafely(staleToken: String): String? = refreshMutex.withLock {
        val current = tokenStore.getAccessToken()
        if (!current.isNullOrBlank() && current != staleToken) return@withLock current
        refreshAccessToken()
    }

    private suspend fun refreshAccessToken(): String? {
        val refresh = tokenStore.getRefreshToken()?.takeIf { it.isNotBlank() } ?: return null
        // Resolve through TokenStore so the refresh always uses the SAME client id that login
        // used (user BYOK id first) — a mismatched client_id makes X reject the refresh with 401.
        val clientId = tokenStore.resolveXClientId()
        if (clientId.isBlank()) {
            android.util.Log.e("BookmarkRepo", "No OAuth client ID configured; cannot refresh token")
            return null
        }
        return try {
            val resp = authApi.refreshToken(
                grantType = "refresh_token",
                clientId = clientId,
                refreshToken = refresh
            )
            // X rotates refresh tokens; persist the new one (fall back to the old if absent) — but
            // only if the session that spent `refresh` is still the stored one. A sign-out or an
            // account switch during the round-trip must not be overwritten by this response.
            when (tokenStore.rotateTokensDetailed(refresh, resp.accessToken, resp.refreshToken ?: refresh)) {
                RotateOutcome.Rotated -> Unit
                RotateOutcome.SessionChanged -> {
                    Log.w("BookmarkRepo", "Token refresh discarded: the session changed while it was in flight")
                    return null
                }
                // Not the same thing: nothing says the session changed, the stored refresh token just
                // could not be read to compare. The stored session is untouched.
                RotateOutcome.KeystoreUnavailable -> {
                    Log.w("BookmarkRepo", "Token refresh discarded: Keystore unavailable, could not verify the session; the stored session is untouched")
                    return null
                }
            }
            Log.d("BookmarkRepo", "X access token refreshed")
            resp.accessToken
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            Log.e("BookmarkRepo", "Token refresh failed: ${e.message}")
            null
        }
    }

    /**
     * Parses an RFC-3339 timestamp to epoch millis, or null when malformed — callers must
     * supply their own fallback (a 0 sentinel leaked into sorting and citation exports).
     */
    private fun parseRfc3339ToEpoch(iso: String): Long? {
        return try {
            java.time.Instant.parse(iso).toEpochMilli()
        } catch (e: Exception) {
            null
        }
    }

    private fun extractUrlAndTitle(text: String): Pair<String?, String?> {
        val url = firstCapturedLink(text)
        val title = if (url != null) {
            val before = text.substringBefore(url).trim()
            if (before.isNotEmpty()) before.take(TITLE_SNIPPET_LIMIT).let { if (before.length > TITLE_SNIPPET_LIMIT) "$it..." else it }
            else "Curio Saved Link"
        } else {
            text.take(TITLE_SNIPPET_LIMIT).let { if (text.length > TITLE_SNIPPET_LIMIT) "$it..." else it }
        }
        return title to url
    }

    private fun BookmarkEntity.toDomain(): Bookmark {
        val tagList = com.example.data.local.TagCodec.decode(tags)
        val srcType = sourceType?.let { runCatching { SourceType.valueOf(it) }.getOrNull() }
        return Bookmark(
            id = id, text = text, createdAt = createdAt, userId = userId,
            title = title, url = url, summary = summary, tags = tagList,
            category = category, imageUrl = imageUrl, ocrText = ocrText,
            isOcrScheduled = isOcrScheduled, isAnalyzed = isAnalyzed,
            sourceType = srcType, sourceId = sourceId,
            sourceTitle = sourceTitle, sourceAuthors = sourceAuthors,
            sourceAbstract = sourceAbstract, sourceExtra = sourceExtra,
            referenceCount = referenceCount, entities = entities,
            isDeepAnalyzed = isDeepAnalyzed, deepSummary = deepSummary,
            isFavorite = isFavorite, isSavedForLater = isSavedForLater,
            authorName = authorName, authorUsername = authorUsername,
            imageAltText = imageAltText, spaceId = spaceId?.takeIf { it.isNotBlank() }, notes = notes,
            savedAt = savedAt
        )
    }

    /** Inverse of [toDomain] — used by [restoreBookmarks] to re-insert a full row after an Undo. */
    private fun Bookmark.toEntity(): BookmarkEntity = BookmarkEntity(
        id = id, text = text, createdAt = createdAt, userId = userId,
        title = title, url = url, summary = summary,
        tags = com.example.data.local.TagCodec.encode(tags),
        category = category, imageUrl = imageUrl, ocrText = ocrText,
        isOcrScheduled = isOcrScheduled, isAnalyzed = isAnalyzed,
        sourceType = sourceType?.name, sourceId = sourceId,
        sourceTitle = sourceTitle, sourceAuthors = sourceAuthors,
        sourceAbstract = sourceAbstract, sourceExtra = sourceExtra,
        referenceCount = referenceCount, entities = entities,
        isDeepAnalyzed = isDeepAnalyzed, deepSummary = deepSummary,
        isFavorite = isFavorite, isSavedForLater = isSavedForLater,
        authorName = authorName, authorUsername = authorUsername,
        imageAltText = imageAltText, spaceId = spaceId, notes = notes,
        savedAt = savedAt
    )

    /**
     * Cancels the background mirror scope. Must be called when the repository is no longer
     * needed (e.g. from AppContainer.close()) to avoid leaking the supervisor coroutine.
     */
    fun close() {
        mirrorScope.cancel()
    }

    /** Parsed rule set for this Space row (cheap; tolerant of legacy/blank `rulesJson`). */
    private fun SpaceEntity.rules(): SpaceRules = SpaceRules.fromJson(rulesJson)

    private fun SpaceEntity.toDomain(): Space =
        Space(
            id = id, userId = userId, name = name, color = colorValue, icon = iconKey,
            createdAt = createdAt, description = description, isPinned = isPinned,
            sortIndex = sortIndex, rules = rules()
        )
}
