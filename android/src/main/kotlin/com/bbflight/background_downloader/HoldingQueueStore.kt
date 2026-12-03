package com.bbflight.background_downloader

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

internal data class StoredHoldingQueueItem(
    val taskId: String,
    val priority: Int,
    val creationTime: Long,
    val host: String,
    val group: String,
    val taskJson: String,
    val notificationConfigJson: String?,
    val resumeDataJson: String?
)

internal data class HoldingQueueItemMeta(
    val taskId: String,
    val priority: Int,
    val creationTime: Long,
    val host: String,
    val group: String
)

internal interface HoldingQueueStore {
    /** Inserts or replaces [item], returning true if an existing row was replaced. */
    fun put(item: StoredHoldingQueueItem): Boolean
    fun contains(taskId: String): Boolean
    fun peekMetaOrdered(): List<HoldingQueueItemMeta>
    fun get(taskId: String): StoredHoldingQueueItem?
    fun getByGroup(group: String?): List<StoredHoldingQueueItem>
    fun delete(taskId: String): Boolean
    fun deleteAll(taskIds: Collection<String>): List<StoredHoldingQueueItem>
    fun deleteByGroup(group: String): List<StoredHoldingQueueItem>
    fun drainAll(): List<StoredHoldingQueueItem>
    fun count(): Int
    fun close()
}

