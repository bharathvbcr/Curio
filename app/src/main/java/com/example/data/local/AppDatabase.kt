package com.example.data.local

import android.content.Context
import androidx.room.Database
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase
import com.example.BuildConfig

@Database(
    entities = [
        BookmarkEntity::class,
        BookmarkEmbeddingEntity::class,
        SpaceEntity::class,
        SemanticCacheEntity::class
    ],
    version = 15,
    exportSchema = true
)
abstract class AppDatabase : RoomDatabase() {
    abstract fun bookmarkDao(): BookmarkDao
    abstract fun spaceDao(): SpaceDao
    abstract fun semanticCacheDao(): SemanticCacheDao

    companion object {
        @Volatile
        private var INSTANCE: AppDatabase? = null

        /**
         * v6 → v7: introduces Spaces. Adds the `spaceId` column to `bookmarks` and creates the
         * `spaces` table, preserving existing bookmarks rather than dropping the database.
         */
        private val MIGRATION_6_7 = object : Migration(6, 7) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE bookmarks ADD COLUMN spaceId TEXT")
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS spaces (
                        id TEXT NOT NULL PRIMARY KEY,
                        userId TEXT NOT NULL,
                        name TEXT NOT NULL,
                        colorValue INTEGER NOT NULL,
                        iconKey TEXT NOT NULL,
                        createdAt INTEGER NOT NULL
                    )
                    """.trimIndent()
                )
                db.execSQL("CREATE INDEX IF NOT EXISTS index_spaces_userId ON spaces (userId)")
            }
        }

        /** v7 → v8: adds the per-bookmark personal `notes` annotation column. */
        private val MIGRATION_7_8 = object : Migration(7, 8) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE bookmarks ADD COLUMN notes TEXT")
            }
        }

        /**
         * v8 → v9: Smart Spaces + customization. Adds `description`, `isPinned`, `sortIndex` and
         * `rulesJson` to `spaces`. All carry safe defaults so existing Spaces become plain,
         * unpinned, rule-less collections without any data loss.
         */
        private val MIGRATION_8_9 = object : Migration(8, 9) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE spaces ADD COLUMN description TEXT NOT NULL DEFAULT ''")
                db.execSQL("ALTER TABLE spaces ADD COLUMN isPinned INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE spaces ADD COLUMN sortIndex INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE spaces ADD COLUMN rulesJson TEXT NOT NULL DEFAULT ''")
            }
        }

        /**
         * v9 → v10: adds indices for Space-membership and category filtering. Index names match
         * Room's generated convention (`index_<table>_<cols>`) so the post-migration schema hash
         * validates. No data change — pure index creation.
         */
        private val MIGRATION_9_10 = object : Migration(9, 10) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("CREATE INDEX IF NOT EXISTS index_bookmarks_spaceId ON bookmarks (spaceId)")
                db.execSQL("CREATE INDEX IF NOT EXISTS index_bookmarks_userId_category ON bookmarks (userId, category)")
            }
        }

        /**
         * v10 → v11: adds indices for embedding backfill and enrichment queries. Index names match
         * Room's generated convention (`index_<table>_<cols>`) so the post-migration schema hash
         * validates. No data change — pure index creation.
         */
        private val MIGRATION_10_11 = object : Migration(10, 11) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("CREATE INDEX IF NOT EXISTS index_bookmarks_isAnalyzed ON bookmarks (isAnalyzed)")
                db.execSQL("CREATE INDEX IF NOT EXISTS index_bookmarks_userId_isAnalyzed ON bookmarks (userId, isAnalyzed)")
            }
        }

        /**
         * v11 → v12: adds the on-device semantic response cache (`semantic_cache`). Column and
         * index definitions mirror Room's generated schema for [SemanticCacheEntity] exactly so
         * the post-migration schema hash validates. Pure additive change — no existing data touched.
         */
        private val MIGRATION_11_12 = object : Migration(11, 12) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS semantic_cache (
                        id TEXT NOT NULL PRIMARY KEY,
                        userId TEXT NOT NULL,
                        queryText TEXT NOT NULL,
                        queryHash TEXT NOT NULL,
                        embedding BLOB,
                        response TEXT NOT NULL,
                        modelTier TEXT NOT NULL,
                        createdAt INTEGER NOT NULL,
                        lastAccessAt INTEGER NOT NULL,
                        expiresAt INTEGER NOT NULL,
                        hitCount INTEGER NOT NULL
                    )
                    """.trimIndent()
                )
                db.execSQL("CREATE INDEX IF NOT EXISTS index_semantic_cache_userId_queryHash ON semantic_cache (userId, queryHash)")
                db.execSQL("CREATE INDEX IF NOT EXISTS index_semantic_cache_userId ON semantic_cache (userId)")
                db.execSQL("CREATE INDEX IF NOT EXISTS index_semantic_cache_expiresAt ON semantic_cache (expiresAt)")
            }
        }

        /**
         * v12 → v13: adds the last-local-write stamp `updatedAt` to `bookmarks`, maintained by
         * two table triggers so every write path is stamped without touching any DAO query
         * (see [installUpdatedAtTriggers]). INSERT-OR-REPLACE upserts delete+insert, hence the
         * companion AFTER INSERT trigger. Existing rows start at 0 ("never locally written since
         * this migration").
         */
        internal val MIGRATION_12_13 = object : Migration(12, 13) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE bookmarks ADD COLUMN updatedAt INTEGER NOT NULL DEFAULT 0")
                installUpdatedAtTriggers(db)
            }
        }

        private const val NOW_MS = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)"

        /**
         * The `updatedAt` triggers, the single owner of their DDL. Room creates a fresh install from
         * the entity schema alone (triggers are not part of it), so this runs from [MIGRATION_12_13]
         * and [MIGRATION_13_14] (which rebuilds the table) for upgraded databases and from [updatedAtTriggers] for every other one. `IF NOT EXISTS`
         * makes it idempotent: safe on every open, and it repairs a v13+ database created without them.
         *
         * Room's InvalidationTracker switches `PRAGMA recursive_triggers` ON for every connection it
         * opens, so a trigger whose body updates its own table fires itself until SQLite aborts the
         * write ("too many levels of trigger recursion"). The shipped `bookmarks_touch_updated_at_*`
         * triggers did exactly that — they only appeared to work in tests that bypassed Room — so they
         * are dropped here and replaced by `bookmarks_stamp_updated_at_*`. The UPDATE trigger now acts
         * only when the statement left `updatedAt` as it was, and its own write always moves it
         * strictly forward (`MAX(now, previous + 1)`), so it fires at most once per write and stamps
         * stay strictly increasing even for two writes in the same millisecond.
         *
         * The INSERT trigger stamps only a row inserted unstamped (`updatedAt` 0): that is a creation.
         * A row inserted WITH a stamp is a sync adoption (cloud pull, X-sync merge carrying the stored
         * value) and keeps it; stamping it too would overwrite the cloud stamp `mergeCloudPull` adopts
         * and make every later pull look "local is newer". A local edit that rewrites the whole row
         * must therefore hand over a zero stamp, or leave it unchanged on an UPDATE (which restamps).
         */
        internal fun installUpdatedAtTriggers(db: SupportSQLiteDatabase) {
            db.execSQL("DROP TRIGGER IF EXISTS bookmarks_touch_updated_at_update")
            db.execSQL("DROP TRIGGER IF EXISTS bookmarks_touch_updated_at_insert")
            db.execSQL(
                """
                CREATE TRIGGER IF NOT EXISTS bookmarks_stamp_updated_at_update
                AFTER UPDATE ON bookmarks
                WHEN NEW.updatedAt IS OLD.updatedAt
                BEGIN
                    UPDATE bookmarks SET updatedAt = MAX($NOW_MS, NEW.updatedAt + 1)
                    WHERE id = NEW.id;
                END
                """.trimIndent()
            )
            // The first insert trigger stamped unconditionally, so every INSERT OR REPLACE (the pull
            // merge, the X-sync merge) overwrote the cloud stamp it was carrying. `IF NOT EXISTS`
            // would keep that definition on an already-installed database, hence the new name and the drop.
            db.execSQL("DROP TRIGGER IF EXISTS bookmarks_stamp_updated_at_insert")
            db.execSQL(
                """
                CREATE TRIGGER IF NOT EXISTS bookmarks_stamp_unstamped_insert
                AFTER INSERT ON bookmarks
                WHEN NEW.updatedAt IS NULL OR NEW.updatedAt <= 0
                BEGIN
                    UPDATE bookmarks SET updatedAt = $NOW_MS WHERE id = NEW.id;
                END
                """.trimIndent()
            )
        }

        /**
         * Installs the `updatedAt` triggers on fresh installs (`onCreate`) and repairs databases
         * that predate this callback (`onOpen`), so a row's last-local-write stamp is maintained no
         * matter how the file came to exist.
         */
        internal val updatedAtTriggers = object : RoomDatabase.Callback() {
            override fun onCreate(db: SupportSQLiteDatabase) = installUpdatedAtTriggers(db)
            override fun onOpen(db: SupportSQLiteDatabase) = installUpdatedAtTriggers(db)
        }

        /**
         * v13 → v14: extracts `embedding` out of `bookmarks` into a dedicated `bookmark_embeddings`
         * table so primary `bookmarks` reads never pull multi-KB BLOBs through Android's
         * `CursorWindow` and embedding writes do not invalidate `bookmarks` Flow observers.
         *
         * Copies existing non-null embeddings, rebuilds `bookmarks` without `embedding`, and
         * recreates all six `bookmarks` indices plus the `updatedAt` triggers ([installUpdatedAtTriggers]).
         * Triggers are installed after the table swap so existing `updatedAt` stamps are preserved.
         */
        internal val MIGRATION_13_14 = object : Migration(13, 14) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS `bookmark_embeddings` (
                        `bookmarkId` TEXT NOT NULL,
                        `userId` TEXT NOT NULL,
                        `embedding` BLOB NOT NULL,
                        PRIMARY KEY(`bookmarkId`)
                    )
                    """.trimIndent()
                )
                db.execSQL(
                    "CREATE INDEX IF NOT EXISTS `index_bookmark_embeddings_userId` ON `bookmark_embeddings` (`userId`)"
                )
                db.execSQL(
                    """
                    INSERT OR REPLACE INTO `bookmark_embeddings` (`bookmarkId`, `userId`, `embedding`)
                    SELECT `id`, `userId`, `embedding` FROM `bookmarks` WHERE `embedding` IS NOT NULL
                    """.trimIndent()
                )
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS `bookmarks_new` (
                        `id` TEXT NOT NULL,
                        `text` TEXT NOT NULL,
                        `createdAt` INTEGER NOT NULL,
                        `userId` TEXT NOT NULL,
                        `title` TEXT,
                        `url` TEXT,
                        `summary` TEXT,
                        `tags` TEXT,
                        `category` TEXT,
                        `imageUrl` TEXT,
                        `ocrText` TEXT,
                        `isOcrScheduled` INTEGER NOT NULL,
                        `isAnalyzed` INTEGER NOT NULL,
                        `sourceType` TEXT,
                        `sourceId` TEXT,
                        `sourceTitle` TEXT,
                        `sourceAuthors` TEXT,
                        `sourceAbstract` TEXT,
                        `sourceExtra` TEXT,
                        `referenceCount` INTEGER NOT NULL,
                        `entities` TEXT,
                        `isDeepAnalyzed` INTEGER NOT NULL,
                        `deepSummary` TEXT,
                        `isFavorite` INTEGER NOT NULL,
                        `isSavedForLater` INTEGER NOT NULL,
                        `authorName` TEXT,
                        `authorUsername` TEXT,
                        `imageAltText` TEXT,
                        `spaceId` TEXT,
                        `notes` TEXT,
                        `updatedAt` INTEGER NOT NULL DEFAULT 0,
                        PRIMARY KEY(`id`)
                    )
                    """.trimIndent()
                )
                db.execSQL(
                    """
                    INSERT INTO `bookmarks_new` (
                        `id`, `text`, `createdAt`, `userId`, `title`, `url`, `summary`, `tags`,
                        `category`, `imageUrl`, `ocrText`, `isOcrScheduled`, `isAnalyzed`,
                        `sourceType`, `sourceId`, `sourceTitle`, `sourceAuthors`, `sourceAbstract`,
                        `sourceExtra`, `referenceCount`, `entities`, `isDeepAnalyzed`, `deepSummary`,
                        `isFavorite`, `isSavedForLater`, `authorName`, `authorUsername`,
                        `imageAltText`, `spaceId`, `notes`, `updatedAt`
                    )
                    SELECT
                        `id`, `text`, `createdAt`, `userId`, `title`, `url`, `summary`, `tags`,
                        `category`, `imageUrl`, `ocrText`, `isOcrScheduled`, `isAnalyzed`,
                        `sourceType`, `sourceId`, `sourceTitle`, `sourceAuthors`, `sourceAbstract`,
                        `sourceExtra`, `referenceCount`, `entities`, `isDeepAnalyzed`, `deepSummary`,
                        `isFavorite`, `isSavedForLater`, `authorName`, `authorUsername`,
                        `imageAltText`, `spaceId`, `notes`, `updatedAt`
                    FROM `bookmarks`
                    """.trimIndent()
                )
                db.execSQL("DROP TABLE `bookmarks`")
                db.execSQL("ALTER TABLE `bookmarks_new` RENAME TO `bookmarks`")

                // Recreate all six indices matching Room's exact naming convention.
                db.execSQL("CREATE INDEX IF NOT EXISTS `index_bookmarks_userId_createdAt` ON `bookmarks` (`userId`, `createdAt`)")
                db.execSQL("CREATE INDEX IF NOT EXISTS `index_bookmarks_userId_sourceId` ON `bookmarks` (`userId`, `sourceId`)")
                db.execSQL("CREATE INDEX IF NOT EXISTS `index_bookmarks_spaceId` ON `bookmarks` (`spaceId`)")
                db.execSQL("CREATE INDEX IF NOT EXISTS `index_bookmarks_userId_category` ON `bookmarks` (`userId`, `category`)")
                db.execSQL("CREATE INDEX IF NOT EXISTS `index_bookmarks_isAnalyzed` ON `bookmarks` (`isAnalyzed`)")
                db.execSQL("CREATE INDEX IF NOT EXISTS `index_bookmarks_userId_isAnalyzed` ON `bookmarks` (`userId`, `isAnalyzed`)")

                // DROP TABLE took the triggers with it. Install the current (non-recursing) set, never
                // the `bookmarks_touch_updated_at_*` pair v13 shipped; after the copy, so the
                // carried `updatedAt` stamps are preserved.
                installUpdatedAtTriggers(db)
            }
        }

        /**
         * v14 → v15: adds the date-added column `savedAt` and its `(userId, savedAt)` index (name
         * matches Room's generated convention so the post-migration schema hash validates).
         * Existing rows start at 0 ("predates the column") and readers fall back to `createdAt`,
         * so no library is reordered by the upgrade. Mirrors the iOS v12→v13 stage.
         *
         * Two development lines each shipped their own v14: one extracted the embeddings
         * ([MIGRATION_13_14]), the other added `savedAt` and left `embedding` in `bookmarks`. A file
         * of the second kind is recognised by that column and gets the extraction here, carrying its
         * `savedAt` values across, instead of failing on a duplicate column at every open.
         */
        internal val MIGRATION_14_15 = object : Migration(14, 15) {
            override fun migrate(db: SupportSQLiteDatabase) {
                val columns = bookmarkColumns(db)
                val carriesSavedAt = "embedding" in columns && "savedAt" in columns
                if (carriesSavedAt) {
                    db.execSQL("CREATE TABLE saved_at_carry AS SELECT id, savedAt FROM bookmarks WHERE savedAt != 0")
                    MIGRATION_13_14.migrate(db)
                }
                db.execSQL("ALTER TABLE bookmarks ADD COLUMN savedAt INTEGER NOT NULL DEFAULT 0")
                if (carriesSavedAt) {
                    // Not a user edit: the update trigger must not restamp `updatedAt`.
                    db.execSQL("DROP TRIGGER IF EXISTS bookmarks_stamp_updated_at_update")
                    db.execSQL(
                        "UPDATE bookmarks SET savedAt = (SELECT c.savedAt FROM saved_at_carry c WHERE c.id = bookmarks.id) " +
                            "WHERE id IN (SELECT id FROM saved_at_carry)"
                    )
                    db.execSQL("DROP TABLE saved_at_carry")
                    installUpdatedAtTriggers(db)
                }
                db.execSQL("CREATE INDEX IF NOT EXISTS index_bookmarks_userId_savedAt ON bookmarks (userId, savedAt)")
            }
        }

        private fun bookmarkColumns(db: SupportSQLiteDatabase): Set<String> =
            db.query("PRAGMA table_info(bookmarks)").use { c ->
                val name = c.getColumnIndexOrThrow("name")
                buildSet { while (c.moveToNext()) add(c.getString(name)) }
            }

        /**
         * The production configuration of the database builder: every migration, the `updatedAt`
         * trigger callback, and the debug-only destructive fallback. [getDatabase] builds through
         * this, and a test exercising the real configuration over an in-memory database does too.
         */
        internal fun configure(builder: RoomDatabase.Builder<AppDatabase>): RoomDatabase.Builder<AppDatabase> =
            builder
                .addMigrations(
                    MIGRATION_6_7, MIGRATION_7_8, MIGRATION_8_9, MIGRATION_9_10,
                    MIGRATION_10_11, MIGRATION_11_12, MIGRATION_12_13, MIGRATION_13_14,
                    MIGRATION_14_15
                )
                .addCallback(updatedAtTriggers)
                .apply {
                    // Destructive fallback wipes the user's entire library on any schema
                    // mismatch. Keep it for fast iteration in debug builds only; a release
                    // build must crash (and be fixed with a real migration) rather than
                    // silently delete a user's bookmarks.
                    if (BuildConfig.DEBUG) fallbackToDestructiveMigration()
                }

        fun getDatabase(context: Context): AppDatabase {
            return INSTANCE ?: synchronized(this) {
                val instance = configure(
                    Room.databaseBuilder(context.applicationContext, AppDatabase::class.java, "curio_database")
                ).build()
                INSTANCE = instance
                instance
            }
        }
    }
}
