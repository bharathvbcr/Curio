package com.example.data.remote

import android.content.Context
import android.util.Log
import com.example.domain.model.Bookmark
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.FirebaseFirestoreSettings
import com.google.firebase.firestore.SetOptions
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import com.google.android.gms.tasks.Task

class FirebaseSyncManager(private val context: Context) : BookmarkCloudMirror {

    companion object {
        @Volatile private var persistenceConfigured = false

        /** Firestore WriteBatch limit is 500; page size matches for symmetry. */
        private const val PULL_PAGE_SIZE = 500L
        private const val MAX_PULL_PAGES = 20

        /**
         * Pure document → [Bookmark] mapping (no Firestore types, so it is unit-testable); null
         * when the fields lack an `id` or the document belongs to a different X account.
         *
         * Ownership: the subtree is keyed by the anonymous Firebase uid, which survives an X
         * sign-out, so a second X account on the same device would otherwise import the first
         * one's documents. A `userId` field that is present (non-blank) and differs from [userId]
         * drops the doc — a non-string value counts as "present and different" (fail closed). A
         * missing/blank field is accepted: every shipped Android and iOS build writes `userId`
         * on push, so only a hand-edited or foreign doc lacks it.
         *
         * `savedAt` missing-field rule (identical on iOS, `FirebaseSyncManager.bookmark(from:userId:)`):
         * an absent field reads as `0` — the local "unset" sentinel — and is NEVER back-filled from
         * `createdAt`. Readers already resolve date-added as `savedAt != 0 ? savedAt : createdAt`
         * ([Bookmark.addedAt]), so display is identical, whereas a fabricated non-zero value would
         * (a) stick, because pull reconciliation keeps any non-zero local `savedAt`, blocking a real
         * date from another copy, and (b) pollute [com.example.domain.model.SavedAtAssigner]'s
         * oldest/newest anchors with ancient tweet-post times.
         */
        internal fun bookmarkFromFields(userId: String, data: Map<String, Any?>): Bookmark? {
            fun string(key: String) = data[key] as? String
            fun long(key: String) = (data[key] as? Number)?.toLong()
            fun bool(key: String) = data[key] as? Boolean

            val id = string("id") ?: return null
            val owner = data["userId"]
            val ownerPresent = owner != null && !(owner is String && owner.isBlank())
            if (ownerPresent && owner != userId) return null

            val srcType = string("sourceType")?.let {
                runCatching { com.example.domain.model.SourceType.valueOf(it) }.getOrNull()
            }
            return Bookmark(
                id = id,
                text = string("text") ?: "",
                createdAt = long("createdAt") ?: System.currentTimeMillis(),
                userId = userId,
                title = string("title"),
                url = string("url"),
                summary = string("summary"),
                // TagCodec handles both the legacy CSV rows and current JSON-array writes.
                tags = com.example.data.local.TagCodec.decode(string("tags")),
                category = string("category"),
                imageUrl = string("imageUrl"),
                ocrText = string("ocrText"),
                isOcrScheduled = bool("isOcrScheduled") ?: false,
                isAnalyzed = bool("isAnalyzed") ?: false,
                sourceType = srcType,
                sourceId = string("sourceId"),
                sourceTitle = string("sourceTitle"),
                sourceAuthors = string("sourceAuthors"),
                sourceAbstract = string("sourceAbstract"),
                sourceExtra = string("sourceExtra"),
                referenceCount = long("referenceCount")?.toInt() ?: 1,
                entities = string("entities"),
                isDeepAnalyzed = bool("isDeepAnalyzed") ?: false,
                deepSummary = string("deepSummary"),
                // Written by buildMinimalMap; read back so a cloud-only row (fresh install) keeps them.
                isFavorite = bool("isFavorite") ?: false,
                isSavedForLater = bool("isSavedForLater") ?: false,
                spaceId = string("spaceId"),
                savedAt = long("savedAt") ?: 0L
            )
        }
    }

    private var firestoreInstance: FirebaseFirestore? = null

    init {
        try {
            ensureFirebaseInitialized()
            val db = FirebaseFirestore.getInstance()
            if (!persistenceConfigured) {
                synchronized(FirebaseSyncManager::class.java) {
                    if (!persistenceConfigured) {
                        db.firestoreSettings = FirebaseFirestoreSettings.Builder()
                            .setPersistenceEnabled(true)
                            .build()
                        persistenceConfigured = true
                    }
                }
            }
            firestoreInstance = db
            Log.d("FirebaseSyncManager", "Firebase Firestore initialized successfully.")
        } catch (e: Exception) {
            Log.e("FirebaseSyncManager", "Failed to obtain Firestore instance: ${e.message}")
        }
    }

