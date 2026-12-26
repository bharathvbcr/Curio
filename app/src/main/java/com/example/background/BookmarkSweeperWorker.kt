package com.example.background

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.example.CurioApplication
import com.example.data.net.PublicHostPolicy
import com.example.notifications.CurioTask
import okhttp3.Dns
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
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
 * The sweep rules (definitive 404/410 on both HEAD and GET only, never curated or manual rows,
 * public hosts only, rotation across cycles) live in [BookmarkLinkSweeper]. A connection failure is
 * usually transient (device offline / DNS hiccup) and must NOT delete the user's bookmark — doing so
 * was silent data loss whenever the device was offline.
 *
 * SECURITY: only public `http`/`https` hosts ([isAllowedSweeperUrl]) whose every resolved IP is
 * public ([SafePublicDns]) are probed. The client never follows redirects itself; [BookmarkLinkSweeper]
 * vets each `Location` before dialling it, so untrusted bookmarks or `3xx` redirects cannot trigger
 * background requests to loopback, link-local, or private-network endpoints. Blocked URLs are
 * treated as intact so local/intranet bookmarks are preserved rather than deleted.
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
        val userId = appContainer.tokenStore.getUserId()?.trim()?.takeIf { it.isNotEmpty() } ?: run {
            Log.d(TAG, "No signed-in user — skipping stale-link sweep")
            return Result.success()
        }
        val sweeper = BookmarkLinkSweeper(
            dao = appContainer.database.bookmarkDao(),
            userId = userId,
            client = createSweeperClient(),
            cursor = PreferencesSweepCursor(applicationContext),
            deleteFromCloud = { ids -> appContainer.firebaseSyncManager.deleteBookmarks(ids) },
            isPublicUrl = ::isAllowedSweeperUrl,
            // The delete also drops the stored embedding, so the decoded-vector cache is stale.
            onRemoved = { appContainer.semanticRetrievalEngine.invalidate() }
        )

        return try {
            Log.d(TAG, "Background link-validation sweep started…")

            // Surface the sweep in Curio's single live activity (no-op when nothing to check).
            val activity = appContainer.curioActivityController
            var started = false
            try {
                sweeper.runCycle(
                    isStopped = { isStopped },
                    onStart = { total ->
                        if (total > 0) {
                            started = true
                            activity.taskStarted(CurioTask.SWEEP)
                        }
                    },
                    onProgress = { index, total -> activity.taskProgress(CurioTask.SWEEP, index, total) }
                )
            } finally {
                if (started) activity.taskFinished(CurioTask.SWEEP)
            }
            Result.success()
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Error during background sweep, will retry: ${e.message}", e)
            Result.retry()
        }
    }

    /**
     * Persists each user's sweep position so successive cycles cover that user's library.
     * The legacy single `cursor` key is not read: it belonged to whoever swept last, and a missing
     * per-user key starts that user at the beginning.
     */
    private class PreferencesSweepCursor(context: Context) : SweepCursor {
        private val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        override fun get(userId: String): String? {
            if (userId.isBlank()) return null
            return prefs.getString(cursorKey(userId), null)
        }
        override fun set(userId: String, id: String) {
            if (userId.isBlank()) return
            prefs.edit().putString(cursorKey(userId), id).apply()
        }
        private fun cursorKey(userId: String) = KEY_CURSOR_PREFIX + userId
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
        private const val PREFS = "curio_sweeper_prefs"
        private const val KEY_CURSOR_PREFIX = "cursor."

        internal fun createSweeperClient(dns: Dns = SafePublicDns()): OkHttpClient =
            OkHttpClient.Builder()
                .connectTimeout(5, TimeUnit.SECONDS)
                .readTimeout(5, TimeUnit.SECONDS)
                .dns(dns)
                .followRedirects(false)
                .followSslRedirects(false)
                .build()

        internal fun isAllowedSweeperUrl(urlString: String): Boolean =
            urlString.toHttpUrlOrNull()?.let(::isAllowedSweeperUrl) ?: false

        /** The shared [PublicHostPolicy] plus the special-purpose literal ranges it leaves out. */
        internal fun isAllowedSweeperUrl(url: HttpUrl): Boolean =
            PublicHostPolicy.isPublicHttpUrl(url) && isAllowedSweeperHost(url.host)

        internal fun isAllowedSweeperHost(host: String): Boolean {
            if (!PublicHostPolicy.isPublicHost(host)) return false
            val normalized = host.trim().removePrefix("[").removeSuffix("]").trimEnd('.').lowercase()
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
                // The policy also judges the IPv4 address embedded in NAT64 / 6to4 answers.
                is Inet6Address -> isPublicIPv6Bytes(address.address) &&
                    PublicHostPolicy.isPublicHost(address.hostAddress.orEmpty())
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
