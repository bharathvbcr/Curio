package com.example.background

import android.util.Log
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkEntity
import com.example.data.net.PublicHostPolicy
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException

/** Where the sweep resumes: the id of the last row checked, persisted between cycles. */
interface SweepCursor {
    fun get(): String?
    fun set(id: String)
}

/**
 * One bounded stale-link sweep over the device's bookmarks (see [BookmarkSweeperWorker]).
 *
 * Deletion is irreversible, so a row is removed ONLY when all of these hold:
 * - it is not user-curated — manually added (`manual_` id), or carrying notes, a favourite / saved
 *   flag or a Space — such rows are never even probed;
 * - its URL is http(s) on a public host ([PublicHostPolicy]); the check also refuses to follow a
 *   redirect into a non-public host, so a LAN device answering 404 can never condemn a public link;
 * - BOTH a HEAD and a confirming GET answer 404/410 (some servers answer 404 to HEAD while serving
 *   GET normally). Any transport error is transient and keeps the row.
 *
 * Each cycle checks at most [maxChecksPerCycle] rows, resuming after the id stored in [cursor] and
 * wrapping around, so a large library is covered over successive cycles instead of re-checking the
 * same first rows forever.
 */
class BookmarkLinkSweeper(
    private val dao: BookmarkDao,
    client: OkHttpClient,
    private val cursor: SweepCursor,
    private val deleteFromCloud: suspend (List<String>) -> Unit,
    private val isPublicUrl: (HttpUrl) -> Boolean = PublicHostPolicy::isPublicHttpUrl,
    private val interRequestDelayMs: Long = INTER_REQUEST_DELAY_MS,
    private val maxChecksPerCycle: Int = MAX_CHECKS_PER_CYCLE
) {

    private val client: OkHttpClient = client.newBuilder()
        .addNetworkInterceptor { chain ->
            // Network interceptors see every hop of a redirect chain, not only the first request.
            if (!isPublicUrl(chain.request().url)) throw IOException("redirect target is not a public host")
            chain.proceed(chain.request())
        }
        .build()

    /**
     * Runs one cycle. [onStart] receives the number of rows about to be checked (possibly 0);
     * [onProgress] receives (index, total) before each check.
     */
    suspend fun runCycle(
        isStopped: () -> Boolean = { false },
        onStart: (Int) -> Unit = {},
        onProgress: (Int, Int) -> Unit = { _, _ -> }
    ) {
        val batch = nextBatch()
        onStart(batch.size)
        var lastChecked: String? = null
        try {
            for ((index, entry) in batch.withIndex()) {
                if (isStopped()) break
                onProgress(index, batch.size)
                lastChecked = entry.first.id
                if (checkUrlIsBroken(entry.second)) {
                    Log.w(TAG, "Dead bookmark link (404/410 on HEAD and GET). Removing.")
                    dao.deleteBookmarks(listOf(entry.first.id))
                    try {
                        deleteFromCloud(listOf(entry.first.id))
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed to sync link deletion to Firestore: ${e.message}")
                    }
                }
                delay(interRequestDelayMs)
            }
        } finally {
            lastChecked?.let(cursor::set)
        }
    }

    /** The next window of sweepable rows (with their parsed URLs), in id order starting after the cursor. */
    private suspend fun nextBatch(): List<Pair<BookmarkEntity, HttpUrl>> {
        val sweepable = dao.getAllBookmarksDirect()
            .mapNotNull { entity -> sweepableUrl(entity)?.let { entity to it } }
            .sortedBy { it.first.id }
        if (sweepable.isEmpty()) return emptyList()
        val after = cursor.get()
        val start = if (after == null) 0 else sweepable.indexOfFirst { it.first.id > after }.coerceAtLeast(0)
        return List(minOf(maxChecksPerCycle, sweepable.size)) { sweepable[(start + it) % sweepable.size] }
    }

    private fun sweepableUrl(entity: BookmarkEntity): HttpUrl? {
        if (entity.id.startsWith(MANUAL_ID_PREFIX) || isCurated(entity)) return null
        val url = entity.url?.toHttpUrlOrNull() ?: return null
        return url.takeIf(isPublicUrl)
    }

    private fun isCurated(entity: BookmarkEntity): Boolean =
        !entity.notes.isNullOrBlank() || entity.isFavorite || entity.isSavedForLater || !entity.spaceId.isNullOrBlank()

    /**
     * `true` ONLY for a link confirmed dead by BOTH a HEAD and a GET on HTTP 404/410. Connection
     * refused / unresolved host / offline are transient and keep the bookmark.
     */
    private suspend fun checkUrlIsBroken(url: HttpUrl): Boolean = withContext(Dispatchers.IO) {
        isDead(Request.Builder().url(url).head().build()) && isDead(Request.Builder().url(url).get().build())
    }

    private fun isDead(request: Request): Boolean =
        try {
            client.newCall(request).execute().use { it.code == 404 || it.code == 410 }
        } catch (e: Exception) {
            false
        }

    companion object {
        private const val TAG = "BookmarkLinkSweeper"

        /** Mirrors `BookmarkRepositoryImpl.MANUAL_BOOKMARK_PREFIX` (private there). */
        private const val MANUAL_ID_PREFIX = "manual_"

        // Bound work per cycle and pace requests so a large library can't fire a burst of requests.
        const val MAX_CHECKS_PER_CYCLE = 50
        const val INTER_REQUEST_DELAY_MS = 250L
    }
}
