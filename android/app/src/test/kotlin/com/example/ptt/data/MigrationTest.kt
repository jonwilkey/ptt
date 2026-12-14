package com.example.ptt.data

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.ptt.crypto.PageKind
import java.io.File
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * Room migrations, from a database built with the checked-in schema JSON of the old version. Opening it with Room
 * runs the migration and then checks the result against the current entities, so a migration that leaves a column
 * (or its default) different from what Room expects fails here.
 */
@RunWith(RobolectricTestRunner::class)
class MigrationTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val name = "migration-test.db"
    private val pageId = "5f0c2a9e-3b1d-4c7a-9e21-6d8b0f4a7c13"

    @Before
    fun setUp() {
        context.deleteDatabase(name)
    }

    @After
    fun tearDown() {
        context.deleteDatabase(name)
    }

    /** Creates [name] at [version] from `app/schemas/` (the tests run in the app module's directory). */
    private fun createFromSchema(version: Int, fill: (SQLiteDatabase) -> Unit) {
        val schema = File("schemas/${PttDatabase::class.java.name}/$version.json")
        val db = JSONObject(schema.readText()).getJSONObject("database")
        val file = context.getDatabasePath(name).apply { parentFile?.mkdirs() }
        val sql = SQLiteDatabase.openOrCreateDatabase(file, null)
        try {
            val entities = db.getJSONArray("entities")
            for (i in 0 until entities.length()) {
                val entity = entities.getJSONObject(i)
                val table = entity.getString("tableName")
                sql.execSQL(entity.getString("createSql").replace("\${TABLE_NAME}", table))
                val indices = entity.optJSONArray("indices") ?: continue
                for (j in 0 until indices.length()) {
                    sql.execSQL(indices.getJSONObject(j).getString("createSql").replace("\${TABLE_NAME}", table))
                }
            }
            val setup = db.getJSONArray("setupQueries")
            for (i in 0 until setup.length()) sql.execSQL(setup.getString(i))
            fill(sql)
            sql.version = version
        } finally {
            sql.close()
        }
    }

    private fun open(): PttDatabase = Room.databaseBuilder(context, PttDatabase::class.java, name)
        .addPttMigrations()
        .allowMainThreadQueries()
        .build()

    private fun PttDatabase.kindColumn(): String =
        openHelper.readableDatabase.query("SELECT kind FROM active_page").use { c ->
            assertTrue(c.moveToFirst())
            c.getString(0)
        }

    @Test
    fun version1ActivePageBecomesATalkPage() = runBlocking {
        createFromSchema(1) { sql ->
            sql.execSQL(
                "INSERT INTO active_page (page_id, role, session_id, peer_user_id, level, state, created_at, " +
                    "updated_at) VALUES (?, 'RECEIVER', 'session', 'peer', 'urgent', 'ringing', 10, 20)",
                arrayOf(pageId)
            )
        }
        val db = open()
        try {
            val row = db.activePageDao().get()!!
            val expected = ActivePageEntity(pageId, PageRole.RECEIVER, "session", "peer", "urgent", "ringing", 10, 20)
            assertEquals(expected, row)
            assertEquals(PageKind.TALK, row.kind)
            assertEquals("talk", db.kindColumn())
            // A new row stores its kind as the wire string.
            db.activePageDao().replace(row.copy(kind = PageKind.CALL))
            assertEquals(PageKind.CALL, db.activePageDao().get()?.kind)
            assertEquals("call", db.kindColumn())
        } finally {
            db.close()
        }
    }

    @Test
    fun opensVersion1OnlyWithTheMigration() {
        createFromSchema(1) { }
        val db = Room.databaseBuilder(context, PttDatabase::class.java, name).allowMainThreadQueries().build()
        try {
            db.openHelper.writableDatabase
            fail("opened a version 1 database without a migration")
        } catch (_: IllegalStateException) {
            // Room refuses: there is no destructive fallback, so a missing migration is never silent data loss.
        } finally {
            db.close()
        }
    }
}
