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
import java.util.concurrent.TimeUnit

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
 *   redirect into a non-public host (each `Location` is vetted before it is dialled), so a LAN device
 *   answering 404 can never condemn a public link;
 * - BOTH a HEAD and a confirming GET answer 404/410 (some servers answer 404 to HEAD while serving
 *   GET normally). Any transport error is transient and keeps the row;
 * - it is STILL uncurated and still has the probed URL at the moment of deletion
 *   ([BookmarkDao.deleteIfStillSweepable]), since a cycle can run for minutes.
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
    private val maxChecksPerCycle: Int = MAX_CHECKS_PER_CYCLE,
    callTimeoutMs: Long = CALL_TIMEOUT_MS
) {

    // Redirects are followed by hand in [isDead]: OkHttp's own follow-up (and any network
    // interceptor) only sees a hop after its socket is already connected, which is too late to
    // keep a request off a LAN host.
    private val client: OkHttpClient = client.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
        .callTimeout(callTimeoutMs, TimeUnit.MILLISECONDS)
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
                    // The row was chosen minutes ago; the conditional delete re-checks curation and
                    // the URL at delete time, so a row edited meanwhile survives (and is not mirrored).
                    val removed = entry.first.url?.let { dao.deleteIfStillSweepable(entry.first.id, it) } ?: 0
                    if (removed > 0) {
                        Log.w(TAG, "Dead bookmark link (404/410 on HEAD and GET). Removed.")
                        try {
                            deleteFromCloud(listOf(entry.first.id))
                        } catch (e: Exception) {
                            Log.e(TAG, "Failed to sync link deletion to Firestore: ${e.message}")
                        }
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

    /**
     * Sends [first] and follows up to [MAX_REDIRECTS] redirects, resolving each `Location` against
     * the URL that returned it and requiring it to pass [isPublicUrl] BEFORE it is sent. A redirect
     * with no usable target, into a non-public host, or beyond the cap is "not dead".
     */
    private fun isDead(first: Request): Boolean =
        try {
            var request = first
            var dead = false
            for (hop in 0..MAX_REDIRECTS) {
                val next = client.newCall(request).execute().use { response ->
                    if (!response.isRedirect) {
                        dead = response.code == 404 || response.code == 410
                        return@use null
                    }
                    response.header("Location")?.let { response.request.url.resolve(it) }
                } ?: break
                if (!isPublicUrl(next)) break
                request = request.newBuilder().url(next).build()
            }
            dead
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

        /** Redirect hops followed after the first request; more than this and the link is "not dead". */
        const val MAX_REDIRECTS = 5

        /** Wall-clock cap for one request, so a slow-dripping server cannot hold the worker (connect/read are 5s each). */
        const val CALL_TIMEOUT_MS = 15_000L
    }
}
