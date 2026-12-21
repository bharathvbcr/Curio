package com.example.interop

import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.ProviderInfo
import android.content.pm.Signature
import android.database.Cursor
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowApplicationPackageManager
import org.robolectric.shadows.ShadowContentResolver
import java.security.MessageDigest
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset

/**
 * Unit tests for the Curio side of the ChronosFlow handoff: the reminder-time presets, the
 * mirrored contract literals (which MUST stay byte-for-byte equal to ChronosFlow's contract, or
 * inserts silently no-op), and signing-certificate pinning in [ChronosFlowBridge].
 */
@RunWith(RobolectricTestRunner::class)
@Config(
    sdk = [34],
    application = Application::class,
    shadows = [ChronosInteropTest.ShadowSigningCertificatePackageManager::class],
)
class ChronosInteropTest {

    private val utc: ZoneId = ZoneOffset.UTC
    private fun ms(iso: String): Long = Instant.parse(iso).toEpochMilli()

    @Test
    fun `NONE has no reminder time`() {
        assertNull(ChronosReminderChoice.NONE.toEpochMillis())
    }

    @Test
    fun `IN_ONE_HOUR is exactly one hour from now`() {
        val now = ms("2026-06-22T18:00:00Z")
        assertEquals(now + 3_600_000L, ChronosReminderChoice.IN_ONE_HOUR.toEpochMillis(now, utc))
    }

    @Test
    fun `TONIGHT is 8pm today when it has not yet passed`() {
        val now = ms("2026-06-22T18:00:00Z")
        assertEquals(ms("2026-06-22T20:00:00Z"), ChronosReminderChoice.TONIGHT.toEpochMillis(now, utc))
    }

    @Test
    fun `TONIGHT rolls to tomorrow when 8pm already passed`() {
        val now = ms("2026-06-22T21:00:00Z")
        assertEquals(ms("2026-06-23T20:00:00Z"), ChronosReminderChoice.TONIGHT.toEpochMillis(now, utc))
    }

    @Test
    fun `TOMORROW is 9am the next day`() {
        val now = ms("2026-06-22T18:00:00Z")
        assertEquals(ms("2026-06-23T09:00:00Z"), ChronosReminderChoice.TOMORROW.toEpochMillis(now, utc))
    }

    @Test
    fun `every concrete reminder time is in the future`() {
        val now = ms("2026-06-22T23:30:00Z")
        ChronosReminderChoice.values()
            .mapNotNull { it.toEpochMillis(now, utc) }
            .forEach { assertTrue("reminder must be in the future", it > now) }
    }

    /**
     * Guards the cross-app contract: these literals are mirrored (not shared) with
     * com.ChronosFlow.VBCR.interop.InteropContract. If either side changes a string, handoff inserts
     * stop matching and silently no-op — so pin the exact values here.
     */
    @Test
    fun `handoff contract literals match the ChronosFlow provider schema`() {
        assertEquals("com.ChronosFlow.VBCR", ChronosInteropContract.CHRONOSFLOW_PACKAGE)
        assertEquals("com.ChronosFlow.VBCR.share", ChronosInteropContract.PROVIDER_AUTHORITY)
        assertEquals("handoff", ChronosInteropContract.PATH_HANDOFF)
        assertEquals("kind", ChronosInteropContract.HANDOFF_KIND)
        assertEquals("url", ChronosInteropContract.HANDOFF_URL)
        assertEquals("title", ChronosInteropContract.HANDOFF_TITLE)
        assertEquals("text", ChronosInteropContract.HANDOFF_TEXT)
        assertEquals("reminder_at_epoch_ms", ChronosInteropContract.HANDOFF_REMINDER_AT)
        assertEquals("notes", ChronosInteropContract.HANDOFF_NOTES)
        assertEquals("reading", ChronosInteropContract.KIND_READING)
        assertEquals("inbox", ChronosInteropContract.KIND_INBOX)
        assertEquals("task", ChronosInteropContract.KIND_TASK)
        assertEquals("content://com.ChronosFlow.VBCR.share/handoff", ChronosInteropContract.HANDOFF_URI.toString())
    }

    @Test
    fun `untrusted certificate on ChronosFlow package is rejected and never receives bookmark data`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val recordingProvider = installProviderPackage(
            context = context,
            packageName = ChronosInteropContract.CHRONOSFLOW_PACKAGE,
            signature = Signature("untrusted-impersonator-cert-0001".toByteArray()),
        )

        val trustedDigest = sha256("trusted-chronosflow-release-cert".toByteArray())
        val pinnedBridge = ChronosFlowBridge(context, allowedSigningCertDigests = listOf(trustedDigest))
        assertFalse(pinnedBridge.isAvailable())
        assertTrue(
            pinnedBridge.sendToReadingList(
                url = "https://example.invalid/marker",
                title = "Marker Title",
                notes = "Marker Notes",
            ).isFailure
        )

