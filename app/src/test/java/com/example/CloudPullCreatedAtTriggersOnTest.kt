package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory

/**
 * `createdAt` through a full cloud pull on a database built exactly as production builds it
 * ([AppDatabase.configure], triggers ON). `createdAt` is the X post's date and the `addedAt`
 * fallback (`CASE WHEN savedAt != 0 THEN savedAt ELSE createdAt END`), so a pulled document — which
 * may be stale, or may lack the field entirely and decode to "now" — must not move a row that
 * already has one. Rule (both platforms): a local non-zero `createdAt` wins; the cloud value fills
 * only a zero local one; a cloud-only row keeps the cloud value.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CloudPullCreatedAtTriggersOnTest {

    private class Mirror(var cloud: List<Bookmark> = emptyList()) : BookmarkCloudMirror {
        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(cloud, emptyMap())
        override suspend fun deleteBookmarks(ids: List<String>) = Unit
    }

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val uid = "u1"
    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var tokenStore: TokenStore
    private lateinit var retrofit: Retrofit
    private val mirror = Mirror()
    private val repos = mutableListOf<BookmarkRepositoryImpl>()

    @Before
    fun setup() {
        server = MockWebServer().also { it.start() }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        retrofit = Retrofit.Builder().baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi)).build()
        db = AppDatabase.configure(Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java))
            .allowMainThreadQueries().build()
        tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = uid) }
    }

    @After
    fun teardown() {
        repos.forEach { it.close() }
        server.shutdown()
        db.close()
    }

    private fun repo() = BookmarkRepositoryImpl(
        retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(), tokenStore,
        mirror, retrofit.create(XAuthApi::class.java)
    ).also { repos += it }

    private fun stored(id: String): BookmarkEntity = runBlocking { db.bookmarkDao().getBookmarkById(id) }!!

    private fun seed(vararg rows: BookmarkEntity) = runBlocking { db.bookmarkDao().insertBookmarks(rows.toList()) }

    private fun row(id: String, createdAt: Long, updatedAt: Long = 1_000L) =
        BookmarkEntity(id = id, text = "body $id", createdAt = createdAt, userId = uid, updatedAt = updatedAt)

    private fun cloudRow(id: String, createdAt: Long) =
        Bookmark(id = id, text = "body $id", createdAt = createdAt, userId = uid, title = "Mirrored $id")

    private fun pull(vararg cloud: Bookmark) {
        mirror.cloud = cloud.toList()
        server.enqueue(MockResponse().setBody("""{"data":[],"meta":{}}"""))
        assertTrue(runBlocking { repo().syncBookmarks(uid, fetchNextPage = false) }.isSuccess)
    }

    @Test
    fun `a stale or missing-field cloud createdAt never moves a local row`() {
        seed(row("old", createdAt = 500L), row("recent", createdAt = 800L))
        // "old" mirrors a later value; "recent" mirrors the decode-time "now" a missing field becomes.
        val now = System.currentTimeMillis()
        pull(cloudRow("old", createdAt = 9_999_999_999_999L), cloudRow("recent", createdAt = now))

        assertEquals(500L, stored("old").createdAt)
        assertEquals(800L, stored("recent").createdAt)
        // The addedAt fallback orders by createdAt when savedAt is unset: the library order is unchanged.
        val order = runBlocking { db.bookmarkDao().getBookmarks(uid).first() }.map { it.id }
        assertEquals(listOf("recent", "old"), order)
    }

    @Test
    fun `a zero local createdAt takes the cloud value`() {
        seed(row("unset", createdAt = 0L))
        pull(cloudRow("unset", createdAt = 1_700_000_000_000L))

        assertEquals(1_700_000_000_000L, stored("unset").createdAt)
    }

    @Test
    fun `a cloud-only row keeps the cloud createdAt`() {
        pull(cloudRow("fresh", createdAt = 1_700_000_000_123L))

        assertEquals(1_700_000_000_123L, stored("fresh").createdAt)
    }
}
