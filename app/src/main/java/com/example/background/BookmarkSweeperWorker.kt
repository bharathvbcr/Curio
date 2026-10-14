package com.example.background

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.example.CurioApplication
import com.example.notifications.CurioTask
import okhttp3.OkHttpClient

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
            client = OkHttpClient.Builder()
                .connectTimeout(5, java.util.concurrent.TimeUnit.SECONDS)
                .readTimeout(5, java.util.concurrent.TimeUnit.SECONDS)
                .build(),
            cursor = PreferencesSweepCursor(applicationContext),
            deleteFromCloud = { ids -> appContainer.firebaseSyncManager.deleteBookmarks(ids) }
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

    companion object {
        private const val TAG = "BookmarkSweeperWorker"
        private const val PREFS = "curio_sweeper_prefs"
        private const val KEY_CURSOR_PREFIX = "cursor."
    }
}
