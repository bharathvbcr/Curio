package com.example

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.example.data.embedding.EmbeddingAvailability
import com.example.data.embedding.EmbeddingModelManager
import com.example.data.embedding.OnDeviceEmbeddingProvider
import com.example.data.remote.TokenStore
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.security.MessageDigest

/**
 * Security and integrity tests for [EmbeddingModelManager] and [OnDeviceEmbeddingProvider]:
 * verifies app-private internal storage isolation, pinned revision URLs, incremental SHA-256
 * verification during download, load-time tamper detection, and legacy external-storage cleanup.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class EmbeddingModelManagerTest {

    private lateinit var context: Context
    private lateinit var tokenStore: TokenStore
    private lateinit var server: MockWebServer

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        tokenStore = TokenStore(context)
        File(context.filesDir, "models").deleteRecursively()
        context.getExternalFilesDir(null)?.let { File(it, "models").deleteRecursively() }
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
        File(context.filesDir, "models").deleteRecursively()
        context.getExternalFilesDir(null)?.let { File(it, "models").deleteRecursively() }
    }

    private fun validTfl3Payload(size: Int = 256, fill: Byte = 0x11): ByteArray {
        val bytes = ByteArray(size) { fill }
        bytes[4] = 'T'.code.toByte()
        bytes[5] = 'F'.code.toByte()
        bytes[6] = 'L'.code.toByte()
        bytes[7] = '3'.code.toByte()
        return bytes
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }

    @Test
    fun `modelDir resolves under internal filesDir and rejects 1 MiB dummy TFL3 file`() {
        val manager = EmbeddingModelManager(context, tokenStore)
        val modelDir = manager.modelDir()
        val externalBase = context.getExternalFilesDir(null)
        val usesExternalStorage = externalBase != null && modelDir.path.startsWith(externalBase.path)

        assertFalse("modelDir() must not reside on external storage", usesExternalStorage)
        assertTrue(
            "modelDir() must resolve under context.filesDir",
            modelDir.canonicalPath.startsWith(context.filesDir.canonicalPath)
        )

        val dummyModel = ByteArray(1_048_576)
        dummyModel[4] = 'T'.code.toByte()
        dummyModel[5] = 'F'.code.toByte()
        dummyModel[6] = 'L'.code.toByte()
        dummyModel[7] = '3'.code.toByte()
        manager.modelFile().writeBytes(dummyModel)
        manager.tokenizerFile().writeText("inert-tokenizer-marker")
        manager.refresh()

        assertFalse("Dummy 1 MiB TFL3 file must fail isValidModelFile()", manager.isValidModelFile())
        assertFalse("Unverified files must fail isReady()", manager.isReady())
        assertTrue(
            "State must be Failed for unverified files on disk, got ${manager.state.value}",
            manager.state.value is EmbeddingModelManager.State.Failed
        )
    }

    @Test
    fun `model and tokenizer URLs pin an immutable commit SHA instead of main`() {
        assertFalse(EmbeddingModelManager.MODEL_URL.contains("/resolve/main/"))
        assertFalse(EmbeddingModelManager.TOKENIZER_URL.contains("/resolve/main/"))
        assertTrue(EmbeddingModelManager.MODEL_URL.contains("/resolve/${EmbeddingModelManager.PINNED_REVISION}/"))
        assertTrue(EmbeddingModelManager.TOKENIZER_URL.contains("/resolve/${EmbeddingModelManager.PINNED_REVISION}/"))
        assertTrue(Regex("^[0-9a-f]{40}$").matches(EmbeddingModelManager.PINNED_REVISION))
    }

    @Test
    fun `download with matching pinned SHA-256 succeeds and passes verifyIntegrity`() = runBlocking {
        val tokenizerBytes = "valid-sentencepiece-model".toByteArray()
        val modelBytes = validTfl3Payload(size = 256)

        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(tokenizerBytes)))
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(modelBytes)))

        val manager = EmbeddingModelManager(
            context = context,
            tokenStore = tokenStore,
            modelUrl = server.url("/model.tflite").toString(),
            tokenizerUrl = server.url("/sentencepiece.model").toString(),
            expectedModelSha256 = sha256Hex(modelBytes),
            expectedTokenizerSha256 = sha256Hex(tokenizerBytes),
            expectedModelBytes = modelBytes.size.toLong(),
            expectedTokenizerBytes = tokenizerBytes.size.toLong(),
            minModelBytes = 16L
        )

        val ok = manager.download()
        assertTrue("Verified download should succeed", ok)
        assertTrue(manager.isValidModelFile())
        assertTrue(manager.isReady())
        assertTrue(manager.verifyIntegrity())
        assertEquals(EmbeddingModelManager.State.Ready, manager.state.value)
        assertFalse(File(manager.modelDir(), "${EmbeddingModelManager.MODEL_FILE}.part").exists())
    }

    @Test
    fun `download with mismatched SHA-256 rejects and deletes part file`() = runBlocking {
        val tokenizerBytes = "valid-sentencepiece-model".toByteArray()
        val modelBytes = validTfl3Payload(size = 256, fill = 0x22)
        val wrongSha256 = "0".repeat(64)

        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(tokenizerBytes)))
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(modelBytes)))

        val manager = EmbeddingModelManager(
            context = context,
            tokenStore = tokenStore,
            modelUrl = server.url("/model.tflite").toString(),
            tokenizerUrl = server.url("/sentencepiece.model").toString(),
            expectedModelSha256 = wrongSha256,
            expectedTokenizerSha256 = sha256Hex(tokenizerBytes),
            expectedModelBytes = modelBytes.size.toLong(),
            expectedTokenizerBytes = tokenizerBytes.size.toLong(),
            minModelBytes = 16L
        )

        val ok = manager.download()
        assertFalse("Mismatched SHA-256 download must fail", ok)
        assertFalse(manager.modelFile().exists())
        assertFalse(File(manager.modelDir(), "${EmbeddingModelManager.MODEL_FILE}.part").exists())
        assertFalse(manager.isValidModelFile())
        assertFalse(manager.isReady())
        assertTrue(manager.state.value is EmbeddingModelManager.State.Failed)
    }

    @Test
    fun `download without pinned SHA-256 requires matching X-Linked-ETag and fails closed when missing`() = runBlocking {
        val tokenizerBytes = "valid-sentencepiece-model".toByteArray()
        val modelBytes = validTfl3Payload(size = 256, fill = 0x33)

        // First attempt: missing X-Linked-ETag must fail closed.
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(tokenizerBytes)))
        val manager = EmbeddingModelManager(
            context = context,
            tokenStore = tokenStore,
            modelUrl = server.url("/model.tflite").toString(),
            tokenizerUrl = server.url("/sentencepiece.model").toString(),
            expectedModelSha256 = null,
            expectedTokenizerSha256 = null,
            expectedModelBytes = modelBytes.size.toLong(),
            expectedTokenizerBytes = tokenizerBytes.size.toLong(),
            minModelBytes = 16L
        )
        assertFalse("Download without pinned SHA-256 or X-Linked-ETag must fail closed", manager.download())
        assertFalse(manager.isReady())

        // Second attempt: valid 64-hex X-Linked-ETag matching streamed SHA-256 succeeds.
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("X-Linked-ETag", "\"${sha256Hex(tokenizerBytes)}\"")
                .setBody(Buffer().write(tokenizerBytes))
        )
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("X-Linked-ETag", "\"${sha256Hex(modelBytes)}\"")
                .setBody(Buffer().write(modelBytes))
        )
        assertTrue("Download with matching X-Linked-ETag should succeed", manager.download())
        assertTrue(manager.isReady())
        assertTrue(manager.verifyIntegrity())
    }

    @Test
    fun `post-download tampering is detected by verifyIntegrity and blocks OnDeviceEmbeddingProvider`() = runBlocking {
        val tokenizerBytes = "valid-sentencepiece-model".toByteArray()
        val modelBytes = validTfl3Payload(size = 256, fill = 0x44)

        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(tokenizerBytes)))
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(modelBytes)))

        val manager = EmbeddingModelManager(
            context = context,
            tokenStore = tokenStore,
            modelUrl = server.url("/model.tflite").toString(),
            tokenizerUrl = server.url("/sentencepiece.model").toString(),
            expectedModelSha256 = sha256Hex(modelBytes),
            expectedTokenizerSha256 = sha256Hex(tokenizerBytes),
            expectedModelBytes = modelBytes.size.toLong(),
            expectedTokenizerBytes = tokenizerBytes.size.toLong(),
            minModelBytes = 16L
        )
        assertTrue(manager.download())
        assertTrue(manager.isReady())

        // Tamper with a single byte while preserving file length and lastModified timestamp.
        val originalMtime = manager.modelFile().lastModified()
        val tampered = modelBytes.copyOf()
        tampered[128] = (tampered[128].toInt() xor 0xFF).toByte()
        manager.modelFile().writeBytes(tampered)
        manager.modelFile().setLastModified(originalMtime)

        val provider = OnDeviceEmbeddingProvider(EmbeddingAvailability(manager), manager)
        val vector = provider.embedQuery("semantic search query")

        assertNull("Tampered model must not produce embeddings", vector)
        assertNotNull(provider.lastError)
        assertTrue(
            "Expected integrity error, got: ${provider.lastError}",
            provider.lastError!!.contains("integrity", ignoreCase = true)
        )
        assertFalse(manager.verifyIntegrity())
        assertTrue(manager.state.value is EmbeddingModelManager.State.Failed)
    }

    @Test
    fun `migrateLegacyExternalModels removes untrusted legacy files and migrates verified ones`() = runBlocking {
        val legacyDir = File(context.getExternalFilesDir(null)!!, "models").apply { mkdirs() }
        val untrustedModel = File(legacyDir, EmbeddingModelManager.MODEL_FILE)
        val untrustedTok = File(legacyDir, EmbeddingModelManager.TOKENIZER_FILE)
        untrustedModel.writeBytes(validTfl3Payload(size = 128, fill = 0x55))
        untrustedTok.writeText("untrusted-tokenizer")

        // Without matching pinned digests, legacy external files must be deleted and not migrated.
        val defaultManager = EmbeddingModelManager(context, tokenStore)
        assertFalse(defaultManager.migrateLegacyExternalModels())
        assertFalse("Untrusted legacy model must be removed", untrustedModel.exists())
        assertFalse("Untrusted legacy tokenizer must be removed", untrustedTok.exists())
        assertFalse(defaultManager.isReady())

        // With matching pinned digests, valid legacy files are verified, migrated internally, and deleted externally.
        val validTokBytes = "verified-legacy-tokenizer".toByteArray()
        val validModelBytes = validTfl3Payload(size = 256, fill = 0x66)
        legacyDir.mkdirs()
        File(legacyDir, EmbeddingModelManager.MODEL_FILE).writeBytes(validModelBytes)
        File(legacyDir, EmbeddingModelManager.TOKENIZER_FILE).writeBytes(validTokBytes)

        val pinnedManager = EmbeddingModelManager(
            context = context,
            tokenStore = tokenStore,
            expectedModelSha256 = sha256Hex(validModelBytes),
            expectedTokenizerSha256 = sha256Hex(validTokBytes),
            expectedModelBytes = validModelBytes.size.toLong(),
            expectedTokenizerBytes = validTokBytes.size.toLong(),
            minModelBytes = 16L
        )
        assertTrue(pinnedManager.migrateLegacyExternalModels())
        assertTrue(pinnedManager.isReady())
        assertTrue(pinnedManager.verifyIntegrity())
        assertFalse(File(legacyDir, EmbeddingModelManager.MODEL_FILE).exists())
        assertFalse(File(legacyDir, EmbeddingModelManager.TOKENIZER_FILE).exists())
    }
}
