package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.background.BookmarkLinkSweeper
import com.example.background.SweepCursor
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import okhttp3.Call
import okhttp3.EventListener
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

/**
 * The stale-link sweeper deletes irreversibly, so these pin down WHEN it may: only an uncurated,
 * non-manual row whose link answers 404/410 to BOTH a HEAD and a confirming GET, on a public host,
 * with the sweep rotating through the whole library instead of re-checking the same first rows.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookmarkLinkSweeperTest {

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase

    /** "METHOD /path" for every request the server saw, in arrival order. */
    private val requests = CopyOnWriteArrayList<String>()
    private val cloudDeleted = CopyOnWriteArrayList<String>()
    private var respond: (RecordedRequest) -> MockResponse = { MockResponse().setResponseCode(200) }

    private class MemoryCursor : SweepCursor {
        private val values = mutableMapOf<String, String>()
        override fun get(userId: String): String? = values[userId]
        override fun set(userId: String, id: String) { values[userId] = id }
    }

    private val cursor = MemoryCursor()

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries().build()
        server = MockWebServer().also {
            it.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    requests += "${request.method} ${request.path}"
                    return respond(request)
                }
            }
            it.start()
        }
    }

    @After
    fun teardown() {
        server.shutdown()
        db.close()
    }

    private fun row(id: String, path: String? = "/$id", url: String? = path?.let { server.url(it).toString() },
                    notes: String? = null, isFavorite: Boolean = false, isSavedForLater: Boolean = false,
                    spaceId: String? = null, userId: String = "u1") =
        BookmarkEntity(
            id = id, text = "text $id", createdAt = 1_700_000_000_000, userId = userId, url = url,
            notes = notes, isFavorite = isFavorite, isSavedForLater = isSavedForLater, spaceId = spaceId
        )

    private fun insert(vararg rows: BookmarkEntity) = runBlocking { db.bookmarkDao().insertBookmarks(rows.toList()) }

    private fun ids(): Set<String> = runBlocking { db.bookmarkDao().getAllBookmarksDirect().map { it.id }.toSet() }

    private fun sweeper(
        isPublicUrl: (HttpUrl) -> Boolean = { true },
        maxChecks: Int = 50,
        callTimeoutMs: Long = BookmarkLinkSweeper.CALL_TIMEOUT_MS,
        urlDeadlineMs: Long = BookmarkLinkSweeper.URL_DEADLINE_MS,
        client: OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(2, TimeUnit.SECONDS).readTimeout(2, TimeUnit.SECONDS).build(),
        userId: String = "u1"
    ) = BookmarkLinkSweeper(
        dao = db.bookmarkDao(),
        userId = userId,
        client = client,
        cursor = cursor,
        deleteFromCloud = { cloudDeleted += it },
        isPublicUrl = isPublicUrl,
        interRequestDelayMs = 0,
        maxChecksPerCycle = maxChecks,
        callTimeoutMs = callTimeoutMs,
        urlDeadlineMs = urlDeadlineMs
    )

    private fun runCycle(s: BookmarkLinkSweeper = sweeper()) = runBlocking { s.runCycle() }

    private fun dead() = MockResponse().setResponseCode(404)

    @Test
    fun headFalsePositiveKeepsRow() {
        insert(row("1001"))
        respond = { if (it.method == "HEAD") dead() else MockResponse().setResponseCode(200) }

        runCycle()

        assertEquals(setOf("1001"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertEquals(listOf("HEAD /1001", "GET /1001"), requests.toList())
    }

    @Test
    fun confirmedDeadUncuratedXRowIsDeletedAndMirrored() {
        insert(row("1002"))
        respond = { dead() }

        runCycle()

        assertEquals(emptySet<String>(), ids())
        assertEquals(listOf("1002"), cloudDeleted.toList())
    }

    @Test
    fun goneStatusOn410AlsoDeletes() {
        insert(row("1003"))
        respond = { MockResponse().setResponseCode(410) }

        runCycle()

        assertEquals(emptySet<String>(), ids())
    }

    @Test
    fun curatedAndManualRowsAreNeverDeletedOrEvenRequested() {
        insert(
            row("manual_abc"),
            row("2001", notes = "remember this"),
            row("2002", isFavorite = true),
            row("2003", isSavedForLater = true),
            row("2004", spaceId = "space_1")
        )
        respond = { dead() }

        runCycle()

        assertEquals(setOf("manual_abc", "2001", "2002", "2003", "2004"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertTrue("curated rows must not be probed: $requests", requests.isEmpty())
    }

    @Test
    fun blankNoteAndBlankSpaceDoNotCountAsCurated() {
        insert(row("3001", notes = "   "), row("3002", spaceId = ""))
        respond = { dead() }

        runCycle()

        assertEquals(emptySet<String>(), ids())
    }

    @Test
    fun blankNotesAndSpaceMadeOfAsciiWhitespaceAreSweptNotJustSpaces() {
        // One rule at selection AND at delete: space, tab, LF and CR are all "blank".
        insert(
            row("3101", notes = "\n"), row("3102", notes = "\t"), row("3103", notes = " "),
            row("3104", notes = " \r\n\t "), row("3105", spaceId = "\n")
        )
        respond = { dead() }

        runCycle()

        assertEquals(emptySet<String>(), ids())
    }

    @Test
    fun otherUnicodeWhitespaceCountsAsContentAndIsNeverProbedOrDeleted() {
        // The chosen rule is ASCII whitespace only; NBSP / EM SPACE are text, so the row is kept
        // (the fail-safe direction) by selection and delete alike.
        insert(row("3201", notes = " "), row("3202", notes = " "), row("3203", spaceId = " "))
        respond = { dead() }

        runCycle()

        assertEquals(setOf("3201", "3202", "3203"), ids())
        assertTrue("content-bearing rows must not be probed: $requests", requests.isEmpty())
    }

    @Test
    fun loopbackHostIsNeverRequested() {
        // The MockWebServer itself listens on loopback, so the DEFAULT host policy must refuse it.
        insert(row("4001"), row("4002", url = "http://localhost:${server.port}/4002"))
        respond = { dead() }

        runCycle(sweeper(isPublicUrl = com.example.data.net.PublicHostPolicy::isPublicHttpUrl))

        assertEquals(setOf("4001", "4002"), ids())
        assertEquals(0, server.requestCount)
    }

    @Test
    fun redirectIntoANonPublicHostIsNotFollowed() {
        insert(row("5001"))
        respond = {
            if (it.path == "/5001") MockResponse().setResponseCode(302).setHeader("Location", "/private")
            else dead()
        }

        runCycle(sweeper(isPublicUrl = { it.encodedPath != "/private" }))

        assertEquals(setOf("5001"), ids())
        assertEquals(listOf("HEAD /5001"), requests.toList())
    }

    @Test
    fun redirectIntoANonPublicHostIsRejectedBeforeAnyConnectionIsOpened() {
        // A network interceptor only runs after the socket is connected, so the guard must decide
        // from the Location header, before the next hop is dialled.
        val target = MockWebServer().also { it.start() }
        try {
            val dialled = CopyOnWriteArrayList<Int>()
            val client = OkHttpClient.Builder()
                .connectTimeout(2, TimeUnit.SECONDS).readTimeout(2, TimeUnit.SECONDS)
                .eventListener(object : EventListener() {
                    override fun connectStart(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy) {
                        dialled += inetSocketAddress.port
                    }
                })
                .build()
            insert(row("5101"))
            respond = { MockResponse().setResponseCode(302).setHeader("Location", target.url("/internal").toString()) }

            runCycle(sweeper(client = client, isPublicUrl = { it.port != target.port }))

            assertEquals(setOf("5101"), ids())
            assertEquals(listOf("HEAD /5101"), requests.toList())
            assertEquals("no connection may be opened to the redirect target", emptyList<Int>(), dialled.filter { it == target.port })
            assertEquals(0, target.requestCount)
        } finally {
            target.shutdown()
        }
    }

    @Test
    fun redirectToAPublicLocationIsFollowedAndAPermanentlyDeadTargetIsDeleted() {
        insert(row("5201"))
        respond = {
            if (it.path == "/5201") MockResponse().setResponseCode(301).setHeader("Location", "/moved/5201")
            else dead()
        }

        runCycle()

        assertEquals(emptySet<String>(), ids())
        assertEquals(listOf("HEAD /5201", "HEAD /moved/5201", "GET /5201", "GET /moved/5201"), requests.toList())
    }

    @Test
    fun aRedirectLoopIsCappedAndKeepsTheRow() {
        insert(row("5301"))
        respond = { MockResponse().setResponseCode(302).setHeader("Location", "/5301") }

        runCycle()

        assertEquals(setOf("5301"), ids())
        assertEquals("one HEAD plus at most 5 followed hops", 6, requests.size)
    }

    @Test
    fun aRedirectWithoutALocationKeepsTheRow() {
        insert(row("5401"))
        respond = { MockResponse().setResponseCode(302) }

        runCycle()

        assertEquals(setOf("5401"), ids())
    }

    @Test
    fun aSlowRedirectChainPastThePerUrlDeadlineKeepsTheRowAndIsBounded() {
        // callTimeout only bounds one execute(); the deadline bounds HEAD + GET + every hop together.
        // Unbounded, this chain (4 redirects x 250ms, then a 404, for HEAD and again for GET) is
        // confirmed dead after ~2s and the row would be deleted.
        insert(row("5801"))
        respond = {
            when (it.path) {
                "/5801" -> MockResponse().setResponseCode(302).setHeader("Location", "/h1").setHeadersDelay(250, TimeUnit.MILLISECONDS)
                "/h1" -> MockResponse().setResponseCode(302).setHeader("Location", "/h2").setHeadersDelay(250, TimeUnit.MILLISECONDS)
                "/h2" -> MockResponse().setResponseCode(302).setHeader("Location", "/h3").setHeadersDelay(250, TimeUnit.MILLISECONDS)
                "/h3" -> MockResponse().setResponseCode(302).setHeader("Location", "/h4").setHeadersDelay(250, TimeUnit.MILLISECONDS)
                else -> dead()
            }
        }

        val started = System.nanoTime()
        runCycle(sweeper(urlDeadlineMs = 600))
        val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started)

        assertEquals("a URL that outlives its deadline is not dead", setOf("5801"), ids())
        assertTrue("the whole probe must stop near the deadline, took ${elapsedMs}ms", elapsedMs < 1_500)
        assertTrue("no GET once the deadline is spent: $requests", requests.none { it.startsWith("GET") })
    }

    @Test
    fun stoppingMidChainDialsNoFurtherHopsAndLeavesTheRowAndCursorAlone() {
        insert(row("5901"))
        val stopped = java.util.concurrent.atomic.AtomicBoolean(false)
        respond = {
            stopped.set(true)
            MockResponse().setResponseCode(302).setHeader("Location", "/5901")
        }

        runBlocking { sweeper().runCycle(isStopped = { stopped.get() }) }

        assertEquals(listOf("HEAD /5901"), requests.toList())
        assertEquals(setOf("5901"), ids())
        assertNull("an interrupted row must be re-checked next cycle", cursor.get("u1"))
    }

    @Test
    fun cancellingMidChainDialsNoFurtherHops() {
        insert(row("5902"))
        val running = java.util.concurrent.atomic.AtomicReference<Job?>()
        respond = {
            running.get()?.cancel()
            MockResponse().setResponseCode(302).setHeader("Location", "/5902")
        }

        runBlocking {
            val job = launch(Dispatchers.IO, start = CoroutineStart.LAZY) { sweeper().runCycle() }
            running.set(job)
            job.start()
            job.join()
            assertTrue(job.isCancelled)
        }

        assertEquals(listOf("HEAD /5902"), requests.toList())
        assertEquals(setOf("5902"), ids())
    }

    /** Runs [change] against the stored row the first time the server sees a request for [path]. */
    private fun respondDeadAfter(path: String, change: suspend () -> Unit) {
        val fired = java.util.concurrent.atomic.AtomicBoolean(false)
        respond = {
            if (it.path == path && fired.compareAndSet(false, true)) runBlocking { change() }
            dead()
        }
    }

    @Test
    fun aRowFavouritedWhileTheCycleRunsSurvivesAndIsNotMirroredToTheCloud() {
        insert(row("5601"))
        respondDeadAfter("/5601") { db.bookmarkDao().updateFavorite("5601", true) }

        runCycle()

        assertEquals(setOf("5601"), ids())
        assertTrue(cloudDeleted.isEmpty())
    }

    @Test
    fun aRowGivenANoteWhileTheCycleRunsSurvives() {
        insert(row("5602"))
        respondDeadAfter("/5602") { db.bookmarkDao().updateNotes("5602", "keep this") }

        runCycle()

        assertEquals(setOf("5602"), ids())
        assertTrue(cloudDeleted.isEmpty())
    }

    @Test
    fun aRowSavedForLaterWhileTheCycleRunsSurvives() {
        insert(row("5603"))
        respondDeadAfter("/5603") { db.bookmarkDao().updateSavedForLater("5603", true) }

        runCycle()

        assertEquals(setOf("5603"), ids())
        assertTrue(cloudDeleted.isEmpty())
    }

    @Test
    fun aRowFiledIntoASpaceWhileTheCycleRunsSurvives() {
        insert(row("5604"))
        respondDeadAfter("/5604") { db.bookmarkDao().updateSpaceForIds(listOf("5604"), "space_1") }

        runCycle()

        assertEquals(setOf("5604"), ids())
        assertTrue(cloudDeleted.isEmpty())
    }

    @Test
    fun aRowWhoseUrlChangedWhileTheCycleRunsSurvives() {
        insert(row("5605"))
        respondDeadAfter("/5605") {
            db.bookmarkDao().insertBookmarks(listOf(row("5605", url = "https://example.com/other")))
        }

        runCycle()

        assertEquals(setOf("5605"), ids())
        assertTrue(cloudDeleted.isEmpty())
    }

    @Test
    fun conditionalDeleteRefusesManualAndCuratedRowsAndAWrongUrlButTakesAPlainOne() = runBlocking {
        val dao = db.bookmarkDao()
        val manual = row("manual_1")
        val plain = row("5701")
        val lookalike = row("manualX2") // '_' is not a wildcard: only the literal prefix is protected
        dao.insertBookmarks(listOf(manual, plain, lookalike, row("5702", isFavorite = true), row("5703", notes = "n")))

        assertEquals(0, dao.deleteIfStillSweepable("manual_1", manual.url!!, "u1"))
        assertEquals(0, dao.deleteIfStillSweepable("5702", server.url("/5702").toString(), "u1"))
        assertEquals(0, dao.deleteIfStillSweepable("5703", server.url("/5703").toString(), "u1"))
        assertEquals(0, dao.deleteIfStillSweepable("5701", "https://example.com/changed", "u1"))
        assertEquals(1, dao.deleteIfStillSweepable("5701", plain.url!!, "u1"))
        assertEquals(1, dao.deleteIfStillSweepable("manualX2", lookalike.url!!, "u1"))
        assertEquals(setOf("manual_1", "5702", "5703"), ids())
    }

    @Test
    fun selectionAndDeleteAgreeOnEveryRowShape() = runBlocking {
        // One SQL predicate backs both, so a row is selectable exactly when the conditional delete
        // would take it - for blank (space / tab / LF / CR / VT / FF) and non-blank (NBSP) alike.
        val dao = db.bookmarkDao()
        val rows = listOf(
            row("9001"), row("9002", notes = ""), row("9003", notes = " "), row("9004", notes = "\n"),
            row("9005", notes = "\t"), row("9006", notes = "\r"), row("9007", notes = "\u000B\u000C"),
            row("9008", notes = " "), row("9009", notes = "x"), row("9010", spaceId = "\t"),
            row("9011", spaceId = " "), row("9012", spaceId = "space_1"), row("9013", isFavorite = true),
            row("9014", isSavedForLater = true), row("manual_9015"), row("manualX9016"),
            row("9017", url = null)
        )
        dao.insertBookmarks(rows)

        val selected = dao.getSweepableBookmarks("u1").map { it.id }.toSet()
        val deletable = rows.filter { it.url != null && dao.deleteIfStillSweepable(it.id, it.url!!, "u1") == 1 }
            .map { it.id }.toSet()

        assertEquals(selected, deletable)
        assertEquals(
            setOf("9001", "9002", "9003", "9004", "9005", "9006", "9007", "9010", "manualX9016"),
            selected
        )
    }

    @Test
    fun aRowThatVanishedWhileTheCycleRunsIsNotMirroredToTheCloud() {
        insert(row("5606"))
        respondDeadAfter("/5606") { db.bookmarkDao().deleteBookmarks(listOf("5606")) }

        runCycle()

        assertEquals(emptySet<String>(), ids())
        assertTrue("nothing was removed by the sweeper", cloudDeleted.isEmpty())
    }

    @Test
    fun aResponseSlowerThanTheCallTimeoutIsTransientAndKeepsTheRow() {
        // Each read finishes inside readTimeout (2s) but the whole call does not finish in 300ms.
        insert(row("5501"))
        respond = { dead().setHeadersDelay(1, TimeUnit.SECONDS) }

        runCycle(sweeper(callTimeoutMs = 300))

        assertEquals(setOf("5501"), ids())
    }

    @Test
    fun transportFailureKeepsRow() {
        insert(row("6001"))
        respond = { MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AT_START) }

        runCycle()

        assertEquals(setOf("6001"), ids())
    }

    @Test
    fun malformedAndMissingUrlsAreSkippedWithoutStoppingTheSweep() {
        insert(
            row("7001", url = "not a url"),
            row("7002", url = "http://[bad"),
            row("7003", url = null),
            row("7004", url = "   "),
            row("7005")
        )
        respond = { dead() }

        runCycle()

        assertEquals(setOf("7001", "7002", "7003", "7004"), ids())
    }

    @Test
    fun emptyLibraryIsANoOp() {
        runCycle()

        assertTrue(requests.isEmpty())
        assertEquals(null, cursor.get("u1"))
    }

    @Test
    fun rotationCoversTheWholeLibraryAcrossCycles() {
        val all = (0 until 120).map { "9%03d".format(it) }
        insert(*all.map { row(it) }.toTypedArray())
        val s = sweeper(maxChecks = 50)

        fun cycle(): Set<String> {
            requests.clear()
            runCycle(s)
            return requests.map { it.substringAfterLast('/') }.toSet()
        }

        val first = cycle()
        val second = cycle()
        val third = cycle()

        assertEquals(50, first.size)
        assertEquals(50, second.size)
        assertTrue("cycle 2 must move on from cycle 1", first.intersect(second).isEmpty())
        assertEquals("three cycles must have visited every row", all.toSet(), first + second + third)
        assertEquals("all rows are alive and untouched", all.toSet(), ids())
    }

    @Test
    fun rotationSurvivesTheCursorRowBeingDeleted() {
        insert(row("8001"), row("8002"), row("8003"))
        respond = { if (it.path == "/8002") dead() else MockResponse().setResponseCode(200) }
        val s = sweeper(maxChecks = 2)

        runCycle(s) // checks 8001, 8002 (deleted); cursor now points at the deleted row
        requests.clear()
        runCycle(s)

        assertEquals(setOf("8001", "8003"), ids())
        assertEquals("resumes after the deleted row, then wraps", listOf("HEAD /8003", "HEAD /8001"), requests.toList())
    }

    @Test
    fun sweepAsBDeletesOnlyBsDeadLink() {
        insert(row("dead-a", userId = "userA"), row("dead-b", userId = "userB"))
        respond = { dead() }

        runCycle(sweeper(userId = "userB"))

        assertEquals(setOf("dead-a"), ids())
        assertEquals(listOf("dead-b"), cloudDeleted.toList())
    }

    @Test
    fun sweepAsBKeepsBsFavoriteReadLaterNoteSpaceAndManualRows() {
        insert(
            row("b-plain", userId = "userB"),
            row("b-fav", userId = "userB", isFavorite = true),
            row("b-later", userId = "userB", isSavedForLater = true),
            row("b-note", userId = "userB", notes = "keep"),
            row("b-space", userId = "userB", spaceId = "space_1"),
            row("manual_b", userId = "userB")
        )
        respond = { dead() }

        runCycle(sweeper(userId = "userB"))

        assertEquals(setOf("b-fav", "b-later", "b-note", "b-space", "manual_b"), ids())
        assertEquals(listOf("b-plain"), cloudDeleted.toList())
        assertTrue(
            "curated rows must not be probed: $requests",
            requests.none { req ->
                req.contains("/b-fav") || req.contains("/b-later") || req.contains("/b-note") ||
                    req.contains("/b-space") || req.contains("/manual_b")
            }
        )
    }

    @Test
    fun blankUserIdRemovesNothingAndRecordsNoCloudDelete() {
        insert(row("blank-target", userId = "userA"), row("empty-owner", userId = ""))
        respond = { dead() }

        runCycle(sweeper(userId = ""))
        runCycle(sweeper(userId = " \t\n "))

        assertEquals(setOf("blank-target", "empty-owner"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertTrue(requests.isEmpty())
    }

    @Test
    fun deleteIfStillSweepableRejectsADifferentUser() = runBlocking {
        val dao = db.bookmarkDao()
        val a = row("row-a", userId = "userA")
        dao.insertBookmarks(listOf(a))

        assertEquals(0, dao.deleteIfStillSweepable(a.id, a.url!!, "userB"))
        assertEquals(setOf("row-a"), ids())
        assertEquals(1, dao.deleteIfStillSweepable(a.id, a.url!!, "userA"))
    }

    @Test
    fun cursorStoredForADoesNotSkipBsOnlyRow() {
        insert(
            row("a0", userId = "userA"),
            row("a1", userId = "userA"),
            row("b-only", userId = "userB")
        )
        cursor.set("userA", "a0")
        respond = { MockResponse().setResponseCode(200) }

        runCycle(sweeper(userId = "userB", maxChecks = 1))

        assertTrue("B's only row must be checked: $requests", requests.any { it.contains("/b-only") })
        assertEquals("A's cursor must stay A's", "a0", cursor.get("userA"))
        assertEquals("b-only", cursor.get("userB"))
        assertEquals(setOf("a0", "a1", "b-only"), ids())
    }

    @Test
    fun injectedUserIdCannotDeleteBobAndExactOddIdDeletesOnlyItself() = runBlocking {
        val injected = "alice' OR '1'='1"
        val payloads = listOf(
            injected,
            "alice' OR 1=1--",
            "x' OR userId='bob",
            "bob' OR '1'='1",
            "' OR 1=1 --",
            "alice'; DELETE FROM bookmarks WHERE '1'='1",
            "%",
            "_"
        )
        val dao = db.bookmarkDao()
        dao.insertBookmarks(
            listOf(
                row("bob-row", userId = "bob"),
                row("bob-fav", userId = "bob", isFavorite = true),
                row("alice-row", userId = "alice")
            )
        )
        respond = { dead() }

        for (payload in payloads) {
            assertEquals(emptyList<String>(), dao.getSweepableBookmarks(payload).map { it.id })
            assertEquals(0, dao.deleteIfStillSweepable("bob-row", server.url("/bob-row").toString(), payload))
            requests.clear()
            sweeper(userId = payload).runCycle()
        }

        assertEquals(setOf("bob-row", "bob-fav", "alice-row"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertTrue("an unbound predicate would have probed Bob: $requests", requests.isEmpty())

        dao.insertBookmarks(listOf(row("odd-row", userId = injected)))
        assertEquals(listOf("odd-row"), dao.getSweepableBookmarks(injected).map { it.id })
        sweeper(userId = injected).runCycle()

        assertEquals(setOf("bob-row", "bob-fav", "alice-row"), ids())
        assertEquals(listOf("odd-row"), cloudDeleted.toList())

        cloudDeleted.clear()
        sweeper(userId = "bob").runCycle()
        assertEquals(setOf("bob-fav", "alice-row"), ids())
        assertEquals(listOf("bob-row"), cloudDeleted.toList())
    }

    @Test
    fun unicodeAndPaddedUserIdsDoNotSweepEachOther() {
        val exact = "λ-書籍"
        val trailed = "λ-書籍 "
        val lead = " λ-書籍"
        insert(
            row("exact", userId = exact),
            row("trailed", userId = trailed),
            row("lead", userId = lead),
            row("alice", userId = "alice"),
            row("Alice", userId = "Alice")
        )
        respond = { dead() }

        runCycle(sweeper(userId = exact))
        assertEquals(setOf("trailed", "lead", "alice", "Alice"), ids())
        assertEquals(listOf("exact"), cloudDeleted.toList())

        cloudDeleted.clear()
        requests.clear()
        runCycle(sweeper(userId = trailed))
        assertEquals(setOf("lead", "alice", "Alice"), ids())
        assertEquals(listOf("trailed"), cloudDeleted.toList())

        cloudDeleted.clear()
        requests.clear()
        runCycle(sweeper(userId = "alice"))
        assertEquals(setOf("lead", "Alice"), ids())
        assertEquals(listOf("alice"), cloudDeleted.toList())

        cloudDeleted.clear()
        runCycle(sweeper(userId = lead))
        assertEquals(setOf("Alice"), ids())
        assertEquals(listOf("lead"), cloudDeleted.toList())
    }

    @Test
    fun blankUserIdsDeleteNothingAndAliceDoesNotSweepPaddedAlice() {
        val blanks = listOf("", " ", "\t", "\n", "\r", " \t\n ", "\u000B", "\u000C", " \t\n\r\u000B\u000C")
        insert(
            row("empty-owner", userId = ""),
            row("space-owner", userId = " "),
            row("tab-owner", userId = "\t"),
            row("mix-owner", userId = " \t\n\r\u000B\u000C"),
            row("alice-row", userId = "alice"),
            row("lead-alice", userId = " alice"),
            row("trail-alice", userId = "alice "),
            row("alice-tab", userId = "alice\t")
        )
        respond = { dead() }

        for (blank in blanks) {
            var started: Int? = null
            runBlocking { sweeper(userId = blank).runCycle(onStart = { started = it }) }
            assertEquals("blank user must not select a batch: ${blank.toList()}", 0, started)
            assertNull(cursor.get(blank))
        }

        assertEquals(
            setOf("empty-owner", "space-owner", "tab-owner", "mix-owner", "alice-row", "lead-alice", "trail-alice", "alice-tab"),
            ids()
        )
        assertTrue(cloudDeleted.isEmpty())
        assertTrue(requests.isEmpty())

        runCycle(sweeper(userId = "alice"))
        assertEquals(
            setOf("empty-owner", "space-owner", "tab-owner", "mix-owner", "lead-alice", "trail-alice", "alice-tab"),
            ids()
        )
        assertEquals(listOf("alice-row"), cloudDeleted.toList())

        cloudDeleted.clear()
        runCycle(sweeper(userId = " alice"))
        assertEquals(listOf("lead-alice"), cloudDeleted.toList())
        assertTrue(ids().contains("trail-alice"))
        assertTrue(ids().contains("empty-owner"))

        cloudDeleted.clear()
        runCycle(sweeper(userId = "alice "))
        assertEquals(listOf("trail-alice"), cloudDeleted.toList())
        assertTrue(ids().contains("alice-tab"))

        cloudDeleted.clear()
        runCycle(sweeper(userId = "alice\t"))
        assertEquals(listOf("alice-tab"), cloudDeleted.toList())
        assertEquals(setOf("empty-owner", "space-owner", "tab-owner", "mix-owner"), ids())
    }

    @Test
    fun deleteIfStillSweepableRemovesZeroForTheWrongUserAndOneForTheRightUser() = runBlocking {
        val dao = db.bookmarkDao()
        val alice = row("same", userId = "alice")
        val bob = row("bob-row", userId = "bob")
        val trailed = row("trail-row", userId = "alice ")
        dao.insertBookmarks(listOf(alice, bob, trailed))
        val url = alice.url!!

        assertEquals(0, dao.deleteIfStillSweepable("same", url, "bob"))
        assertEquals(0, dao.deleteIfStillSweepable("same", url, "alice' OR '1'='1"))
        assertEquals(0, dao.deleteIfStillSweepable("same' OR '1'='1", url, "alice"))
        assertEquals(0, dao.deleteIfStillSweepable("same", url, " alice"))
        assertEquals(0, dao.deleteIfStillSweepable("same", url, "alice "))
        assertEquals(0, dao.deleteIfStillSweepable("same", url, "Alice"))
        assertEquals(0, dao.deleteIfStillSweepable("same", url, ""))
        assertEquals(0, dao.deleteIfStillSweepable("same", url, " "))
        assertEquals(0, dao.deleteIfStillSweepable("bob-row", bob.url!!, "alice"))
        assertEquals(0, dao.deleteIfStillSweepable("trail-row", trailed.url!!, "alice"))
        assertEquals(setOf("same", "bob-row", "trail-row"), ids())

        assertEquals(1, dao.deleteIfStillSweepable("same", url, "alice"))
        assertEquals(setOf("bob-row", "trail-row"), ids())
        assertEquals(1, dao.deleteIfStillSweepable("bob-row", bob.url!!, "bob"))
        assertEquals(1, dao.deleteIfStillSweepable("trail-row", trailed.url!!, "alice "))
        assertEquals(emptySet<String>(), ids())
    }

    @Test
    fun signedInUserKeepsCuratedRowsSweepsAsciiBlankNotesAndKeepsNbspNote() {
        insert(
            row("fav", userId = "alice", isFavorite = true),
            row("later", userId = "alice", isSavedForLater = true),
            row("note", userId = "alice", notes = "keep me"),
            row("space", userId = "alice", spaceId = "space_9"),
            row("manual_kept", userId = "alice"),
            row("spaces-tabs", userId = "alice", notes = " \t "),
            row("tabs-only", userId = "alice", notes = "\t\t"),
            row("nbsp-note", userId = "alice", notes = "\u00A0"),
            row("bob-plain", userId = "bob")
        )
        respond = { dead() }

        runCycle(sweeper(userId = "alice"))

        assertEquals(
            setOf("fav", "later", "note", "space", "manual_kept", "nbsp-note", "bob-plain"),
            ids()
        )
        assertEquals(listOf("spaces-tabs", "tabs-only"), cloudDeleted.toList())
        assertTrue(
            "curated, NBSP, manual, and Bob must not be probed: $requests",
            requests.none { req ->
                val path = req.substringAfter(' ')
                path == "/fav" || path == "/later" || path == "/note" || path == "/space" ||
                    path == "/manual_kept" || path == "/nbsp-note" || path == "/bob-plain"
            }
        )
    }

    @Test
    fun stopAfterConfirmedDeadAndBeforeDeleteLeavesTheRow() {
        insert(row("dead-stop", userId = "alice"), row("later-row", userId = "alice"), row("bob-row", userId = "bob"))
        // Before both of Alice's ids, so the cycle's first probe is dead-stop and later-row is
        // reached only if the stop check fails to abort before the delete.
        cursor.set("alice", "aaa")
        val stopped = java.util.concurrent.atomic.AtomicBoolean(false)
        respond = {
            if (it.method == "GET" && it.path == "/dead-stop") stopped.set(true)
            dead()
        }

        runBlocking { sweeper(userId = "alice").runCycle(isStopped = { stopped.get() }) }

        assertEquals(listOf("HEAD /dead-stop", "GET /dead-stop"), requests.toList())
        assertEquals(setOf("dead-stop", "later-row", "bob-row"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertEquals("an interrupted probe must not advance the cursor", "aaa", cursor.get("alice"))
        assertNull(cursor.get("bob"))
    }

    @Test
    fun cancelAfterConfirmedDeadAndBeforeDeleteLeavesTheRow() {
        insert(row("dead-cancel", userId = "alice"), row("other-alice", userId = "alice"), row("bob-row", userId = "bob"))
        val running = java.util.concurrent.atomic.AtomicReference<Job?>()
        respond = {
            if (it.method == "GET" && it.path == "/dead-cancel") running.get()?.cancel()
            dead()
        }

        runBlocking {
            val job = launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
                sweeper(userId = "alice").runCycle()
            }
            running.set(job)
            job.start()
            job.join()
            assertTrue(job.isCancelled)
        }

        assertTrue("GET must have run before cancel: $requests", requests.any { it == "GET /dead-cancel" })
        assertEquals(setOf("dead-cancel", "other-alice", "bob-row"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertNull(cursor.get("alice"))
    }

    @Test
    fun aliceCursorDoesNotHideBobsOnlyRowAndAliceRemainsAfterBobIsSwept() {
        // Bob's id sorts last. An unfiltered window of 1 that resumed from Alice's cursor would
        // check Alice and never reach Bob; a per-user query cannot see that cursor.
        insert(
            row("m-alice", userId = "alice"),
            row("m-alice-2", userId = "alice"),
            row("z-bob", userId = "bob")
        )
        cursor.set("alice", "m-alice")
        respond = { dead() }

        runCycle(sweeper(userId = "bob", maxChecks = 1))

        assertEquals(listOf("HEAD /z-bob", "GET /z-bob"), requests.toList())
        assertEquals(setOf("m-alice", "m-alice-2"), ids())
        assertEquals(listOf("z-bob"), cloudDeleted.toList())
        assertEquals("m-alice", cursor.get("alice"))
        assertEquals("z-bob", cursor.get("bob"))

        requests.clear()
        cloudDeleted.clear()
        respond = { MockResponse().setResponseCode(200) }
        runCycle(sweeper(userId = "alice", maxChecks = 1))

        assertEquals(listOf("HEAD /m-alice-2"), requests.toList())
        assertEquals(setOf("m-alice", "m-alice-2"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertEquals("m-alice-2", cursor.get("alice"))
    }

    @Test
    fun sameBookmarkIdIsReplacedSoTheSweepFollowsTheStoredUser() {
        // Identity card ft-7f26d63d00b36d667abdf768e8bac949: the primary key is id alone, so the
        // second insert replaces the first. Two accounts cannot share one bookmark id. Not a
        // sweeper-scope failure — the sweep may touch only the user who is actually stored.
        insert(row("shared-id", userId = "alice", url = server.url("/from-alice").toString()))
        insert(row("shared-id", userId = "bob", url = server.url("/from-bob").toString()))
        val stored = runBlocking { db.bookmarkDao().getAllBookmarksDirect() }
        assertEquals(1, stored.size)
        assertEquals("bob", stored.single().userId)
        assertEquals(server.url("/from-bob").toString(), stored.single().url)

        respond = { dead() }
        runCycle(sweeper(userId = "alice"))
        assertEquals(setOf("shared-id"), ids())
        assertTrue(cloudDeleted.isEmpty())
        assertTrue(requests.isEmpty())

        runCycle(sweeper(userId = "bob"))
        assertEquals(emptySet<String>(), ids())
        assertEquals(listOf("shared-id"), cloudDeleted.toList())
        assertEquals(listOf("HEAD /from-bob", "GET /from-bob"), requests.toList())
    }
}
