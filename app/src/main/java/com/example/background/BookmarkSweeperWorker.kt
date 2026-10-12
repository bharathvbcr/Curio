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
        val sweeper = BookmarkLinkSweeper(
            dao = appContainer.database.bookmarkDao(),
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

    /** Persists the sweep position so successive cycles cover the whole library. */
    private class PreferencesSweepCursor(context: Context) : SweepCursor {
        private val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        override fun get(): String? = prefs.getString(KEY_CURSOR, null)
        override fun set(id: String) = prefs.edit().putString(KEY_CURSOR, id).apply()
    }

    companion object {
        private const val TAG = "BookmarkSweeperWorker"
        private const val PREFS = "curio_sweeper_prefs"
        private const val KEY_CURSOR = "cursor"
    }
}
