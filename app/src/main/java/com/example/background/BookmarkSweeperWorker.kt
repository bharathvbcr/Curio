package com.example.background

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.example.CurioApplication
import com.example.notifications.CurioTask
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit

/**
 * Background stale-link cleanup. Runs one sweep pass per invocation; periodicity is owned by
 * WorkManager (see [BookmarkSweeperScheduler]) rather than an in-process loop, which is why this
 * replaced the old foreground `Service` — the work is non-urgent maintenance, not something that
 * warrants a persistent foreground notification.
 *
 * Only DEFINITIVELY dead links (HTTP 404/410) are removed. A connection failure is usually transient
 * (device offline / DNS hiccup) and must NOT delete the user's bookmark — doing so was silent data
 * loss whenever the device was offline.
 *
 * SECURITY: only public `http`/`https` hosts with non-private resolved IPs are probed, and
 * automatic redirect following is disabled so untrusted bookmarks or `3xx` redirects cannot trigger
 * background requests to loopback, link-local, or private-network endpoints. Blocked URLs are
 * treated as intact (`false`) so local/intranet bookmarks are preserved rather than deleted.
 *
 * PRIVACY: no AI/cloud enrichment runs here. Per Curio's privacy model, third-party content
 * processing only happens in the foreground with the user present.
 */
