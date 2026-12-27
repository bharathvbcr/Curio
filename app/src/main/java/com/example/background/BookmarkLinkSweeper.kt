package com.example.background

import android.util.Log
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkUrlRow
import com.example.data.net.PublicHostPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.util.concurrent.TimeUnit

/**
 * Where the sweep resumes for one signed-in user: the id of the last row that user had checked,
 * persisted between cycles. A cursor stored for another user must not be visible here — a missing
 * entry starts that user's cycle at the beginning.
 */
interface SweepCursor {
    fun get(userId: String): String?
    fun set(userId: String, id: String)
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
 * Each cycle checks at most [maxChecksPerCycle] rows of [userId] only, resuming after that user's
 * cursor and wrapping around, so a large library is covered over successive cycles instead of
 * re-checking the same first rows forever. A blank [userId] checks and deletes nothing.
 */
class BookmarkLinkSweeper(
    private val dao: BookmarkDao,
    private val userId: String,
    client: OkHttpClient,
    private val cursor: SweepCursor,
    private val deleteFromCloud: suspend (List<String>) -> Unit,
    private val isPublicUrl: (HttpUrl) -> Boolean = PublicHostPolicy::isPublicHttpUrl,
    private val interRequestDelayMs: Long = INTER_REQUEST_DELAY_MS,
    private val maxChecksPerCycle: Int = MAX_CHECKS_PER_CYCLE,
    private val callTimeoutMs: Long = CALL_TIMEOUT_MS,
    private val urlDeadlineMs: Long = URL_DEADLINE_MS,
    /** Called after each local delete, so in-memory caches derived from the row can be dropped. */
    private val onRemoved: () -> Unit = {}
) {

    // Redirects are followed by hand in [isDead]: OkHttp's own follow-up (and any network
    // interceptor) only sees a hop after its socket is already connected, which is too late to
    // keep a request off a LAN host.
    // The per-call timeout is set on each call in [isDead], clamped to what is left of the URL's
    // deadline, so it is not configured on the client.
    private val client: OkHttpClient = client.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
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
        // "" is not "every user". Whitespace-only is the same: select nothing, delete nothing.
        if (userId.isBlank()) {
            onStart(0)
            return
        }
        val batch = nextBatch()
        onStart(batch.size)
        var lastChecked: String? = null
        try {
            for ((index, entry) in batch.withIndex()) {
                if (isStopped()) break
                onProgress(index, batch.size)
                val broken = checkUrlIsBroken(entry.second, isStopped)
                // A probe cut short by a stop request is inconclusive: leave the cursor before this
                // row so the next cycle checks it again, and delete nothing.
                if (isStopped()) break
                lastChecked = entry.first.id
                if (broken) {
                    // The row was chosen minutes ago; the conditional delete re-checks the user,
                    // curation and the URL at delete time, so a row edited meanwhile survives
                    // (and is not mirrored).
                    val removed = dao.deleteIfStillSweepable(entry.first.id, entry.first.url, userId)
                    if (removed > 0) {
                        onRemoved()
                        Log.w(TAG, "Dead bookmark link (404/410 on HEAD and GET). Removed.")
                        try {
                            deleteFromCloud(listOf(entry.first.id))
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            Log.e(TAG, "Failed to sync link deletion to Firestore: ${e.message}")
                        }
                    }
                }
                delay(interRequestDelayMs)
            }
        } finally {
            lastChecked?.let { cursor.set(userId, it) }
        }
    }

    /**
     * The next window of this user's sweepable rows (with their parsed URLs), in id order after their
     * cursor, wrapping around once. Read in pages of `(id, url)` and only as far as the cycle needs,
     * so a sweep never loads the library.
     */
    private suspend fun nextBatch(): List<Pair<BookmarkUrlRow, HttpUrl>> {
        if (userId.isBlank()) return emptyList()
        val after = cursor.get(userId)
        val batch = mutableListOf<Pair<BookmarkUrlRow, HttpUrl>>()
        fillBatch(batch, from = after.orEmpty()) { true }
        if (!after.isNullOrEmpty()) {
            val taken = batch.mapTo(HashSet()) { it.first.id }
            fillBatch(batch, from = "") { it.id !in taken }
        }
        return batch
    }