    /**
     * Ensures an authenticated Firebase session and returns its uid, or null if sign-in failed.
     * The returned uid is used as the Firestore path key (see [userBookmarks]) so the security
     * rule `request.auth.uid == {path uid}` is satisfied.
     */
    private suspend fun ensureAuthenticated(): String? {
        val auth = com.google.firebase.auth.FirebaseAuth.getInstance()
        auth.currentUser?.let { return it.uid }
        return try {
            auth.signInAnonymously().awaitTask().user?.uid
        } catch (e: Exception) {
            Log.w("FirebaseSyncManager", "Anonymous auth failed — Firestore ops skipped", e)
            null
        }
    }

    private fun ensureFirebaseInitialized() {
        if (FirebaseApp.getApps(context).isEmpty()) {
            val options = FirebaseOptions.Builder()
                .setApplicationId("1:101405038565:android:6fd52662a59a4b8f8b855f")
                .setProjectId("curio-cloud-sync")
                .setApiKey("mock_firebase_api_key_curio_studio_platform_sync")
                .build()
            FirebaseApp.initializeApp(context, options)
            Log.d("FirebaseSyncManager", "FirebaseApp initialized with manual fallback credentials.")
        }
    }

    /**
     * Per-user bookmark subcollection, keyed on the Firebase auth uid (NOT the X userId). Scoping
     * documents under `users/{authUid}/bookmarks/{id}` lets the Firestore security rules enforce
     * ownership by PATH (`request.auth.uid == {path uid}`) — see firestore.rules at the repo root.
     *
     * The X identity still lives in each document's `userId` field (see [buildMinimalMap]) so a
     * pulled bookmark can be re-associated with the local user. Because the path uses the anonymous
     * auth uid, sync is per-device: a reinstall mints a new uid and starts a fresh cloud subtree.
     * Cross-device sync would require a custom token whose uid == X userId (needs a backend).
     */
    private fun userBookmarks(db: FirebaseFirestore, authUid: String) =
        db.collection("users").document(authUid).collection("bookmarks")

    /**
     * Converts a Play Services Task into a suspendable coroutine result.
     */
    private suspend fun <T> Task<T>.awaitTask(): T = suspendCancellableCoroutine { continuation ->
        addOnCompleteListener { task ->
            if (task.isSuccessful) {
                continuation.resume(task.result)
            } else {
                continuation.resumeWithException(task.exception ?: Exception("Firebase execution failure"))
            }
        }
    }

    /**
     * Minimal sync payload — omits large PII/content fields (text, ocrText, deepSummary,
     * entities, sourceAbstract) that should remain on-device only.
     */
    private fun buildMinimalMap(userId: String, bookmark: Bookmark): HashMap<String, Any?> = hashMapOf(
        "id" to bookmark.id,
        "userId" to userId,
        "createdAt" to bookmark.createdAt,
        "updatedAt" to FieldValue.serverTimestamp(),
        "isFavorite" to bookmark.isFavorite,
        "isSavedForLater" to bookmark.isSavedForLater,
        "spaceId" to bookmark.spaceId,
        "sourceType" to bookmark.sourceType?.name,
        "sourceId" to bookmark.sourceId,
        "title" to bookmark.title,
        "url" to bookmark.url,
        // 0 = "unset" travels as 0; see [mapDocument] for the shared missing-field rule.
        "savedAt" to bookmark.savedAt
    )

    /**
     * Push or update a single bookmark to Firebase Firestore.
     */
    override suspend fun pushBookmark(userId: String, bookmark: Bookmark) {
        val authUid = ensureAuthenticated() ?: run {
            Log.w("FirebaseSyncManager", "Skipping Firestore op: not authenticated")
            return
        }
        val db = firestoreInstance ?: return
        try {
            userBookmarks(db, authUid)
                .document(bookmark.id)
                .set(buildMinimalMap(userId, bookmark), SetOptions.merge())
                .awaitTask()
            Log.d("FirebaseSyncManager", "Pushed bookmark successfully to Firestore: ${bookmark.id}")
        } catch (e: Exception) {
            Log.e("FirebaseSyncManager", "Error pushing bookmark ${bookmark.id} to Firestore: ${e.message}")
        }
    }

