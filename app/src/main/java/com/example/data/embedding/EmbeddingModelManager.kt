package com.example.data.embedding

import android.content.Context
import android.util.Log
import com.example.data.remote.TokenStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import java.util.Properties
import java.util.concurrent.TimeUnit

/**
 * Manages the downloadable on-device EmbeddingGemma model.
 *
 * EmbeddingGemma runs through the Google AI Edge RAG library's [GemmaEmbeddingModel] (requires
 * `localagents-rag` ≥ 0.3.0), which needs two files: the LiteRT `.tflite` weights and a SentencePiece
 * tokenizer. Both files are stored in app-private internal storage (`context.filesDir/models`),
 * excluded from cloud backup, and verified with SHA-256 digests on both download and load so
 * tampered or corrupted weights cannot reach the native LiteRT runtime.
 *
 * The source repo (`litert-community/embeddinggemma-300m`) is pinned to an immutable Hugging Face
 * commit SHA and is gated under the Gemma license, so [download] accepts an optional bearer token.
 */
class EmbeddingModelManager(
    private val context: Context,
    private val tokenStore: TokenStore,
    private val modelUrl: String = MODEL_URL,
    private val tokenizerUrl: String = TOKENIZER_URL,
    private val expectedModelSha256: String? = EXPECTED_MODEL_SHA256,
    private val expectedTokenizerSha256: String? = EXPECTED_TOKENIZER_SHA256,
    private val expectedModelBytes: Long? = EXPECTED_MODEL_BYTES,
    private val expectedTokenizerBytes: Long? = EXPECTED_TOKENIZER_BYTES,
    private val minModelBytes: Long = MIN_MODEL_BYTES,
    private val httpClient: OkHttpClient? = null
) {

    sealed interface State {
        /** Model files not present — the on-device path is unavailable. */
        data object Absent : State
        /** Download in progress. [fraction] is 0f..1f across both files; [label] is a human note. */
        data class Downloading(val fraction: Float, val label: String) : State
        /** Both files present and verified — on-device embedding can run. */
        data object Ready : State
        data class Failed(val message: String) : State
    }

    private val _state = MutableStateFlow(initialState())
    val state: StateFlow<State> = _state.asStateFlow()

    private fun initialState(): State {
        if (isReady()) return State.Ready
        val hasModel = modelFile().exists() && modelFile().length() > 0
        val hasTok = tokenizerFile().exists() && tokenizerFile().length() > 0
        if (!hasModel && !hasTok) return State.Absent
        return State.Failed(
            if (hasModel && !isValidModelFile()) {
                "Downloaded weights failed integrity verification — delete and re-download."
            } else {
                "Model files are incomplete or unverified — delete and re-download."
            }
        )
    }

    /** App-private internal directory holding verified model weights and tokenizer. */
    fun modelDir(): File = File(context.filesDir, "models").apply { mkdirs() }
    fun modelFile(): File = File(modelDir(), MODEL_FILE)
    fun tokenizerFile(): File = File(modelDir(), TOKENIZER_FILE)

    private fun integrityManifestFile(): File = File(modelDir(), INTEGRITY_MANIFEST_FILE)

    internal fun legacyExternalModelDir(): File? =
        context.getExternalFilesDir(null)?.let { File(it, "models") }

    /**
     * True when both the weights and tokenizer are present in internal storage and pass
     * integrity checks (magic header, expected size, and verified SHA-256 digest).
     */
    fun isReady(): Boolean = isValidModelFile() && isValidTokenizerFile()

    /**
     * Validates that the weights file exists in internal storage, meets size requirements,
     * carries the `TFL3` magic header at bytes 4–7, and matches a verified SHA-256 digest.
     *
     * Uses the private `.integrity.properties` marker keyed to `(sha256, size, mtime)` as a
     * fast path so startup and UI state checks do not hash ~180 MB on the main thread; full
     * SHA-256 re-verification runs on [Dispatchers.IO] via [verifyIntegrity] before native load.
     */
    fun isValidModelFile(): Boolean {
        val file = modelFile()
        if (!hasValidModelMetadata(file)) return false
        return matchesVerifiedDigest(file, MODEL_FILE, expectedModelSha256, allowSyncRehash = true)
    }

    /** Validates that the tokenizer file exists, matches expected size, and has a verified SHA-256. */
    fun isValidTokenizerFile(): Boolean {
        val file = tokenizerFile()
        if (!hasValidTokenizerMetadata(file)) return false
        return matchesVerifiedDigest(file, TOKENIZER_FILE, expectedTokenizerSha256, allowSyncRehash = true)
    }

    private fun hasValidModelMetadata(file: File): Boolean {
        if (!file.exists() || file.length() < minModelBytes) return false
        if (expectedModelBytes != null && file.length() != expectedModelBytes) return false
        return hasTfl3Header(file)
    }

    private fun hasValidTokenizerMetadata(file: File): Boolean {
        if (!file.exists() || file.length() <= 0L) return false
        if (expectedTokenizerBytes != null && file.length() != expectedTokenizerBytes) return false
        return true
    }

    private fun hasTfl3Header(file: File): Boolean = runCatching {
        file.inputStream().use { input ->
            val header = ByteArray(8)
            if (input.read(header) < 8) return false
            header.copyOfRange(4, 8).decodeToString() == "TFL3"
        }
    }.getOrDefault(false)

    /**
     * Performs a full SHA-256 verification of both model and tokenizer files on [Dispatchers.IO],
     * bypassing the `(size, mtime)` fast-path cache. Call before handing file paths to the native
     * LiteRT runtime. Also cleans up or migrates any legacy files left in external storage.
     */
    suspend fun verifyIntegrity(updateStateOnFailure: Boolean = true): Boolean =
        withContext(Dispatchers.IO) {
            migrateLegacyExternalModels()
            val model = modelFile()
            val tok = tokenizerFile()
            val modelOk = hasValidModelMetadata(model) &&
                verifyFullSha256(model, MODEL_FILE, expectedModelSha256)
            val tokOk = hasValidTokenizerMetadata(tok) &&
                verifyFullSha256(tok, TOKENIZER_FILE, expectedTokenizerSha256)
            val ok = modelOk && tokOk
            if (!ok && updateStateOnFailure && (model.exists() || tok.exists())) {
                _state.value = State.Failed(
                    "Model integrity verification failed — delete and re-download."
                )
            }
            ok
        }

    /**
     * One-time migration/cleanup for legacy releases that stored weights in
     * `getExternalFilesDir(null)/models`. If pinned SHA-256 digests are configured and the legacy
     * files match them, they are stream-copied and verified into internal storage; in all cases
     * legacy external files are removed so unverified external copies cannot persist.
     */
    suspend fun migrateLegacyExternalModels(): Boolean = withContext(Dispatchers.IO) {
        val legacyDir = legacyExternalModelDir() ?: return@withContext false
        if (!legacyDir.exists()) return@withContext false

        val legacyModel = File(legacyDir, MODEL_FILE)
        val legacyTok = File(legacyDir, TOKENIZER_FILE)
        var migrated = false

        try {
            if (!isReady() &&
                expectedModelSha256 != null &&
                expectedTokenizerSha256 != null &&
                legacyModel.exists() &&
                legacyTok.exists()
            ) {
                val tokOk = copyAndVerifyLegacyFile(
                    source = legacyTok,
                    dest = tokenizerFile(),
                    key = TOKENIZER_FILE,
                    expectedSha256 = expectedTokenizerSha256,
                    expectedBytes = expectedTokenizerBytes,
                    requireTfl3Header = false
                )
                val modelOk = tokOk && copyAndVerifyLegacyFile(
                    source = legacyModel,
                    dest = modelFile(),
                    key = MODEL_FILE,
                    expectedSha256 = expectedModelSha256,
                    expectedBytes = expectedModelBytes,
                    requireTfl3Header = true
                )
                if (modelOk) {
                    migrated = true
                    _state.value = State.Ready
                } else {
                    cleanupInternalFiles()
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "Legacy external model migration failed; cleaning up external files", e)
            cleanupInternalFiles()
        } finally {
            cleanupLegacyExternalFiles()
        }
        migrated
    }

    private fun copyAndVerifyLegacyFile(
        source: File,
        dest: File,
        key: String,
        expectedSha256: String,
        expectedBytes: Long?,
        requireTfl3Header: Boolean
    ): Boolean {
        val tmp = File(dest.parentFile, dest.name + ".part")
        return try {
            val digest = MessageDigest.getInstance("SHA-256")
            var written = 0L
            FileInputStream(source).use { input ->
                tmp.outputStream().use { output ->
                    val buf = ByteArray(1 shl 16)
                    var read: Int
                    while (input.read(buf).also { read = it } != -1) {
                        output.write(buf, 0, read)
                        digest.update(buf, 0, read)
                        written += read
                    }
                }
            }
            val actualSha256 = digest.digest().toHexString()
            val sizeOk = expectedBytes == null || written == expectedBytes
            val headerOk = !requireTfl3Header || (written >= minModelBytes && hasTfl3Header(tmp))
            if (!sizeOk || !headerOk || !actualSha256.equals(expectedSha256, ignoreCase = true)) {
                tmp.delete()
                return false
            }
            if (!tmp.renameTo(dest)) {
                tmp.copyTo(dest, overwrite = true)
                tmp.delete()
            }
            recordVerifiedDigest(key, dest, actualSha256)
            true
        } catch (_: Exception) {
            runCatching { tmp.delete() }
            false
        }
    }

    /** Re-derive state from disk. */
    fun refresh() {
        _state.value = initialState()
    }

    // Serializes downloads: a double-tapped DOWNLOAD/RETRY, or a trigger from both the Settings card
    // and the feed sheet, would otherwise run two coroutines writing the same ".part" temp file and
    // both renaming it onto the model path — corrupting the weights on disk. tryLock (not lock) means
    // a concurrent re-trigger is ignored rather than queued behind the in-flight download.
    private val downloadMutex = Mutex()

    private val http: OkHttpClient by lazy {
        httpClient ?: OkHttpClient.Builder()
            // Dedicated client: no body logging (these are large binaries) and a generous read timeout.
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.MINUTES)
            .build()
    }

    /**
     * Downloads the tokenizer (small) then the weights (large), reporting combined progress.
     * Computes SHA-256 incrementally while streaming to `.part` and rejects/deletes `.part` before
     * renaming on any digest, size, or header mismatch. Returns true on success.
     */
    suspend fun download(overrideToken: String? = null): Boolean = withContext(Dispatchers.IO) {
        if (verifyIntegrity(updateStateOnFailure = false)) {
            _state.value = State.Ready
            return@withContext true
        }
        // Ignore a re-entrant call while a download is already running (see downloadMutex). The
        // in-flight coroutine keeps driving _state, so the UI is unaffected by the ignored tap.
        if (!downloadMutex.tryLock()) {
            Log.d(TAG, "Download already in progress; ignoring re-entrant request")
            return@withContext false
        }
        try {
            // Resolve the HF access token (BYOK): a freshly pasted one wins (and is persisted so it's
            // entered once), then a previously saved token. No key ships in the APK, so null is possible
            // — fine for an ungated mirror; gated repos surface a clear 401/403 hint below.
            //
            // Trim first: tokens pasted from the HF site routinely carry a trailing newline or spaces.
            // Left intact, that newline makes OkHttp throw on the "Bearer …" header (an illegal header
            // value), so the download dies with a confusing error instead of authenticating — and the
            // tainted value would otherwise be persisted and reused on every retry. Trimming on both the
            // fresh and the saved path also self-heals a previously stored tainted token.
            val pasted = overrideToken?.trim()?.takeIf { it.isNotBlank() }
            val authToken = pasted
                ?: tokenStore.getHuggingFaceToken()?.trim()?.takeIf { it.isNotBlank() }
            try {
                // Tokenizer first — it's tiny and lets us fail fast on auth/network before the big file.
                _state.value = State.Downloading(0f, "Fetching tokenizer…")
                fetch(
                    url = tokenizerUrl,
                    dest = tokenizerFile(),
                    manifestKey = TOKENIZER_FILE,
                    authToken = authToken,
                    expectedSha256 = expectedTokenizerSha256,
                    expectedBytes = expectedTokenizerBytes,
                    requireTfl3Header = false
                ) { _ -> }

                fetch(
                    url = modelUrl,
                    dest = modelFile(),
                    manifestKey = MODEL_FILE,
                    authToken = authToken,
                    expectedSha256 = expectedModelSha256,
                    expectedBytes = expectedModelBytes,
                    requireTfl3Header = true
                ) { frac ->
                    _state.value = State.Downloading(frac, "Downloading model… ${(frac * 100).toInt()}%")
                }

                if (isReady()) {
                    // Persist only a token we've now confirmed works, so a wrong/expired submission can't
                    // poison later blank-field retries with a cached bad token.
                    if (pasted != null) runCatching { tokenStore.saveHuggingFaceToken(pasted) }
                    _state.value = State.Ready
                    true
                } else {
                    cleanup()
                    _state.value = State.Failed(
                        if (!isValidModelFile()) {
                            "Downloaded weights failed integrity verification — check your Hugging Face token and Gemma license, then retry."
                        } else {
                            "Downloaded files were incomplete"
                        }
                    )
                    false
                }
            } catch (e: Exception) {
                Log.e(TAG, "Model download failed: ${e.message}", e)
                cleanup()
                val msg = e.message ?: ""
                // Distinguish the two gated-repo failure modes — a valid token that hasn't accepted the
                // license (403) is the common case and was previously mis-reported as "token required".
                val hint = when {
                    msg.contains("403") ->
                        "Access not granted (403). Your token works, but you must accept the Gemma license: open " +
                            "huggingface.co/litert-community/embeddinggemma-300m, click “Agree and access repository”, " +
                            "then retry. (A fine-grained token also needs “Read access to public gated repos”.)"
                    msg.contains("401") ->
                        "Hugging Face token invalid or expired (401). Create a new READ token at " +
                            "huggingface.co/settings/tokens and paste it above."
                    else -> msg.ifBlank { "Download failed" }
                }
                _state.value = State.Failed(hint)
                false
            }
        } finally {
            downloadMutex.unlock()
        }
    }

    /** Optional hook so [OnDeviceEmbeddingProvider] can drop its in-memory interpreter when files are removed. */
    var onDeleted: (() -> Unit)? = null

    fun delete() {
        cleanup()
        onDeleted?.invoke()
        _state.value = State.Absent
    }

    private fun cleanup() {
        cleanupInternalFiles()
        cleanupLegacyExternalFiles()
    }

    private fun cleanupInternalFiles() {
        val dir = modelDir()
        runCatching { File(dir, MODEL_FILE).delete() }
        runCatching { File(dir, "$MODEL_FILE.part").delete() }
        runCatching { File(dir, TOKENIZER_FILE).delete() }
        runCatching { File(dir, "$TOKENIZER_FILE.part").delete() }
        runCatching { integrityManifestFile().delete() }
    }

    private fun cleanupLegacyExternalFiles() {
        val legacyDir = legacyExternalModelDir() ?: return
        if (!legacyDir.exists()) return
        runCatching { File(legacyDir, MODEL_FILE).delete() }
        runCatching { File(legacyDir, "$MODEL_FILE.part").delete() }
        runCatching { File(legacyDir, TOKENIZER_FILE).delete() }
        runCatching { File(legacyDir, "$TOKENIZER_FILE.part").delete() }
        runCatching {
            if (legacyDir.listFiles().isNullOrEmpty()) legacyDir.delete()
        }
    }

    private fun fetch(
        url: String,
        dest: File,
        manifestKey: String,
        authToken: String?,
        expectedSha256: String?,
        expectedBytes: Long?,
        requireTfl3Header: Boolean,
        onProgress: (Float) -> Unit
    ) {
        val reqBuilder = Request.Builder().url(url)
        if (!authToken.isNullOrBlank()) reqBuilder.header("Authorization", "Bearer $authToken")
        http.newCall(reqBuilder.build()).execute().use { response ->
            if (!response.isSuccessful) throw IllegalStateException("HTTP ${response.code} for $url")
            val body = response.body ?: throw IllegalStateException("Empty body for $url")
            val total = body.contentLength().takeIf { it > 0 }
            val tmp = File(dest.parentFile, dest.name + ".part")
            val digest = MessageDigest.getInstance("SHA-256")
            var written = 0L
            try {
                body.byteStream().use { input ->
                    tmp.outputStream().use { output ->
                        val buf = ByteArray(1 shl 16)
                        var read: Int
                        while (input.read(buf).also { read = it } != -1) {
                            output.write(buf, 0, read)
                            digest.update(buf, 0, read)
                            written += read
                            if (total != null) onProgress(written.toFloat() / total)
                        }
                    }
                }

                if (expectedBytes != null && written != expectedBytes) {
                    throw SecurityException(
                        "Downloaded $manifestKey size mismatch: expected $expectedBytes bytes, got $written"
                    )
                }
                if (requireTfl3Header && (written < minModelBytes || !hasTfl3Header(tmp))) {
                    throw SecurityException(
                        "Downloaded $manifestKey is not a valid TFLite model"
                    )
                }

                val computedSha256 = digest.digest().toHexString()
                val requiredSha256 = expectedSha256?.lowercase()
                    ?: extractSha256FromResponse(response)
                    ?: throw SecurityException(
                        "Missing SHA-256 integrity metadata for $manifestKey — refusing unverified download"
                    )

                if (!computedSha256.equals(requiredSha256, ignoreCase = true)) {
                    throw SecurityException(
                        "SHA-256 mismatch for $manifestKey: expected $requiredSha256, got $computedSha256"
                    )
                }

                if (!tmp.renameTo(dest)) {
                    tmp.copyTo(dest, overwrite = true)
                    tmp.delete()
                }
                recordVerifiedDigest(manifestKey, dest, computedSha256)
            } catch (e: Throwable) {
                runCatching { tmp.delete() }
                throw e
            }
        }
    }

    private fun extractSha256FromResponse(response: Response): String? {
        // Hugging Face returns the LFS SHA-256 in X-Linked-ETag on the 302 redirect (or direct 200).
        val chain = generateSequence(response) { it.priorResponse }.toList()
        for (r in chain) {
            normalizeSha256Header(r.header("X-Linked-ETag"))?.let { return it }
        }
        for (r in chain) {
            normalizeSha256Header(r.header("ETag"))?.let { return it }
        }
        return null
    }

    private fun normalizeSha256Header(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        val cleaned = raw.trim()
            .removePrefix("W/")
            .trim()
            .trim('"')
            .lowercase()
        return cleaned.takeIf { SHA256_HEX_REGEX.matches(it) }
    }

    private fun matchesVerifiedDigest(
        file: File,
        key: String,
        pinnedSha256: String?,
        allowSyncRehash: Boolean
    ): Boolean {
        val manifest = loadIntegrityManifest()
        val recordedSha = manifest.getProperty("$key.sha256")?.lowercase()
            ?.takeIf { SHA256_HEX_REGEX.matches(it) }
        val recordedSize = manifest.getProperty("$key.size")?.toLongOrNull()
        val recordedMtime = manifest.getProperty("$key.mtime")?.toLongOrNull()

        val expectedSha = pinnedSha256?.lowercase()
        if (expectedSha != null) {
            if (recordedSha == expectedSha &&
                recordedSize == file.length() &&
                recordedMtime == file.lastModified()
            ) {
                return true
            }
            if (!allowSyncRehash) return false
            val computed = computeFileSha256(file) ?: return false
            if (!computed.equals(expectedSha, ignoreCase = true)) return false
            recordVerifiedDigest(key, file, computed)
            return true
        }

        // No hardcoded pin configured: require a valid private manifest entry recorded from a
        // verified download whose size and mtime still match the file on disk.
        return recordedSha != null &&
            recordedSize == file.length() &&
            recordedMtime == file.lastModified()
    }

    private fun verifyFullSha256(
        file: File,
        key: String,
        pinnedSha256: String?
    ): Boolean {
        val manifest = loadIntegrityManifest()
        val recordedSha = manifest.getProperty("$key.sha256")?.lowercase()
            ?.takeIf { SHA256_HEX_REGEX.matches(it) }
        val expectedSha = pinnedSha256?.lowercase() ?: recordedSha ?: return false
        val computed = computeFileSha256(file) ?: return false
        if (!computed.equals(expectedSha, ignoreCase = true)) return false
        recordVerifiedDigest(key, file, computed)
        return true
    }

    private fun computeFileSha256(file: File): String? = runCatching {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(1 shl 16)
            var read: Int
            while (input.read(buf).also { read = it } != -1) {
                digest.update(buf, 0, read)
            }
        }
        digest.digest().toHexString()
    }.getOrNull()

    private fun loadIntegrityManifest(): Properties {
        val props = Properties()
        val manifest = integrityManifestFile()
        if (!manifest.exists()) return props
        runCatching {
            manifest.inputStream().use { props.load(it) }
        }
        return props
    }

    @Synchronized
    private fun recordVerifiedDigest(key: String, file: File, sha256: String) {
        val props = loadIntegrityManifest()
        props.setProperty("$key.sha256", sha256.lowercase())
        props.setProperty("$key.size", file.length().toString())
        props.setProperty("$key.mtime", file.lastModified().toString())
        val manifest = integrityManifestFile()
        val tmp = File(manifest.parentFile, manifest.name + ".tmp")
        runCatching {
            tmp.outputStream().use { props.store(it, "Curio verified model integrity manifest") }
            if (!tmp.renameTo(manifest)) {
                tmp.copyTo(manifest, overwrite = true)
                tmp.delete()
            }
        }.onFailure {
            runCatching { tmp.delete() }
        }
    }

    companion object {
        private const val TAG = "EmbeddingModelManager"

        // Local on-disk names (kept stable regardless of the remote filename).
        const val MODEL_FILE = "embeddinggemma_seq256.tflite"
        const val TOKENIZER_FILE = "sentencepiece.model"
        private const val INTEGRITY_MANIFEST_FILE = ".integrity.properties"

        // ~180MB; guards against a truncated/HTML error page being mistaken for the model.
        private const val MIN_MODEL_BYTES = 1_000_000L

        // Pinned commit SHA on litert-community/embeddinggemma-300m (avoid mutable resolve/main).
        const val PINNED_REVISION = "459f1d37fec9635eb1730ebdbc219bfc3226c8e7"

        // Exact file sizes at PINNED_REVISION (verified via Hugging Face API tree metadata).
        const val EXPECTED_MODEL_BYTES = 179_131_736L
        const val EXPECTED_TOKENIZER_BYTES = 4_683_319L

        // Optional offline-pinned SHA-256 hex digests for PINNED_REVISION.
        // Because litert-community/embeddinggemma-300m is Gemma-license-gated, Hugging Face redacts
        // `lfs.oid` for unauthenticated API queries. When null, fetch() still fails closed unless
        // Hugging Face's 64-hex LFS `X-Linked-ETag` matches the streamed SHA-256 and exact byte
        // size, and persists the verified digest in app-private storage for load-time re-hashing.
        // Maintainers with Gemma license access can populate these constants with the exact LFS
        // SHA-256 hex digests to enable offline pinning independent of response headers.
        val EXPECTED_MODEL_SHA256: String? = null
        val EXPECTED_TOKENIZER_SHA256: String? = null

        private val SHA256_HEX_REGEX = Regex("^[0-9a-f]{64}$")

        // litert-community/embeddinggemma-300m — gated under the Gemma license.
        // The repo renamed the seq256 weights to a `_mixed-precision` suffix; the old
        // `embeddinggemma-300M_seq256.tflite` path now 404s. The generic (non-vendor) variant is the
        // portable CPU build, which matches our `useGpu = false` inference path.
        private const val REPO =
            "https://huggingface.co/litert-community/embeddinggemma-300m/resolve/$PINNED_REVISION"
        const val MODEL_URL = "$REPO/embeddinggemma-300M_seq256_mixed-precision.tflite?download=true"
        const val TOKENIZER_URL = "$REPO/sentencepiece.model?download=true"

        /** Approximate total download size, for the UI. */
        const val APPROX_SIZE_LABEL = "~180 MB"

        private fun ByteArray.toHexString(): String =
            joinToString(separator = "") { "%02x".format(it) }
    }
}