    /** Appends rows after [from] that [accept] and the URL policy allow, until the cycle is full. */
    private suspend fun fillBatch(
        batch: MutableList<Pair<BookmarkUrlRow, HttpUrl>>,
        from: String,
        accept: (BookmarkUrlRow) -> Boolean
    ) {
        var after = from
        while (batch.size < maxChecksPerCycle) {
            val page = dao.getSweepableBookmarks(userId, after, PAGE_SIZE)
            for (row in page) {
                if (batch.size >= maxChecksPerCycle) return
                // Curation is decided in SQL (SWEEPABLE_ROW_SQL); here only the URL is vetted.
                val url = row.url.toHttpUrlOrNull()?.takeIf(isPublicUrl) ?: continue
                if (accept(row)) batch += row to url
            }
            if (page.size < PAGE_SIZE) return
            after = page.last().id
        }
    }

    /**
     * `true` ONLY for a link confirmed dead by BOTH a HEAD and a GET on HTTP 404/410. Connection
     * refused / unresolved host / offline are transient and keep the bookmark. The whole probe
     * (HEAD + GET and every redirect hop) shares one [urlDeadlineMs] budget: a URL that outlives it
     * is inconclusive, i.e. not dead.
     */
    internal suspend fun checkUrlIsBroken(url: HttpUrl, isStopped: () -> Boolean = { false }): Boolean = withContext(Dispatchers.IO) {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(urlDeadlineMs)
        isDead(Request.Builder().url(url).head().build(), deadline, isStopped) &&
            isDead(Request.Builder().url(url).get().build(), deadline, isStopped)
    }

    /**
     * Sends [first] and follows up to [MAX_REDIRECTS] redirects, resolving each `Location` against
     * the URL that returned it and requiring it to pass [isPublicUrl] BEFORE it is sent. A redirect
     * with no usable target, into a non-public host, or beyond the cap is "not dead".
     *
     * Before every hop it honours coroutine cancellation and [isStopped] (a blocking `execute()`
     * cannot be interrupted, so the gap between hops is the only place a stop can take effect) and
     * gives up, "not dead", once [deadlineNanos] has passed. Each call's timeout is the lesser of
     * [callTimeoutMs] and the time left, so no single hop can run past the deadline either.
     */
    private suspend fun isDead(first: Request, deadlineNanos: Long, isStopped: () -> Boolean): Boolean {
        return try {
            var request = first
            var dead = false
            for (hop in 0..MAX_REDIRECTS) {
                currentCoroutineContext().ensureActive()
                if (isStopped()) return false
                val remainingMs = TimeUnit.NANOSECONDS.toMillis(deadlineNanos - System.nanoTime())
                if (remainingMs <= 0) return false
                val call = client.newCall(request)
                call.timeout().timeout(minOf(callTimeoutMs, remainingMs), TimeUnit.MILLISECONDS)
                val next = call.execute().use { response ->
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
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            false
        }
    }

    companion object {
        private const val TAG = "BookmarkLinkSweeper"

        // Bound work per cycle and pace requests so a large library can't fire a burst of requests.
        const val MAX_CHECKS_PER_CYCLE = 50
        const val INTER_REQUEST_DELAY_MS = 250L

        /** Rows read per candidate query while filling a cycle. */
        private const val PAGE_SIZE = 200

        /** Redirect hops followed after the first request; more than this and the link is "not dead". */
        const val MAX_REDIRECTS = 5

        /** Wall-clock cap for one request, so a slow-dripping server cannot hold the worker (connect/read are 5s each). */
        const val CALL_TIMEOUT_MS = 15_000L

        /** Wall-clock cap for the WHOLE probe of one URL: HEAD + GET and every redirect hop. */
        const val URL_DEADLINE_MS = 30_000L
    }
}
