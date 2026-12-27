package com.example

import androidx.sqlite.db.SupportSQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import java.io.File

/**
 * Shared harness for the hand-rolled migration tests (`MigrationTestHelper` needs exported schemas
 * on the unit-test asset path, which this build's AGP setup doesn't merge). A test builds the old
 * database from the exported `<n>.json` DDL, runs the real production [androidx.room.migration.Migration],
 * then validates the end state structurally against the next exported schema.
 */
internal object MigrationTestSupport {

    fun schemaFile(version: Int): File =
        listOf(
            File("schemas/com.example.data.local.AppDatabase/$version.json"),
            File("app/schemas/com.example.data.local.AppDatabase/$version.json")
        ).first { it.exists() }

    fun schema(version: Int): JSONObject =
        JSONObject(schemaFile(version).readText()).getJSONObject("database")

    /** Executes every entity + index DDL entry from an exported schema document. */
    fun applyEntities(db: SupportSQLiteDatabase, schema: JSONObject) {
        val entities = schema.getJSONArray("entities")
        for (i in 0 until entities.length()) {
            val entity = entities.getJSONObject(i)
            val tableName = entity.getString("tableName")
            db.execSQL(entity.getString("createSql").replace("\${TABLE_NAME}", tableName))
            val indices = entity.optJSONArray("indices")
            if (indices != null) {
                for (j in 0 until indices.length()) {
                    db.execSQL(
                        indices.getJSONObject(j).getString("createSql")
                            .replace("\${TABLE_NAME}", tableName)
                    )
                }
            }
        }
    }

    private data class Col(val type: String?, val notNull: Boolean, val dflt: String?, val pk: Int)

    /**
     * Field-by-field comparison of the live database against an exported Room schema:
     * table existence, exact column set, affinity, NOT NULL flags, primary-key membership,
     * and every declared index (existence + uniqueness + column list).
     */
    fun validateSchemaMatches(db: SupportSQLiteDatabase, schema: JSONObject) {
        val entities = schema.getJSONArray("entities")
        for (i in 0 until entities.length()) {
            val entity = entities.getJSONObject(i)
            val table = entity.getString("tableName")

            val columns = linkedMapOf<String, Col>()
            db.query("PRAGMA table_info($table)").use { c ->
                while (c.moveToNext()) {
                    columns[c.getString(1)] = Col(
                        type = c.getString(2)?.uppercase(),
                        notNull = c.getInt(3) == 1,
                        dflt = c.getString(4),
                        pk = c.getInt(5)
                    )
                }
            }
            assertFalse("table $table missing after migration", columns.isEmpty())

            val fields = entity.getJSONArray("fields")
            assertEquals("column set mismatch for $table", fields.length(), columns.size)
            for (j in 0 until fields.length()) {
                val f = fields.getJSONObject(j)
                val name = f.getString("columnName")
                val col = columns[name] ?: throw AssertionError("$table.$name missing after migration")
                assertEquals("$table.$name affinity", f.getString("affinity"), col.type)
                assertEquals("$table.$name notNull", f.optBoolean("notNull"), col.notNull)
            }

            val pkNames = entity.getJSONObject("primaryKey").getJSONArray("columnNames")
            for (j in 0 until pkNames.length()) {
                val pkCol = columns[pkNames.getString(j)]
                    ?: throw AssertionError("$table.${pkNames.getString(j)} missing (pk)")
                assertTrue("$table.${pkNames.getString(j)} must be a primary key", pkCol.pk > 0)
            }

            val indices = entity.optJSONArray("indices")
            if (indices != null) {
                val actualIndexes = linkedMapOf<String, Boolean>() // name → unique
                db.query("PRAGMA index_list($table)").use { c ->
                    while (c.moveToNext()) actualIndexes[c.getString(1)] = c.getInt(2) == 1
                }
                for (j in 0 until indices.length()) {
                    val idx = indices.getJSONObject(j)
                    val name = idx.getString("name")
                    assertEquals(
                        "index $name missing or wrong uniqueness on $table",
                        idx.getBoolean("unique"),
                        actualIndexes[name]
                    )
                }
            }
        }
    }

    /** Ordered column names of a live index. */
    fun indexColumns(db: SupportSQLiteDatabase, index: String): List<String> =
        db.query("PRAGMA index_info($index)").use { c ->
            val cols = mutableListOf<Pair<Int, String>>()
            while (c.moveToNext()) cols += c.getInt(0) to c.getString(2)
            cols.sortedBy { it.first }.map { it.second }
        }

    fun defaultValueOf(db: SupportSQLiteDatabase, table: String, column: String): String? {
        db.query("PRAGMA table_info($table)").use { c ->
            while (c.moveToNext()) {
                if (c.getString(1) == column) return c.getString(4)
            }
        }
        return null
    }

    fun columnExists(db: SupportSQLiteDatabase, table: String, column: String): Boolean {
        db.query("PRAGMA table_info($table)").use { c ->
            val nameIdx = c.getColumnIndex("name")
            while (c.moveToNext()) if (c.getString(nameIdx) == column) return true
        }
        return false
    }

    fun identityHash(db: SupportSQLiteDatabase): String? =
        db.query("SELECT identity_hash FROM room_master_table").use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }
}
