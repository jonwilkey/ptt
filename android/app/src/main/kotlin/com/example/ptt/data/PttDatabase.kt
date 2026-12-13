package com.example.ptt.data

import androidx.room.Database
import androidx.room.RoomDatabase
import androidx.room.TypeConverters
import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase

/**
 * Schema JSON is exported to `app/schemas/` (checked in); bump [VERSION] with a real migration and add it to
 * [addPttMigrations].
 */
@Database(
    entities = [ContactEntity::class, RosterEntity::class, OutboxEntity::class, ActivePageEntity::class],
    version = PttDatabase.VERSION,
    exportSchema = true
)
@TypeConverters(PageKindConverter::class)
abstract class PttDatabase : RoomDatabase() {
    abstract fun contactDao(): ContactDao
    abstract fun rosterDao(): RosterDao
    abstract fun outboxDao(): OutboxDao
    abstract fun activePageDao(): ActivePageDao

    companion object {
        const val VERSION = 2
        const val FILE_NAME = "ptt.db"

        /** 1 → 2: the active page keeps its kind (ADR 0022); a page held across the upgrade is a talk page. */
        val MIGRATION_1_2 = object : Migration(1, 2) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE `active_page` ADD COLUMN `kind` TEXT NOT NULL DEFAULT 'talk'")
            }
        }
    }
}

/** Adds every migration of [PttDatabase] to this builder. */
fun RoomDatabase.Builder<PttDatabase>.addPttMigrations(): RoomDatabase.Builder<PttDatabase> =
    addMigrations(PttDatabase.MIGRATION_1_2)