        val defaultBridge = ChronosFlowBridge(context)
        assertFalse(defaultBridge.isAvailable())
        assertTrue(
            defaultBridge.sendToReadingList(
                url = "https://example.invalid/marker",
                title = "Marker Title",
                notes = "Marker Notes",
            ).isFailure
        )
        assertEquals(0, recordingProvider.insertedValues.size)
    }

    @Test
    fun `matching pinned certificate is accepted and receives handoff payload`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val trustedSignature = Signature("trusted-chronosflow-release-cert".toByteArray())
        val recordingProvider = installProviderPackage(
            context = context,
            packageName = ChronosInteropContract.CHRONOSFLOW_PACKAGE,
            signature = trustedSignature,
        )

        val trustedDigest = sha256(trustedSignature.toByteArray())
        val bridge = ChronosFlowBridge(context, allowedSigningCertDigests = listOf(trustedDigest))

        assertTrue(bridge.isAvailable())
        val result = bridge.sendToReadingList(
            url = "https://example.com/article",
            title = "Pinned Article",
            notes = "Read tonight",
        )
        assertTrue(result.isSuccess)
        assertEquals(1, recordingProvider.insertedValues.size)
        val inserted = recordingProvider.insertedValues.single()
        assertEquals(ChronosInteropContract.KIND_READING, inserted.getAsString(ChronosInteropContract.HANDOFF_KIND))
        assertEquals("https://example.com/article", inserted.getAsString(ChronosInteropContract.HANDOFF_URL))
        assertEquals("Pinned Article", inserted.getAsString(ChronosInteropContract.HANDOFF_TITLE))
        assertEquals("Read tonight", inserted.getAsString(ChronosInteropContract.HANDOFF_NOTES))
    }

    @Test
    fun `key rotation accepts any digest in the pinned digest set`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val rotatedSignature = Signature("chronosflow-rotated-release-cert-v2".toByteArray())
        val recordingProvider = installProviderPackage(
            context = context,
            packageName = ChronosInteropContract.CHRONOSFLOW_PACKAGE,
            signature = rotatedSignature,
        )

        val oldDigest = sha256("chronosflow-release-cert-v1".toByteArray())
        val rotatedDigest = sha256(rotatedSignature.toByteArray())
        val bridge = ChronosFlowBridge(
            context = context,
            allowedSigningCertDigests = listOf(oldDigest, rotatedDigest),
        )

        assertTrue(bridge.isAvailable())
        assertTrue(bridge.captureToInbox("Quick note").isSuccess)
        assertEquals(1, recordingProvider.insertedValues.size)
    }

    @Test
    fun `wrong package squatting the handoff authority is rejected even with matching certificate`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val signature = Signature("trusted-chronosflow-release-cert".toByteArray())
        val recordingProvider = installProviderPackage(
            context = context,
            packageName = "com.evil.squatter",
            signature = signature,
        )

        val digest = sha256(signature.toByteArray())
        val bridge = ChronosFlowBridge(context, allowedSigningCertDigests = listOf(digest))

        assertFalse(bridge.isAvailable())
        assertTrue(bridge.sendToReadingList(url = "https://example.invalid/squat").isFailure)
        assertEquals(0, recordingProvider.insertedValues.size)
    }

    @Test
    fun `package manager exception during certificate check fails closed`() {
        val baseContext = ApplicationProvider.getApplicationContext<Context>()
        val signature = Signature("trusted-chronosflow-release-cert".toByteArray())
        val recordingProvider = installProviderPackage(
            context = baseContext,
            packageName = ChronosInteropContract.CHRONOSFLOW_PACKAGE,
            signature = signature,
        )

        var packageManagerCalls = 0
        val throwingContext = object : ContextWrapper(baseContext) {
            override fun getPackageManager(): PackageManager {
                packageManagerCalls += 1
                if (packageManagerCalls == 1) {
                    return baseContext.packageManager
                }
                throw SecurityException("Simulated PackageManager failure")
            }
        }

        val digest = sha256(signature.toByteArray())
        val bridge = ChronosFlowBridge(throwingContext, allowedSigningCertDigests = listOf(digest))

        assertFalse(bridge.isAvailable())
        assertTrue(bridge.sendToReadingList(url = "https://example.invalid/fail-closed").isFailure)
        assertEquals(0, recordingProvider.insertedValues.size)
    }

    @Test
    fun `decodeSha256Hex normalizes valid hex and rejects malformed digests`() {
        val rawBytes = sha256("sample-cert".toByteArray())
        val lowercaseHex = rawBytes.joinToString("") { "%02x".format(it) }
        val colonUppercaseHex = rawBytes.joinToString(":") { "%02X".format(it) }

        assertArrayEquals(rawBytes, ChronosInteropContract.decodeSha256Hex(lowercaseHex))
        assertArrayEquals(rawBytes, ChronosInteropContract.decodeSha256Hex(colonUppercaseHex))
        assertNull(ChronosInteropContract.decodeSha256Hex(""))
        assertNull(ChronosInteropContract.decodeSha256Hex("abcd"))
        assertNull(ChronosInteropContract.decodeSha256Hex("z".repeat(64)))
    }

    @Test
    fun `allowedSigningCertSha256Digests includes debug digests only when includeDebug is true`() {
        val releaseHex = sha256("release-key".toByteArray()).joinToString("") { "%02x".format(it) }
        val debugHex = sha256("debug-key".toByteArray()).joinToString("") { "%02x".format(it) }

        val releaseOnly = ChronosInteropContract.allowedSigningCertSha256Digests(
            includeDebug = false,
            releaseHexDigests = setOf(releaseHex),
            debugHexDigests = setOf(debugHex),
        )
        assertEquals(1, releaseOnly.size)
        assertArrayEquals(sha256("release-key".toByteArray()), releaseOnly.single())

        val withDebug = ChronosInteropContract.allowedSigningCertSha256Digests(
            includeDebug = true,
            releaseHexDigests = setOf(releaseHex),
            debugHexDigests = setOf(debugHex),
        )
        assertEquals(2, withDebug.size)
    }

    private fun installProviderPackage(
        context: Context,
        packageName: String,
        signature: Signature,
    ): RecordingHandoffProvider {
        val providerInfo = ProviderInfo().apply {
            authority = ChronosInteropContract.PROVIDER_AUTHORITY
            this.packageName = packageName
            name = RecordingHandoffProvider::class.java.name
            exported = true
            enabled = true
        }
        val packageInfo = PackageInfo().apply {
            this.packageName = packageName
            providers = arrayOf(providerInfo)
            @Suppress("DEPRECATION")
            signatures = arrayOf(signature)
        }
        shadowOf(context.packageManager).installPackage(packageInfo)
        val provider = RecordingHandoffProvider()
        ShadowContentResolver.registerProviderInternal(ChronosInteropContract.PROVIDER_AUTHORITY, provider)
        return provider
    }

    private fun sha256(bytes: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(bytes)

    /**
     * Robolectric 4.16.1's [ShadowApplicationPackageManager] does not shadow
     * [PackageManager.hasSigningCertificate], so calls fall through to a null IPackageManager stub
     * returning false. This test-only shadow evaluates SHA-256 certificate digests against the
     * installed [PackageInfo]'s signing certificates so both reject and accept paths are verified.
     */
    @Implements(className = "android.app.ApplicationPackageManager")
    class ShadowSigningCertificatePackageManager : ShadowApplicationPackageManager() {
        @Implementation
        protected fun hasSigningCertificate(
            packageName: String,
            certificate: ByteArray,
            type: Int,
        ): Boolean {
            val pkgInfo = try {
                getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            } catch (_: PackageManager.NameNotFoundException) {
                return false
            } ?: return false
            @Suppress("DEPRECATION")
            val signers = pkgInfo.signingInfo?.apkContentsSigners?.takeIf { it.isNotEmpty() }
                ?: pkgInfo.signatures
                ?: return false
            val md = MessageDigest.getInstance("SHA-256")
            return when (type) {
                PackageManager.CERT_INPUT_SHA256 -> signers.any { sig ->
                    MessageDigest.isEqual(md.digest(sig.toByteArray()), certificate)
                }
                PackageManager.CERT_INPUT_RAW_X509 -> signers.any { sig ->
                    MessageDigest.isEqual(sig.toByteArray(), certificate)
                }
                else -> false
            }
        }
    }

    private class RecordingHandoffProvider : ContentProvider() {
        val insertedValues = mutableListOf<ContentValues>()

        override fun onCreate(): Boolean = true

        override fun insert(uri: Uri, values: ContentValues?): Uri {
            values?.let { insertedValues.add(ContentValues(it)) }
            return Uri.withAppendedPath(uri, insertedValues.size.toString())
        }

        override fun query(
            uri: Uri,
            projection: Array<out String>?,
            selection: String?,
            selectionArgs: Array<out String>?,
            sortOrder: String?,
        ): Cursor? = null

        override fun getType(uri: Uri): String? = null
        override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
        override fun update(
            uri: Uri,
            values: ContentValues?,
            selection: String?,
            selectionArgs: Array<out String>?,
        ): Int = 0
    }
}
