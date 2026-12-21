package com.example.interop

import android.net.Uri
import com.example.BuildConfig

/**
 * Curio's mirror of ChronosFlow's interop handoff contract.
 *
 * ChronosFlow exposes a write-only "handoff" path on its exported provider
 * (`content://com.ChronosFlow.VBCR.share/handoff`). Curio inserts a single row to create a
 * reading-list item ("remind me to read later"), an inbox capture, or a follow-up task inside
 * ChronosFlow. There is no shared Gradle module between the two apps, so the path and column names
 * below MUST stay byte-for-byte equal to `com.ChronosFlow.VBCR.interop.InteropContract`.
 *
 * Security is enforced on both sides:
 * - Curio pins ChronosFlow's SHA-256 signing certificate digest(s) before reporting availability
 *   or writing bookmark data to the handoff provider (see [ChronosFlowBridge]).
 * - ChronosFlow's provider verifies Curio's signing certificate (PeerVerifier) and a
 *   user-controlled inbound kill-switch before accepting any write.
 */
object ChronosInteropContract {
    const val CHRONOSFLOW_PACKAGE = "com.ChronosFlow.VBCR"
    const val PROVIDER_AUTHORITY = "$CHRONOSFLOW_PACKAGE.share"
    const val PATH_HANDOFF = "handoff"

    const val SHA256_DIGEST_BYTES = 32

    /**
     * Pinned SHA-256 signing certificate digests (64 lowercase hex chars, colons optional) for the
     * legitimate `com.ChronosFlow.VBCR` release / Play App Signing key(s). Multiple entries are
     * supported to allow seamless key rotation.
     *
     * Populate with the production ChronosFlow Play App Signing SHA-256 certificate digest before
     * shipping release builds; an empty set fails closed so no untrusted app can receive bookmarks.
     */
    val RELEASE_SIGNING_CERT_SHA256: Set<String> = emptySet()

    /**
     * Optional SHA-256 signing certificate digests for local ChronosFlow debug builds. Honored ONLY
     * when [BuildConfig.DEBUG] is true so release builds never trust debug signing keys.
     */
    val DEBUG_SIGNING_CERT_SHA256: Set<String> = emptySet()

    /**
     * Returns the decoded 32-byte SHA-256 signing certificate digests trusted for
     * [CHRONOSFLOW_PACKAGE]. Debug digests are only included when [includeDebug] is true.
     */
    fun allowedSigningCertSha256Digests(
        includeDebug: Boolean = BuildConfig.DEBUG,
        releaseHexDigests: Set<String> = RELEASE_SIGNING_CERT_SHA256,
        debugHexDigests: Set<String> = DEBUG_SIGNING_CERT_SHA256,
    ): List<ByteArray> {
        val rawDigests = if (includeDebug) {
            releaseHexDigests + debugHexDigests
        } else {
            releaseHexDigests
        }
        return rawDigests.mapNotNull(::decodeSha256Hex)
    }

    /**
     * Parses a 32-byte SHA-256 hex digest (case-insensitive, optional `:` separators or whitespace)
     * into raw bytes, or returns null if malformed.
     */
    internal fun decodeSha256Hex(raw: String): ByteArray? {
        val normalized = buildString(raw.length) {
            for (ch in raw) {
                if (ch != ':' && !ch.isWhitespace()) {
                    append(ch.lowercaseChar())
                }
            }
        }
        if (normalized.length != SHA256_DIGEST_BYTES * 2) return null
        val bytes = ByteArray(SHA256_DIGEST_BYTES)
        for (i in 0 until SHA256_DIGEST_BYTES) {
            val hi = normalized[i * 2].digitToIntOrNull(16) ?: return null
            val lo = normalized[i * 2 + 1].digitToIntOrNull(16) ?: return null
            bytes[i] = ((hi shl 4) or lo).toByte()
        }
        return bytes
    }

    /** Discriminator value: one of [KIND_READING], [KIND_INBOX], [KIND_TASK]. */
    const val HANDOFF_KIND = "kind"
    const val HANDOFF_URL = "url"
    const val HANDOFF_TITLE = "title"
    const val HANDOFF_TEXT = "text"
    const val HANDOFF_REMINDER_AT = "reminder_at_epoch_ms"
    const val HANDOFF_NOTES = "notes"

    const val KIND_READING = "reading"
    const val KIND_INBOX = "inbox"
    const val KIND_TASK = "task"

    val HANDOFF_URI: Uri = Uri.parse("content://$PROVIDER_AUTHORITY/$PATH_HANDOFF")
}