internal class SqliteHoldingQueueStore(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION),
    HoldingQueueStore {

    private val dbLock = Any()

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        db.enableWriteAheadLogging()
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_NAME (
                $COL_TASK_ID TEXT PRIMARY KEY NOT NULL,
                $COL_PRIORITY INTEGER NOT NULL,
                $COL_CREATION_TIME INTEGER NOT NULL,
                $COL_HOST TEXT NOT NULL,
                $COL_GROUP TEXT NOT NULL,
                $COL_TASK_JSON TEXT NOT NULL,
                $COL_NOTIFICATION_CONFIG_JSON TEXT,
                $COL_RESUME_DATA_JSON TEXT
            )
            """.trimIndent()
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_hq_order ON $TABLE_NAME ($COL_PRIORITY ASC, $COL_CREATION_TIME ASC)"
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_hq_group ON $TABLE_NAME ($COL_GROUP)"
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit

    override fun put(item: StoredHoldingQueueItem): Boolean = synchronized(dbLock) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val existed = containsLocked(db, item.taskId)
            val values = ContentValues().apply {
                put(COL_TASK_ID, item.taskId)
                put(COL_PRIORITY, item.priority)
                put(COL_CREATION_TIME, item.creationTime)
                put(COL_HOST, item.host)
                put(COL_GROUP, item.group)
                put(COL_TASK_JSON, item.taskJson)
                if (item.notificationConfigJson != null) {
                    put(COL_NOTIFICATION_CONFIG_JSON, item.notificationConfigJson)
                } else {
                    putNull(COL_NOTIFICATION_CONFIG_JSON)
                }
                if (item.resumeDataJson != null) {
                    put(COL_RESUME_DATA_JSON, item.resumeDataJson)
                } else {
                    putNull(COL_RESUME_DATA_JSON)
                }
            }
            db.insertWithOnConflict(TABLE_NAME, null, values, SQLiteDatabase.CONFLICT_REPLACE)
            db.setTransactionSuccessful()
            existed
        } finally {
            db.endTransaction()
        }
    }

    override fun contains(taskId: String): Boolean = synchronized(dbLock) {
        containsLocked(readableDatabase, taskId)
    }

    override fun peekMetaOrdered(): List<HoldingQueueItemMeta> = synchronized(dbLock) {
        val list = ArrayList<HoldingQueueItemMeta>()
        readableDatabase.rawQuery(
            "SELECT $COL_TASK_ID, $COL_PRIORITY, $COL_CREATION_TIME, $COL_HOST, $COL_GROUP " +
                "FROM $TABLE_NAME ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC",
            null
        ).use { cursor ->
            while (cursor.moveToNext()) {
                list.add(
                    HoldingQueueItemMeta(
                        taskId = cursor.getString(0),
                        priority = cursor.getInt(1),
                        creationTime = cursor.getLong(2),
                        host = cursor.getString(3),
                        group = cursor.getString(4)
                    )
                )
            }
        }
        list
    }

    override fun get(taskId: String): StoredHoldingQueueItem? = synchronized(dbLock) {
        readableDatabase.rawQuery(
            "SELECT $FULL_COLUMNS FROM $TABLE_NAME WHERE $COL_TASK_ID = ? LIMIT 1",
            arrayOf(taskId)
        ).use { cursor ->
            if (cursor.moveToFirst()) readFullItem(cursor) else null
        }
    }

    override fun getByGroup(group: String?): List<StoredHoldingQueueItem> = synchronized(dbLock) {
        val sql = if (group == null) {
            "SELECT $FULL_COLUMNS FROM $TABLE_NAME ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC"
        } else {
            "SELECT $FULL_COLUMNS FROM $TABLE_NAME WHERE $COL_GROUP = ? ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC"
        }
        val args = if (group == null) null else arrayOf(group)
        val list = ArrayList<StoredHoldingQueueItem>()
        readableDatabase.rawQuery(sql, args).use { cursor ->
            while (cursor.moveToNext()) {
                list.add(readFullItem(cursor))
            }
        }
        list
    }

    override fun delete(taskId: String): Boolean = synchronized(dbLock) {
        writableDatabase.delete(TABLE_NAME, "$COL_TASK_ID = ?", arrayOf(taskId)) > 0
    }

    override fun deleteAll(taskIds: Collection<String>): List<StoredHoldingQueueItem> = synchronized(dbLock) {
        if (taskIds.isEmpty()) return@synchronized emptyList()
        val removed = ArrayList<StoredHoldingQueueItem>()
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (chunk in taskIds.distinct().chunked(500)) {
                val placeholders = chunk.joinToString(",") { "?" }
                val args = chunk.toTypedArray()
                db.rawQuery(
                    "SELECT $FULL_COLUMNS FROM $TABLE_NAME WHERE $COL_TASK_ID IN ($placeholders)",
                    args
                ).use { cursor ->
                    while (cursor.moveToNext()) {
                        removed.add(readFullItem(cursor))
                    }
                }
                db.delete(TABLE_NAME, "$COL_TASK_ID IN ($placeholders)", args)
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        removed
    }

    override fun deleteByGroup(group: String): List<StoredHoldingQueueItem> = synchronized(dbLock) {
        val removed = ArrayList<StoredHoldingQueueItem>()
        val db = writableDatabase
        db.beginTransaction()
        try {
            db.rawQuery(
                "SELECT $FULL_COLUMNS FROM $TABLE_NAME WHERE $COL_GROUP = ? ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC",
                arrayOf(group)
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    removed.add(readFullItem(cursor))
                }
            }
            db.delete(TABLE_NAME, "$COL_GROUP = ?", arrayOf(group))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        removed
    }

    override fun drainAll(): List<StoredHoldingQueueItem> = synchronized(dbLock) {
        val drained = ArrayList<StoredHoldingQueueItem>()
        val db = writableDatabase
        db.beginTransaction()
        try {
            db.rawQuery(
                "SELECT $FULL_COLUMNS FROM $TABLE_NAME ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC",
                null
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    drained.add(readFullItem(cursor))
                }
            }
            db.delete(TABLE_NAME, null, null)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        drained
    }

    override fun count(): Int = synchronized(dbLock) {
        readableDatabase.rawQuery("SELECT COUNT(*) FROM $TABLE_NAME", null).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }
    }

    override fun close() {
        synchronized(dbLock) {
            super.close()
        }
    }

    private fun containsLocked(db: SQLiteDatabase, taskId: String): Boolean =
        db.rawQuery("SELECT 1 FROM $TABLE_NAME WHERE $COL_TASK_ID = ? LIMIT 1", arrayOf(taskId)).use {
            it.moveToFirst()
        }

    private fun readFullItem(cursor: Cursor): StoredHoldingQueueItem = StoredHoldingQueueItem(
        taskId = cursor.getString(0),
        priority = cursor.getInt(1),
        creationTime = cursor.getLong(2),
        host = cursor.getString(3),
        group = cursor.getString(4),
        taskJson = cursor.getString(5),
        notificationConfigJson = if (cursor.isNull(6)) null else cursor.getString(6),
        resumeDataJson = if (cursor.isNull(7)) null else cursor.getString(7)
    )

    companion object {
        private const val DB_NAME = "com.bbflight.background_downloader.holding_queue.db"
        private const val DB_VERSION = 1
        private const val TABLE_NAME = "holding_queue"
        private const val COL_TASK_ID = "task_id"
        private const val COL_PRIORITY = "priority"
        private const val COL_CREATION_TIME = "creation_time"
        private const val COL_HOST = "host"
        private const val COL_GROUP = "task_group"
        private const val COL_TASK_JSON = "task_json"
        private const val COL_NOTIFICATION_CONFIG_JSON = "notification_config_json"
        private const val COL_RESUME_DATA_JSON = "resume_data_json"
        private const val FULL_COLUMNS =
            "$COL_TASK_ID, $COL_PRIORITY, $COL_CREATION_TIME, $COL_HOST, $COL_GROUP, " +
                "$COL_TASK_JSON, $COL_NOTIFICATION_CONFIG_JSON, $COL_RESUME_DATA_JSON"
    }
}