    /**
     * Bulk upload bookmark list to Firestore using WriteBatch (max 500 per batch).
     */
    override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) {
        val authUid = ensureAuthenticated() ?: run {
            Log.w("FirebaseSyncManager", "Skipping Firestore op: not authenticated")
            return
        }
        val db = firestoreInstance ?: return
        val userRef = userBookmarks(db, authUid)
        try {
            bookmarks.chunked(500).forEach { chunk ->
                val batch = db.batch()
                chunk.forEach { bookmark ->
                    val ref = userRef.document(bookmark.id)
                    batch.set(ref, buildMinimalMap(userId, bookmark), SetOptions.merge())
                }
                batch.commit().awaitTask()
            }
            Log.d("FirebaseSyncManager", "Bulk pushed ${bookmarks.size} bookmarks to Firestore.")
        } catch (e: Exception) {
            Log.e("FirebaseSyncManager", "Error bulk pushing bookmarks to Firestore: ${e.message}")
        }
    }

    /**
     * Pull all bookmarks associated with a specific user from Firebase Firestore.
     *
     * Cursor-paginated (`orderBy __name__` + `startAfter`) so a large cloud subtree streams in
     * fixed-size pages instead of one unbounded response held fully in memory, and hard-capped
     * at [MAX_PULL_DOCS] so even a runaway subtree cannot balloon past a known bound.
     */
    override suspend fun pullBookmarks(userId: String): CloudPullSnapshot {
        val authUid = ensureAuthenticated() ?: run {
            Log.w("FirebaseSyncManager", "Skipping Firestore op: not authenticated")
            return CloudPullSnapshot(emptyList(), emptyMap())
        }
        val db = firestoreInstance ?: return CloudPullSnapshot(emptyList(), emptyMap())
        return try {
            val bookmarks = mutableListOf<Bookmark>()
            val updatedStampById = mutableMapOf<String, Long>()
            var lastDoc: com.google.firebase.firestore.DocumentSnapshot? = null
            var pages = 0
            do {
                var query = userBookmarks(db, authUid)
                    .orderBy(com.google.firebase.firestore.FieldPath.documentId())
                    .limit(PULL_PAGE_SIZE)
                if (lastDoc != null) query = query.startAfter(lastDoc)
                val querySnapshot = query.get().awaitTask()
                val docs = querySnapshot.documents

                for (doc in docs) {
                    mapDocument(userId, doc)?.let { bookmark ->
                        bookmarks += bookmark
                        doc.getTimestamp("updatedAt")?.toDate()?.time?.let {
                            updatedStampById[bookmark.id] = it
                        }
                    }
                }
                lastDoc = docs.lastOrNull()
                pages++
            } while (lastDoc != null && docs.size.toLong() == PULL_PAGE_SIZE && pages < MAX_PULL_PAGES)

            CloudPullSnapshot(bookmarks, updatedStampById)
        } catch (e: Exception) {
            Log.e("FirebaseSyncManager", "Error pulling user $userId bookmarks from Firestore: ${e.message}")
            CloudPullSnapshot(emptyList(), emptyMap())
        }
    }

    /** Maps one Firestore document for [userId]; null when it is malformed or owned by someone else. */
    private fun mapDocument(userId: String, doc: com.google.firebase.firestore.DocumentSnapshot): Bookmark? {
        val bookmark = bookmarkFromFields(userId, doc.data ?: return null)
        if (bookmark == null && doc.getString("id") != null) {
            Log.w("FirebaseSyncManager", "Skipping cloud doc ${doc.id} owned by another X account")
        }
        return bookmark
    }

    /**
     * Delete a list of bookmarks from Firestore using WriteBatch (perf-13).
     *
     * Previously each document was deleted in its own round-trip inside a loop, costing O(N)
     * RPCs. WriteBatch coalesces up to 500 deletes per commit, reducing network round-trips to
     * O(N/500) and cutting Firestore billing units proportionally.
     */
    override suspend fun deleteBookmarks(ids: List<String>) {
        if (ids.isEmpty()) return
        val authUid = ensureAuthenticated() ?: run {
            Log.w("FirebaseSyncManager", "Skipping Firestore op: not authenticated")
            return
        }
        val db = firestoreInstance ?: return
        try {
            ids.chunked(500).forEach { chunk ->
                val batch = db.batch()
                chunk.forEach { id ->
                    val ref = userBookmarks(db, authUid).document(id)
                    batch.delete(ref)
                }
                batch.commit().awaitTask()
                Log.d("FirebaseSyncManager", "Batch-deleted ${chunk.size} bookmarks from Firestore")
            }
        } catch (e: Exception) {
            Log.e("FirebaseSyncManager", "Failed to batch-delete bookmarks from Firestore: ${e.message}")
        }
    }
}
