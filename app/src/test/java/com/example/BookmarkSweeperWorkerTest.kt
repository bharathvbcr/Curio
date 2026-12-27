package com.example

import android.annotation.SuppressLint
import androidx.test.core.app.ApplicationProvider
import androidx.work.Data
import androidx.work.ForegroundUpdater
import androidx.work.ListenableWorker
import androidx.work.ProgressUpdater
import androidx.work.WorkerFactory
import androidx.work.WorkerParameters
import androidx.work.impl.utils.SerialExecutorImpl
import androidx.work.impl.utils.taskexecutor.TaskExecutor
import com.example.background.BookmarkLinkSweeper
import com.example.background.BookmarkSweeperWorker
import com.example.background.SweepCursor
import com.example.data.local.BookmarkEntity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookmarkSweeperWorkerTest {

    @SuppressLint("RestrictedApi")
    private fun createWorkerParameters(): WorkerParameters {
        val directExecutor = Executor { it.run() }
        val serialExecutor = SerialExecutorImpl(directExecutor)
        val taskExecutor = object : TaskExecutor {
            override fun getMainThreadExecutor(): Executor = directExecutor
            override fun getSerialTaskExecutor(): SerialExecutorImpl = serialExecutor
        }
        val workerFactory = object : WorkerFactory() {
            override fun createWorker(
                appContext: android.content.Context,
                workerClassName: String,
                workerParameters: WorkerParameters
            ): ListenableWorker? = null
        }
        return WorkerParameters(
            UUID.randomUUID(),
            Data.EMPTY,
            emptyList(),
            WorkerParameters.RuntimeExtras(),
            0,
            0,
            directExecutor,
            Dispatchers.Unconfined,
            taskExecutor,
            workerFactory,
            ProgressUpdater { _, _, _ -> throw UnsupportedOperationException() },
            ForegroundUpdater { _, _, _ -> throw UnsupportedOperationException() }
        )
    }

    private fun dnsOf(block: (String) -> List<InetAddress>): Dns = object : Dns {
        override fun lookup(hostname: String): List<InetAddress> = block(hostname)
    }

    /** The sweeper as [BookmarkSweeperWorker.doWork] wires it, over [dns] instead of the public resolver. */
    private fun productionSweeper(app: CurioApplication, dns: Dns) = BookmarkLinkSweeper(
        dao = app.appContainer.database.bookmarkDao(),
        userId = "u1",
        client = BookmarkSweeperWorker.createSweeperClient(dns = dns),
        cursor = object : SweepCursor {
            override fun get(userId: String): String? = null
            override fun set(userId: String, id: String) = Unit
        },
        deleteFromCloud = {},
        isPublicUrl = BookmarkSweeperWorker::isAllowedSweeperUrl
    )

    @Test
    fun `doWork blocks direct loopback private IPs and non-HTTP schemes without hitting server`() = runBlocking {
        val app = ApplicationProvider.getApplicationContext<CurioApplication>()
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            server.enqueue(MockResponse().setResponseCode(404))
            server.enqueue(MockResponse().setResponseCode(302).addHeader("Location", "http://127.0.0.1:${server.port}/marker-redirect"))
            server.enqueue(MockResponse().setResponseCode(404))

            val directUrl = "http://127.0.0.1:${server.port}/marker-direct"
            val redirectStartUrl = "http://127.0.0.1:${server.port}/start-redirect"
            val localhostUrl = "http://localhost:${server.port}/marker-localhost"
            val ipv6LoopbackUrl = "http://[::1]:${server.port}/marker-ipv6"
            val bookmarks = listOf(
                BookmarkEntity(id = "b_direct", text = "direct", createdAt = 1L, userId = "u1", url = directUrl),
                BookmarkEntity(id = "b_redirect", text = "redirect", createdAt = 2L, userId = "u1", url = redirectStartUrl),
                BookmarkEntity(id = "b_localhost", text = "localhost", createdAt = 3L, userId = "u1", url = localhostUrl),
                BookmarkEntity(id = "b_ipv6", text = "ipv6", createdAt = 4L, userId = "u1", url = ipv6LoopbackUrl),
                BookmarkEntity(id = "b_rfc1918_10", text = "rfc10", createdAt = 5L, userId = "u1", url = "http://10.0.0.1/internal"),
                BookmarkEntity(id = "b_rfc1918_192", text = "rfc192", createdAt = 6L, userId = "u1", url = "http://192.168.1.1/admin"),
                BookmarkEntity(id = "b_imds", text = "imds", createdAt = 7L, userId = "u1", url = "http://169.254.169.254/latest/meta-data/"),
                BookmarkEntity(id = "b_file", text = "file", createdAt = 8L, userId = "u1", url = "file:///etc/passwd"),
                BookmarkEntity(id = "b_ftp", text = "ftp", createdAt = 9L, userId = "u1", url = "ftp://example.com/resource")
            )

            // The sweep only runs for the signed-in user, whose rows these are.
            app.appContainer.tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = "u1")
            val dao = app.appContainer.database.bookmarkDao()
            dao.insertBookmarks(bookmarks)
            assertEquals("every row must be a sweep candidate", bookmarks.size, dao.getSweepableBookmarks("u1").size)

            val worker = BookmarkSweeperWorker(app, createWorkerParameters())
            val result = worker.doWork()

            assertEquals(ListenableWorker.Result.success(), result)
            assertNull(
                "No request should reach loopback MockWebServer",
                server.takeRequest(100, TimeUnit.MILLISECONDS)
            )
            assertEquals(0, server.requestCount)

            val remainingIds = dao.getAllBookmarksDirect().map { it.id }.toSet()
            assertTrue(remainingIds.containsAll(bookmarks.map { it.id }))
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `checkUrlIsBroken does not follow 302 redirect to loopback target`() = runBlocking {
        val app = ApplicationProvider.getApplicationContext<CurioApplication>()
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            server.enqueue(
                MockResponse()
                    .setResponseCode(302)
                    .addHeader("Location", "http://127.0.0.1:${server.port}/marker-redirect")
            )
            server.enqueue(MockResponse().setResponseCode(404))

            // Simulate a public host pointing to MockWebServer to test redirect suppression specifically.
            val simulatedPublicDns = dnsOf { hostname ->
                if (hostname == "public.example") {
                    listOf(InetAddress.getByName("127.0.0.1"))
                } else {
                    throw UnknownHostException(hostname)
                }
            }
            val sweeper = productionSweeper(app, simulatedPublicDns)

            val broken = sweeper.checkUrlIsBroken("http://public.example:${server.port}/start-redirect".toHttpUrl())

            assertFalse("302 redirect must be treated as intact (not deleted)", broken)
            val firstReq = server.takeRequest(100, TimeUnit.MILLISECONDS)
            assertNotNull(firstReq)
            assertEquals("HEAD", firstReq?.method)
            assertEquals("/start-redirect", firstReq?.path)
            assertNull(
                "Redirect target /marker-redirect must never be requested",
                server.takeRequest(100, TimeUnit.MILLISECONDS)
            )
            assertEquals(1, server.requestCount)
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `checkUrlIsBroken still flags 404 and 410 on allowed host as broken`() = runBlocking {
        val app = ApplicationProvider.getApplicationContext<CurioApplication>()
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            // A HEAD and a confirming GET per URL.
            repeat(2) { server.enqueue(MockResponse().setResponseCode(404)) }
            repeat(2) { server.enqueue(MockResponse().setResponseCode(410)) }

            val simulatedPublicDns = dnsOf { listOf(InetAddress.getByName("127.0.0.1")) }
            val sweeper = productionSweeper(app, simulatedPublicDns)

            assertTrue(sweeper.checkUrlIsBroken("http://public.example:${server.port}/missing".toHttpUrl()))
            assertTrue(sweeper.checkUrlIsBroken("http://public.example:${server.port}/gone".toHttpUrl()))
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `isAllowedSweeperUrl rejects private IP literals localhost and non-HTTP schemes`() {
        val blockedUrls = listOf(
            "http://127.0.0.1/test",
            "https://127.0.0.1/test",
            "http://localhost/test",
            "http://sub.localhost/test",
            "http://[::1]/test",
            "http://10.0.0.1/test",
            "http://172.16.0.1/test",
            "http://192.168.1.1/test",
            "http://169.254.169.254/latest/meta-data/",
            "http://100.64.0.1/cgnat",
            "http://0.0.0.0/any",
            "http://224.0.0.1/multicast",
            "http://[fc00::1]/ula",
            "http://[fd12:3456::1]/ula",
            "http://[fe80::1]/link-local",
            "http://2130706433/decimal-loopback",
            // Ranges only one of the two merged policies knew.
            "http://192.0.0.1/ietf",
            "http://198.18.0.1/benchmark",
            "http://[64:ff9b::7f00:1]/nat64-loopback",
            "http://[2002:7f00:1::]/6to4-loopback",
            "http://printer.local/mdns",
            "http://router.lan/lan",
            "file:///etc/passwd",
            "ftp://example.com/file",
            "javascript:alert(1)",
            "data:text/plain,hello"
        )
        for (url in blockedUrls) {
            assertFalse("Expected URL to be blocked: $url", BookmarkSweeperWorker.isAllowedSweeperUrl(url))
        }

        val allowedUrls = listOf(
            "https://example.com/article",
            "http://93.184.216.34/page",
            "https://[2606:2800:220:1:248:1893:25c8:1946]/page"
        )
        for (url in allowedUrls) {
            assertTrue("Expected URL to be allowed: $url", BookmarkSweeperWorker.isAllowedSweeperUrl(url))
        }
    }

    @Test
    fun `SafePublicDns rejects private and mixed DNS responses and allows public IPs`() {
        val privateIps = listOf(
            "127.0.0.1", "10.0.0.1", "172.16.5.1", "192.168.1.1",
            "169.254.169.254", "100.64.0.1", "100.127.255.254",
            "0.0.0.0", "224.0.0.1", "64:ff9b::a00:1", "2002:a00:1::", "::1", "::", "fc00::1", "fd00::1", "fe80::1", "ff02::1"
        )
        for (ip in privateIps) {
            val dns = BookmarkSweeperWorker.SafePublicDns(dnsOf { listOf(InetAddress.getByName(ip)) })
            val threw = try {
                dns.lookup("target.example")
                false
            } catch (_: UnknownHostException) {
                true
            }
            assertTrue("Expected SafePublicDns to reject $ip", threw)
        }

        // Mixed result containing one public IP and one private IP must be rejected.
        val mixedDns = BookmarkSweeperWorker.SafePublicDns(
            dnsOf {
                listOf(
                    InetAddress.getByName("93.184.216.34"),
                    InetAddress.getByName("10.0.0.1")
                )
            }
        )
        val mixedThrew = try {
            mixedDns.lookup("mixed.example")
            false
        } catch (_: UnknownHostException) {
            true
        }
        assertTrue("Expected SafePublicDns to reject mixed public+private DNS answers", mixedThrew)

        // Pure public IP response is allowed.
        val publicAddr = InetAddress.getByName("93.184.216.34")
        val publicDns = BookmarkSweeperWorker.SafePublicDns(dnsOf { listOf(publicAddr) })
        assertEquals(listOf(publicAddr), publicDns.lookup("public.example"))
    }
}
