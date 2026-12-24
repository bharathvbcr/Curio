package com.example

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.ProviderInfo
import android.content.pm.Signature
import android.database.Cursor
import android.net.Uri
import androidx.appfunctions.AppFunctionContext
import androidx.appfunctions.AppFunctionDeniedException
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.appfunctions.CurioFunctions
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.FirebaseSyncManager
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.AuthRepositoryImpl
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.interop.ChronosFlowBridge
import com.example.interop.ChronosInteropContract
import com.example.interop.ShadowSigningCertificatePackageManager
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import java.security.MessageDigest

/**
 * Offline Robolectric verification that all Android AppFunctions by-ID handlers enforce active-user
 * authentication and per-account ownership isolation across sign-out and account switching.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [ShadowSigningCertificatePackageManager::class])
class CurioFunctionsAuthTest {

    private lateinit var context: Context
    private lateinit var db: AppDatabase
    private lateinit var tokenStore: TokenStore
    private lateinit var authRepo: AuthRepositoryImpl
    private lateinit var bookmarkRepo: BookmarkRepositoryImpl
    private lateinit var curioFunctions: CurioFunctions
    private lateinit var fnCtx: AppFunctionContext

    private val userABookmarkId = "bookmark-owned-by-user-A"
    private val userBBookmarkId = "bookmark-owned-by-user-B"

    class RecordingChronosProvider : ContentProvider() {
        override fun onCreate(): Boolean = true
        override fun query(
            uri: Uri,
            projection: Array<out String>?,
            selection: String?,
            selectionArgs: Array<out String>?,
            sortOrder: String?
        ): Cursor? = null
        override fun getType(uri: Uri): String? = null
        override fun insert(uri: Uri, values: ContentValues?): Uri {
            recordedInserts.add(values ?: ContentValues())
            return Uri.withAppendedPath(uri, recordedInserts.size.toString())
        }
        override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
        override fun update(
            uri: Uri,
            values: ContentValues?,
            selection: String?,
            selectionArgs: Array<out String>?
        ): Int = 0

        companion object {
            val recordedInserts = mutableListOf<ContentValues>()
        }
    }

    @Before
    fun setup() {
        RecordingChronosProvider.recordedInserts.clear()
        context = ApplicationProvider.getApplicationContext()

        // ChronosFlowBridge pins ChronosFlow's signing certificate, so install the provider package
        // with a known signature and trust its digest; otherwise every handoff fails closed.
        val chronosSignature = Signature("test-chronosflow-signing-cert".toByteArray())
        Shadows.shadowOf(context.packageManager).installPackage(
            PackageInfo().apply {
                packageName = ChronosInteropContract.CHRONOSFLOW_PACKAGE
                @Suppress("DEPRECATION")
                signatures = arrayOf(chronosSignature)
            }
        )
        val providerInfo = ProviderInfo().apply {
            authority = ChronosInteropContract.PROVIDER_AUTHORITY
            packageName = ChronosInteropContract.CHRONOSFLOW_PACKAGE
            name = RecordingChronosProvider::class.java.name
        }
        Shadows.shadowOf(context.packageManager).addOrUpdateProvider(providerInfo)
        Robolectric.buildContentProvider(RecordingChronosProvider::class.java)
            .create(providerInfo)

        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()

        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        val retrofit = Retrofit.Builder()
            .baseUrl("https://localhost/")
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()
        val authApi = retrofit.create(XAuthApi::class.java)
        val bookmarksApi = retrofit.create(XBookmarksApi::class.java)

        tokenStore = TokenStore(context)
        // No onLogoutCleanup: logout only clears the session, so user-A's row stays in Room and the
        // by-ID guards are verified independently of the logout data wipe (covered by
        // UserScopedAuthorizationAndLogoutTest).
        authRepo = AuthRepositoryImpl(authApi, tokenStore)
        bookmarkRepo = BookmarkRepositoryImpl(
            bookmarksApi,
            db.bookmarkDao(),
            db.spaceDao(),
            tokenStore,
            FirebaseSyncManager(context),
            authApi
        )
        curioFunctions = CurioFunctions(
            bookmarkRepository = bookmarkRepo,
            tokenStore = tokenStore,
            chronosFlowBridge = ChronosFlowBridge(
                context,
                allowedSigningCertDigests = listOf(
                    MessageDigest.getInstance("SHA-256").digest(chronosSignature.toByteArray())
                ),
            )
        )
        fnCtx = object : AppFunctionContext {
            override val context: Context get() = this@CurioFunctionsAuthTest.context
        }

        runBlocking {
            tokenStore.setAgentWritesAllowed(true)
            tokenStore.saveTokens(
                accessToken = "inert-token-A",
                refreshToken = "inert-refresh-A",
                userId = "user-A"
            )
            db.bookmarkDao().insertBookmarks(
                listOf(
                    BookmarkEntity(
                        id = userABookmarkId,
                        text = "Attention Is All You Need https://arxiv.org/abs/1706.03762",
                        createdAt = 1_700_000_000_000L,
                        userId = "user-A",
                        title = "Attention Is All You Need",
                        url = "https://arxiv.org/abs/1706.03762",
                        sourceType = "ARXIV",
                        sourceId = "1706.03762",
                        sourceTitle = "Attention Is All You Need",
                        sourceAuthors = "Vaswani et al.",
                        isFavorite = false,
                        notes = "user-A original note"
                    ),
                    BookmarkEntity(
                        id = userBBookmarkId,
                        text = "FlashAttention https://arxiv.org/abs/2205.14135",
                        createdAt = 1_700_000_000_001L,
                        userId = "user-B",
                        title = "FlashAttention",
                        url = "https://arxiv.org/abs/2205.14135",
                        sourceType = "ARXIV",
                        sourceId = "2205.14135",
                        sourceTitle = "FlashAttention",
                        sourceAuthors = "Dao et al.",
                        isFavorite = false,
                        notes = "user-B original note"
                    )
                )
            )
        }
    }

    @After
    fun teardown() {
        bookmarkRepo.close()
        db.close()
    }

    private suspend fun assertDenied(label: String, block: suspend () -> Unit) {
        try {
            block()
            fail("Expected AppFunctionDeniedException for $label")
        } catch (e: AppFunctionDeniedException) {
            assertTrue(
                "Expected not-signed-in message for $label, got: ${e.errorMessage}",
                e.errorMessage?.contains("Not signed in") == true
            )
        }
    }

    @Test
    fun `signed-out and cross-account by-ID calls are rejected without side effects`() = runBlocking {
        authRepo.logout()

        // Signed-out calls must throw AppFunctionDeniedException without mutating DB or handing off.
        assertDenied("getBookmarkDetail") {
            curioFunctions.getBookmarkDetail(fnCtx, userABookmarkId)
        }
        assertDenied("exportCitation") {
            curioFunctions.exportCitation(fnCtx, userABookmarkId)
        }
        assertDenied("addNoteToBookmark") {
            curioFunctions.addNoteToBookmark(fnCtx, userABookmarkId, "marker-note")
        }
        assertDenied("toggleFavorite") {
            curioFunctions.toggleFavorite(fnCtx, userABookmarkId, true)
        }
        assertDenied("remindToReadLater") {
            curioFunctions.remindToReadLater(fnCtx, userABookmarkId, 60)
        }
        assertDenied("captureToChronosInbox") {
            curioFunctions.captureToChronosInbox(fnCtx, userABookmarkId)
        }
        assertDenied("createChronosTask") {
            curioFunctions.createChronosTask(fnCtx, userABookmarkId, "Follow up")
        }

        val afterSignedOut = db.bookmarkDao().getBookmarkById(userABookmarkId)!!
        assertFalse(afterSignedOut.isFavorite)
        assertEquals("user-A original note", afterSignedOut.notes)
        assertTrue(RecordingChronosProvider.recordedInserts.isEmpty())

        // Sign in as user-B; cross-account calls for user-A's bookmark must return null with no side effects.
        tokenStore.saveTokens(
            accessToken = "inert-token-B",
            refreshToken = "inert-refresh-B",
            userId = "user-B"
        )

        assertNull(curioFunctions.getBookmarkDetail(fnCtx, userABookmarkId))
        assertNull(curioFunctions.exportCitation(fnCtx, userABookmarkId))
        assertNull(curioFunctions.addNoteToBookmark(fnCtx, userABookmarkId, "cross-account-note"))
        assertNull(curioFunctions.toggleFavorite(fnCtx, userABookmarkId, true))
        assertNull(curioFunctions.remindToReadLater(fnCtx, userABookmarkId, 60))
        assertNull(curioFunctions.captureToChronosInbox(fnCtx, userABookmarkId))
        assertNull(curioFunctions.createChronosTask(fnCtx, userABookmarkId, "Hijack task"))

        val afterCrossAccount = db.bookmarkDao().getBookmarkById(userABookmarkId)!!
        assertFalse(afterCrossAccount.isFavorite)
        assertEquals("user-A original note", afterCrossAccount.notes)
        assertTrue(RecordingChronosProvider.recordedInserts.isEmpty())

        // Owner (user-B) can still read, mutate, export, and hand off their own bookmark.
        assertNotNull(curioFunctions.getBookmarkDetail(fnCtx, userBBookmarkId))
        assertTrue(curioFunctions.exportCitation(fnCtx, userBBookmarkId)?.contains("2205.14135") == true)
        assertNotNull(curioFunctions.addNoteToBookmark(fnCtx, userBBookmarkId, "user-B updated note"))
        assertTrue(curioFunctions.toggleFavorite(fnCtx, userBBookmarkId, true)?.isFavorite == true)
        assertTrue(curioFunctions.remindToReadLater(fnCtx, userBBookmarkId, 60)?.success == true)
        assertTrue(curioFunctions.captureToChronosInbox(fnCtx, userBBookmarkId)?.success == true)
        assertTrue(curioFunctions.createChronosTask(fnCtx, userBBookmarkId, "Read FlashAttention")?.success == true)

        val updatedUserB = db.bookmarkDao().getBookmarkByIdForUser(userBBookmarkId, "user-B")!!
        assertTrue(updatedUserB.isFavorite)
        assertEquals("user-B updated note", updatedUserB.notes)
        assertEquals(3, RecordingChronosProvider.recordedInserts.size)
    }
}
