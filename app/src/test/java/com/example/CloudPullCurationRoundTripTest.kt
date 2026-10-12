package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.local.SpaceEntity
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory

/**
 * A cloud-only row (fresh install pulling a mirrored library) must arrive with the star,
 * read-later flag and Space the push wrote; for rows that already exist locally the local
 * curation stays authoritative (see `CloudPullMergeHardeningTest`).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CloudPullCurationRoundTripTest {

    private class PullingMirror(private val cloud: List<Bookmark>) : BookmarkCloudMirror {
        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(cloud, emptyMap())
        override suspend fun deleteBookmarks(ids: List<String>) = Unit
    }

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var tokenStore: TokenStore
    private lateinit var retrofit: Retrofit
    private val uid = "u1"

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        server = MockWebServer().also { it.start() }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        retrofit = Retrofit.Builder().baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi)).build()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = uid) }
        server.enqueue(MockResponse().setBody("""{"data":[],"meta":{}}"""))
    }

    @After
    fun teardown() {
        server.shutdown()
        db.close()
    }

    private fun repo(cloud: List<Bookmark>) = BookmarkRepositoryImpl(
        retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(), tokenStore,
        PullingMirror(cloud), retrofit.create(XAuthApi::class.java)
    )

    @Test
    fun `a cloud-only row keeps its star read-later flag and a space that exists here`() = runBlocking {
        db.spaceDao().upsertSpace(
            SpaceEntity(id = "space_9", userId = uid, name = "Reading", colorValue = 0, iconKey = "book", createdAt = 1)
        )
        val cloud = Bookmark(
            id = "c1", text = "", createdAt = 5, userId = uid, title = "Mirrored",
            isFavorite = true, isSavedForLater = true, spaceId = "space_9"
        )
        val repo = repo(listOf(cloud))
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        repo.close()

        val stored = db.bookmarkDao().getBookmarkById("c1")!!
        assertTrue(stored.isFavorite)
        assertTrue(stored.isSavedForLater)
        assertEquals("space_9", stored.spaceId)
    }

    @Test
    fun `a cloud-only row naming a space this device does not have arrives unfiled`() = runBlocking {
        // Spaces are not mirrored, so a fresh install has none of the pushing device's user Spaces.
        // Adopting the id would orphan the row: in no Space, yet skipped by every unfiled-only filer.
        db.spaceDao().upsertSpace(
            SpaceEntity(id = "space_other_user", userId = "u2", name = "Theirs", colorValue = 0, iconKey = "book", createdAt = 1)
        )
        val cloud = listOf(
            Bookmark(id = "c3", text = "", createdAt = 5, userId = uid, title = "Gone", spaceId = "space_missing"),
            Bookmark(id = "c4", text = "", createdAt = 6, userId = uid, title = "Foreign", spaceId = "space_other_user"),
            Bookmark(id = "c5", text = "", createdAt = 7, userId = uid, title = "Blank", spaceId = "  ")
        )
        val repo = repo(cloud)
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        repo.close()

        for (id in listOf("c3", "c4", "c5")) {
            assertNull("$id must arrive unfiled", db.bookmarkDao().getBookmarkById(id)!!.spaceId)
        }
    }

    @Test
    fun `an existing local row keeps its own curation over the cloud copy`() = runBlocking {
        db.bookmarkDao().insertBookmarks(
            listOf(BookmarkEntity(id = "c2", text = "body", createdAt = 5, userId = uid, isFavorite = false, spaceId = "space_local"))
        )
        val cloud = Bookmark(
            id = "c2", text = "", createdAt = 5, userId = uid, title = "Mirrored",
            isFavorite = true, isSavedForLater = true, spaceId = "space_cloud"
        )
        val repo = repo(listOf(cloud))
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        repo.close()

        val stored = db.bookmarkDao().getBookmarkById("c2")!!
        assertEquals(false, stored.isFavorite)
        assertEquals(false, stored.isSavedForLater)
        assertEquals("space_local", stored.spaceId)
    }
}