class BookmarkSweeperWorker(
    appContext: Context,
    params: WorkerParameters
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val app = applicationContext as? CurioApplication ?: return Result.success()
        val appContainer = app.appContainer
        val db = appContainer.database
        val okHttpClient = createSweeperClient()

        return try {
            Log.d(TAG, "Background link-validation sweep started…")

            // Bound the work: only rows with a URL, capped per cycle, paced between requests.
            val toCheck = db.bookmarkDao().getAllBookmarksDirect()
                .filter { !it.url.isNullOrBlank() }
                .take(MAX_CHECKS_PER_CYCLE)

            // Surface the sweep in Curio's single live activity (no-op when nothing to check).
            val activity = appContainer.curioActivityController
            if (toCheck.isNotEmpty()) activity.taskStarted(CurioTask.SWEEP)
            try {
                for ((index, entity) in toCheck.withIndex()) {
                    if (isStopped) break
                    activity.taskProgress(CurioTask.SWEEP, index, toCheck.size)
                    val url = entity.url ?: continue
                    if (checkUrlIsBroken(okHttpClient, url)) {
                        Log.w(TAG, "Dead bookmark link (404/410): $url. Removing.")
                        db.bookmarkDao().deleteBookmarks(listOf(entity.id))
                        try {
                            appContainer.firebaseSyncManager.deleteBookmarks(listOf(entity.id))
                        } catch (e: Exception) {
                            Log.e(TAG, "Failed to sync link deletion to Firestore: ${e.message}")
                        }
                    }
                    delay(INTER_REQUEST_DELAY_MS)
                }
            } finally {
                if (toCheck.isNotEmpty()) activity.taskFinished(CurioTask.SWEEP)
            }
            Result.success()
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Error during background sweep, will retry: ${e.message}", e)
            Result.retry()
        }
    }

    internal suspend fun checkUrlIsBroken(client: OkHttpClient, urlString: String): Boolean {
        val parsedUrl = urlString.toHttpUrlOrNull() ?: return false
        if (!isAllowedSweeperHost(parsedUrl.host)) return false

        return withContext(Dispatchers.IO) {
            try {
                val request = Request.Builder()
                    .url(parsedUrl)
                    .head()
                    .build()
                client.newCall(request).execute().use { response ->
                    val code = response.code
                    code == 404 || code == 410
                }
            } catch (e: Exception) {
                // Connection refused / unresolved host / blocked private address / offline are
                // treated as intact (false) so a temporary blip or local bookmark never deletes
                // the user's data.
                false
            }
        }
    }

    /**
     * Custom [Dns] that delegates resolution and rejects any host whose resolved addresses include
     * loopback, link-local, site-local/RFC 1918, unspecified, multicast, CGNAT, or IPv6 ULA IPs.
     */
    internal class SafePublicDns(
        private val delegate: Dns = Dns.SYSTEM
    ) : Dns {
        override fun lookup(hostname: String): List<InetAddress> {
            val normalized = hostname.trim().trimEnd('.').lowercase()
            if (normalized.isEmpty() || normalized == "localhost" || normalized.endsWith(".localhost")) {
                throw UnknownHostException("Blocked non-public host: $hostname")
            }
            val addresses = delegate.lookup(hostname)
            if (addresses.isEmpty() || addresses.any { !isPublicAddress(it) }) {
                throw UnknownHostException("Blocked non-public address for host: $hostname")
            }
            return addresses
        }
    }

    companion object {
        private const val TAG = "BookmarkSweeperWorker"
        // Bound work per cycle and pace requests so a large library can't fire a burst of HEADs.
        private const val MAX_CHECKS_PER_CYCLE = 50
        private const val INTER_REQUEST_DELAY_MS = 250L

        internal fun createSweeperClient(dns: Dns = SafePublicDns()): OkHttpClient =
            OkHttpClient.Builder()
                .connectTimeout(5, TimeUnit.SECONDS)
                .readTimeout(5, TimeUnit.SECONDS)
                .dns(dns)
                .followRedirects(false)
                .followSslRedirects(false)
                .build()

        internal fun isAllowedSweeperUrl(urlString: String): Boolean {
            val httpUrl = urlString.toHttpUrlOrNull() ?: return false
            if (httpUrl.scheme != "http" && httpUrl.scheme != "https") return false
            return isAllowedSweeperHost(httpUrl.host)
        }

        internal fun isAllowedSweeperHost(host: String): Boolean {
            val normalized = host.trim().removePrefix("[").removeSuffix("]").trimEnd('.').lowercase()
            if (normalized.isEmpty() || normalized == "localhost" || normalized.endsWith(".localhost")) {
                return false
            }
            // Check canonical and non-canonical IPv4 literals (decimal, octal, hex, shorthand)
            // before touching the network stack.
            val ipv4Bytes = parseIPv4LiteralBytes(normalized)
            if (ipv4Bytes != null) {
                return isPublicIPv4Bytes(ipv4Bytes)
            }
            // Check IPv6 literals before touching the network stack.
            if (normalized.contains(':')) {
                val addr = try {
                    InetAddress.getByName(normalized)
                } catch (_: Exception) {
                    return false
                }
                return isPublicAddress(addr)
            }
            return true
        }

        /**
         * Parses canonical (`127.0.0.1`) and non-canonical POSIX/WHATWG IPv4 literals
         * (`2130706433`, `0x7f000001`, `0177.0.0.1`, `127.1`) into 4 raw bytes without DNS.
         * Returns `null` for regular domain names.
         */
        private fun parseIPv4LiteralBytes(host: String): ByteArray? {
            if (host.isEmpty() || host.contains(':')) return null
            val parts = host.split('.')
            if (parts.isEmpty() || parts.size > 4) return null

            val numbers = LongArray(parts.size)
            for (i in parts.indices) {
                val part = parts[i]
                if (part.isEmpty()) return null
                val parsed = when {
                    part.startsWith("0x") -> part.substring(2).toLongOrNull(16)
                    part.length > 1 && part.startsWith("0") -> part.substring(1).toLongOrNull(8)
                    else -> part.toLongOrNull(10)
                } ?: return null
                if (parsed < 0) return null
                numbers[i] = parsed
            }

            // All parts except the last must fit in 0..255; the last part carries the remaining bytes.
            for (i in 0 until numbers.size - 1) {
                if (numbers[i] > 255L) return null
            }
            val lastMax = (1L shl (8 * (5 - numbers.size))) - 1L
            if (numbers.last() > lastMax) return null

            var value = numbers.last()
            for (i in 0 until numbers.size - 1) {
                value = value or (numbers[i] shl (8 * (3 - i)))
            }
            return byteArrayOf(
                ((value ushr 24) and 0xFF).toByte(),
                ((value ushr 16) and 0xFF).toByte(),
                ((value ushr 8) and 0xFF).toByte(),
                (value and 0xFF).toByte()
            )
        }

        internal fun isPublicAddress(address: InetAddress): Boolean {
            if (address.isLoopbackAddress ||
                address.isLinkLocalAddress ||
                address.isSiteLocalAddress ||
                address.isAnyLocalAddress ||
                address.isMulticastAddress
            ) {
                return false
            }
            return when (address) {
                is Inet4Address -> isPublicIPv4Bytes(address.address)
                is Inet6Address -> isPublicIPv6Bytes(address.address)
                else -> false
            }
        }

        private fun isPublicIPv4Bytes(bytes: ByteArray): Boolean {
            if (bytes.size != 4) return false
            val b0 = bytes[0].toInt() and 0xFF
            val b1 = bytes[1].toInt() and 0xFF
            val b2 = bytes[2].toInt() and 0xFF

            if (b0 == 0) return false                                   // 0.0.0.0/8 ("This network")
            if (b0 == 10) return false                                  // 10.0.0.0/8 (RFC 1918)
            if (b0 == 100 && (b1 and 0xC0) == 64) return false          // 100.64.0.0/10 (CGNAT, RFC 6598)
            if (b0 == 127) return false                                 // 127.0.0.0/8 (Loopback)
            if (b0 == 169 && b1 == 254) return false                    // 169.254.0.0/16 (Link-local)
            if (b0 == 172 && (b1 and 0xF0) == 16) return false          // 172.16.0.0/12 (RFC 1918)
            if (b0 == 192 && b1 == 0 && b2 == 0) return false           // 192.0.0.0/24 (IETF protocol)
            if (b0 == 192 && b1 == 168) return false                    // 192.168.0.0/16 (RFC 1918)
            if (b0 == 198 && (b1 and 0xFE) == 18) return false          // 198.18.0.0/15 (Benchmarking)
            if (b0 >= 224) return false                                 // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
            return true
        }

        private fun isPublicIPv6Bytes(bytes: ByteArray): Boolean {
            if (bytes.size != 16) return false
            val b0 = bytes[0].toInt() and 0xFF
            val b1 = bytes[1].toInt() and 0xFF

            // Unspecified ::/128 or loopback ::1/128
            val first15Zero = (0 until 15).all { bytes[it].toInt() == 0 }
            if (first15Zero && (bytes[15].toInt() == 0 || bytes[15].toInt() == 1)) return false

            // IPv4-mapped IPv6 ::ffff:0:0/96 — validate embedded IPv4 address
            val isIpv4Mapped = (0 until 10).all { bytes[it].toInt() == 0 } &&
                (bytes[10].toInt() and 0xFF) == 0xFF &&
                (bytes[11].toInt() and 0xFF) == 0xFF
            if (isIpv4Mapped) {
                return isPublicIPv4Bytes(bytes.copyOfRange(12, 16))
            }

            if ((b0 and 0xFE) == 0xFC) return false                     // fc00::/7 (Unique Local Address)
            if (b0 == 0xFE && (b1 and 0xC0) == 0x80) return false       // fe80::/10 (Link-local)
            if (b0 == 0xFE && (b1 and 0xC0) == 0xC0) return false       // fec0::/10 (Deprecated site-local)
            if (b0 == 0xFF) return false                                // ff00::/8 (Multicast)
            return true
        }
    }
}
