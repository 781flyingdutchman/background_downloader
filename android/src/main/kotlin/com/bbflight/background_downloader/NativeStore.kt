package com.bbflight.background_downloader

import android.content.ContentValues
import android.content.Context
import android.content.SharedPreferences
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.util.Log
import androidx.preference.PreferenceManager
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.jsonObject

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

internal object NativeStoreNamespaces {
    const val META = "_meta"
    const val TASKS = "tasks"
    const val RETRY_STATE = "retry_state"
    const val STATUS_UPDATES = "status_updates"
    const val PROGRESS_UPDATES = "progress_updates"
    const val RESUME_DATA = "resume_data"
    const val PAUSED_TASKS = "paused_tasks"
    const val NOTIFICATION_TAPS = "notification_taps"
    const val LOGICAL_TASKS = "logical_tasks"
    const val RETRY_TASKS = "retry_tasks"
    const val SCHEDULED_TASKS = "scheduled_tasks"
    const val DEPENDENT_TASKS = "dependent_tasks"
    const val RECENT_COMPLETIONS = "recent_completions"
}

internal interface KeyValueStore {
    fun put(namespace: String, key: String, payload: String)
    fun get(namespace: String, key: String): String?
    fun contains(namespace: String, key: String): Boolean
    fun getAll(namespace: String): Map<String, String>
    fun keys(namespace: String): Set<String>
    fun count(namespace: String): Int
    fun delete(namespace: String, key: String): Boolean
    fun clear(namespace: String)
    fun popAll(namespace: String): Map<String, String>
    fun pop(namespace: String, key: String): String? = inTransaction {
        val value = get(namespace, key)
        if (value != null) {
            delete(namespace, key)
        }
        value
    }
    fun putAndDelete(
        putNamespace: String,
        putKey: String,
        putPayload: String,
        deleteNamespace: String,
        deleteKey: String
    )

    fun <T> inTransaction(block: () -> T): T = block()
}

internal fun KeyValueStore.putTask(task: Task) {
    put(NativeStoreNamespaces.TASKS, task.taskId, bdJson.encodeToString(task))
}

internal fun KeyValueStore.getTask(taskId: String): Task? {
    val raw = get(NativeStoreNamespaces.TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<Task>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable task $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.hasTask(taskId: String): Boolean =
    contains(NativeStoreNamespaces.TASKS, taskId)

internal fun KeyValueStore.getAllTasks(): MutableMap<String, Task> {
    val result = LinkedHashMap<String, Task>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.TASKS)) {
        runCatching { bdJson.decodeFromString<Task>(raw) }
            .onSuccess { result[taskId] = it }
            .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable task $taskId: $it") }
    }
    return result
}

internal fun KeyValueStore.deleteTask(taskId: String) {
    delete(NativeStoreNamespaces.TASKS, taskId)
}

internal fun KeyValueStore.clearTasks() {
    clear(NativeStoreNamespaces.TASKS)
}

internal fun KeyValueStore.putResumeData(resumeData: ResumeData) {
    put(
        NativeStoreNamespaces.RESUME_DATA,
        resumeData.task.taskId,
        bdJson.encodeToString(resumeData)
    )
}

internal fun KeyValueStore.getResumeData(taskId: String): ResumeData? {
    val raw = get(NativeStoreNamespaces.RESUME_DATA, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<ResumeData>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable resume data for $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.hasResumeData(taskId: String): Boolean =
    getResumeData(taskId) != null

internal fun KeyValueStore.popResumeData(taskId: String): ResumeData? {
    val raw = pop(NativeStoreNamespaces.RESUME_DATA, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<ResumeData>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable resume data for $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.deleteResumeData(taskId: String): Boolean =
    delete(NativeStoreNamespaces.RESUME_DATA, taskId)

internal fun KeyValueStore.deleteResumeDataForGroup(group: String): List<ResumeData> {
    val deleted = mutableListOf<ResumeData>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.RESUME_DATA)) {
        val resumeData = runCatching { bdJson.decodeFromString<ResumeData>(raw) }
            .onFailure {
                Log.w(BDPlugin.TAG, "Skipping undecodable resume data for $taskId: $it")
            }
            .getOrNull()
        if (resumeData?.task?.group == group) {
            delete(NativeStoreNamespaces.RESUME_DATA, taskId)
            deleted.add(resumeData)
        }
    }
    return deleted
}

internal fun KeyValueStore.clearResumeData() {
    clear(NativeStoreNamespaces.RESUME_DATA)
}

internal fun KeyValueStore.putPausedTask(task: Task) {
    put(NativeStoreNamespaces.PAUSED_TASKS, task.taskId, bdJson.encodeToString(task))
}

internal fun KeyValueStore.getPausedTask(taskId: String): Task? {
    val raw = get(NativeStoreNamespaces.PAUSED_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<Task>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable paused task $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.getAllPausedTasks(group: String? = null): List<Task> {
    val result = mutableListOf<Task>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.PAUSED_TASKS)) {
        val task = runCatching { bdJson.decodeFromString<Task>(raw) }
            .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable paused task $taskId: $it") }
            .getOrNull()
        if (task != null && (group == null || task.group == group)) {
            result.add(task)
        }
    }
    return result
}

internal fun KeyValueStore.deletePausedTask(taskId: String): Boolean =
    delete(NativeStoreNamespaces.PAUSED_TASKS, taskId)

internal fun KeyValueStore.deletePausedTasksForGroup(group: String): List<Task> {
    val deleted = mutableListOf<Task>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.PAUSED_TASKS)) {
        val task = runCatching { bdJson.decodeFromString<Task>(raw) }
            .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable paused task $taskId: $it") }
            .getOrNull()
        if (task?.group == group) {
            delete(NativeStoreNamespaces.PAUSED_TASKS, taskId)
            deleted.add(task)
        }
    }
    return deleted
}

internal object NativeStore {
    internal const val LEGACY_TAP_PREFS_NAME = "com.bbflight.background_downloader.notification_taps"
    private const val MIGRATION_FLAG_KEY = "migrated_legacy_prefs_v1"

    @Volatile
    private var instance: SqliteNativeStore? = null

    fun getInstance(context: Context): SqliteNativeStore {
        return instance ?: synchronized(this) {
            instance ?: SqliteNativeStore(context.applicationContext).also { store ->
                migrateLegacyPrefsIfNeeded(context.applicationContext, store)
                instance = store
            }
        }
    }

    internal fun migrateLegacyPrefsIfNeeded(
        context: Context,
        store: KeyValueStore,
        defaultPrefs: SharedPreferences = PreferenceManager.getDefaultSharedPreferences(context),
        tapPrefs: SharedPreferences =
            context.getSharedPreferences(LEGACY_TAP_PREFS_NAME, Context.MODE_PRIVATE)
    ) {
        if (store.get(NativeStoreNamespaces.META, MIGRATION_FLAG_KEY) == "1") {
            return
        }
        val migrated = store.inTransaction {
            if (store.get(NativeStoreNamespaces.META, MIGRATION_FLAG_KEY) == "1") {
                return@inTransaction false
            }
            // Migrate keyTasksMap entry-by-entry so one corrupt task JSON doesn't drop others
            val rawTasksMap = defaultPrefs.getString(BDPlugin.keyTasksMap, null)
            if (!rawTasksMap.isNullOrEmpty() && rawTasksMap != "{}") {
                runCatching {
                    val obj = bdJson.parseToJsonElement(rawTasksMap).jsonObject
                    for ((taskId, element) in obj) {
                        if (!store.contains(NativeStoreNamespaces.TASKS, taskId)) {
                            store.put(NativeStoreNamespaces.TASKS, taskId, element.toString())
                        }
                    }
                }.onFailure {
                    Log.w(BDPlugin.TAG, "Failed parsing legacy taskMap during migration: $it")
                }
            }

            migrateLegacyStringMap(defaultPrefs, BDPlugin.keyStatusUpdateMap, NativeStoreNamespaces.STATUS_UPDATES, store)
            migrateLegacyStringMap(defaultPrefs, BDPlugin.keyProgressUpdateMap, NativeStoreNamespaces.PROGRESS_UPDATES, store)
            migrateLegacyStringMap(defaultPrefs, BDPlugin.keyResumeDataMap, NativeStoreNamespaces.RESUME_DATA, store)

            runCatching {
                for ((key, value) in tapPrefs.all) {
                    if (value is String && !store.contains(NativeStoreNamespaces.NOTIFICATION_TAPS, key)) {
                        store.put(NativeStoreNamespaces.NOTIFICATION_TAPS, key, value)
                    }
                }
            }.onFailure {
                Log.w(BDPlugin.TAG, "Failed migrating legacy notification tap store: $it")
            }

            store.put(NativeStoreNamespaces.META, MIGRATION_FLAG_KEY, "1")
            true
        }
        if (migrated) {
            defaultPrefs.edit().apply {
                remove(BDPlugin.keyTasksMap)
                remove(BDPlugin.keyStatusUpdateMap)
                remove(BDPlugin.keyProgressUpdateMap)
                remove(BDPlugin.keyResumeDataMap)
                commit()
            }
            tapPrefs.edit().clear().commit()
        }
    }

    private fun migrateLegacyStringMap(
        prefs: SharedPreferences,
        prefsKey: String,
        namespace: String,
        store: KeyValueStore
    ) {
        val raw = prefs.getString(prefsKey, null)
        if (raw.isNullOrEmpty() || raw == "{}") return
        runCatching {
            val map = bdJson.decodeFromString<Map<String, String>>(raw)
            for ((k, v) in map) {
                if (!store.contains(namespace, k)) {
                    store.put(namespace, k, v)
                }
            }
        }.onFailure {
            Log.w(BDPlugin.TAG, "Failed migrating legacy $prefsKey: $it")
        }
    }
}

internal class SqliteNativeStore(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION),
    HoldingQueueStore,
    KeyValueStore {

    private val dbLock = Any()
    internal val writeLock: Any
        get() = dbLock

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        db.enableWriteAheadLogging()
    }

    override fun onOpen(db: SQLiteDatabase) {
        super.onOpen(db)
        db.rawQuery("PRAGMA synchronous=NORMAL", null).close()
        db.rawQuery("PRAGMA busy_timeout=5000", null).close()
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $KV_TABLE_NAME (
                $COL_KV_NAMESPACE TEXT NOT NULL,
                $COL_KV_KEY TEXT NOT NULL,
                $COL_KV_PAYLOAD TEXT NOT NULL,
                $COL_KV_UPDATED_AT INTEGER NOT NULL,
                PRIMARY KEY ($COL_KV_NAMESPACE, $COL_KV_KEY)
            )
            """.trimIndent()
        )
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $HQ_TABLE_NAME (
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
            "CREATE INDEX IF NOT EXISTS idx_hq_order ON $HQ_TABLE_NAME ($COL_PRIORITY ASC, $COL_CREATION_TIME ASC, $COL_TASK_ID ASC)"
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_hq_group ON $HQ_TABLE_NAME ($COL_GROUP)"
        )
        createV2Tables(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            createV2Tables(db)
        }
    }

    private fun createV2Tables(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS tasks (
                task_id                  TEXT PRIMARY KEY NOT NULL,
                task_group               TEXT NOT NULL,
                host                     TEXT NOT NULL,
                task_type                TEXT NOT NULL,
                parent_task_id           TEXT,
                priority                 INTEGER NOT NULL,
                creation_time            INTEGER NOT NULL,
                state                    TEXT NOT NULL,
                generation               INTEGER NOT NULL DEFAULT 1,
                task_json                TEXT NOT NULL,
                notification_config_json TEXT,
                resume_data_json         TEXT,
                can_resume               INTEGER,
                next_run_at_ms           INTEGER,
                retry_high_water_bytes   INTEGER NOT NULL DEFAULT 0,
                retry_total_used         INTEGER NOT NULL DEFAULT 0,
                dep_requires_status      INTEGER,
                dep_matched_any          INTEGER NOT NULL DEFAULT 0,
                composite_state_json     TEXT,
                platform_ref             TEXT,
                temp_file_path           TEXT,
                created_at_ms            INTEGER NOT NULL,
                updated_at_ms            INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_tasks_state_order ON tasks (state, priority ASC, creation_time ASC, task_id ASC)"
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_tasks_group ON tasks (task_group)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_tasks_parent ON tasks (parent_task_id)")

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS task_dependencies (
                task_id        TEXT NOT NULL,
                depends_on_id  TEXT NOT NULL,
                PRIMARY KEY (task_id, depends_on_id)
            )
            """.trimIndent()
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_task_deps_depends_on ON task_dependencies (depends_on_id)"
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS recent_completions (
                task_id        TEXT PRIMARY KEY NOT NULL,
                status_ordinal INTEGER NOT NULL,
                finished_at_ms INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_recent_completions_time ON recent_completions (finished_at_ms)"
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS undelivered_events (
                event_type     TEXT NOT NULL,
                task_id        TEXT NOT NULL,
                payload        TEXT NOT NULL,
                updated_at_ms  INTEGER NOT NULL,
                PRIMARY KEY (event_type, task_id)
            )
            """.trimIndent()
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS notification_taps (
                notification_id          INTEGER PRIMARY KEY NOT NULL,
                token                    TEXT NOT NULL,
                task_json                TEXT NOT NULL,
                notification_config_json TEXT,
                notification_type        INTEGER NOT NULL,
                updated_at_ms            INTEGER NOT NULL
            )
            """.trimIndent()
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS settings (
                key            TEXT PRIMARY KEY NOT NULL,
                value          TEXT NOT NULL,
                updated_at_ms  INTEGER NOT NULL
            )
            """.trimIndent()
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS task_records (
                task_id            TEXT PRIMARY KEY NOT NULL,
                task_group         TEXT NOT NULL,
                status_ordinal     INTEGER NOT NULL,
                progress           REAL NOT NULL,
                expected_file_size INTEGER NOT NULL,
                creation_time      INTEGER NOT NULL,
                record_json        TEXT NOT NULL,
                updated_at_ms      INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_task_records_group ON task_records (task_group)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_task_records_status ON task_records (status_ordinal)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_task_records_creation ON task_records (creation_time DESC)")
    }

    // MARK: - KeyValueStore

    override fun <T> inTransaction(block: () -> T): T = synchronized(dbLock) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val result = block()
            db.setTransactionSuccessful()
            result
        } finally {
            db.endTransaction()
        }
    }

    override fun put(namespace: String, key: String, payload: String): Unit = synchronized(dbLock) {
        val values = ContentValues().apply {
            put(COL_KV_NAMESPACE, namespace)
            put(COL_KV_KEY, key)
            put(COL_KV_PAYLOAD, payload)
            put(COL_KV_UPDATED_AT, System.currentTimeMillis())
        }
        writableDatabase.insertWithOnConflict(KV_TABLE_NAME, null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    override fun get(namespace: String, key: String): String? = synchronized(dbLock) {
        readableDatabase.rawQuery(
            "SELECT $COL_KV_PAYLOAD FROM $KV_TABLE_NAME WHERE $COL_KV_NAMESPACE = ? AND $COL_KV_KEY = ? LIMIT 1",
            arrayOf(namespace, key)
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }
    }

    override fun contains(namespace: String, key: String): Boolean = synchronized(dbLock) {
        readableDatabase.rawQuery(
            "SELECT 1 FROM $KV_TABLE_NAME WHERE $COL_KV_NAMESPACE = ? AND $COL_KV_KEY = ? LIMIT 1",
            arrayOf(namespace, key)
        ).use { cursor ->
            cursor.moveToFirst()
        }
    }

    override fun getAll(namespace: String): Map<String, String> = synchronized(dbLock) {
        getAllLocked(readableDatabase, namespace)
    }

    override fun keys(namespace: String): Set<String> = synchronized(dbLock) {
        val result = LinkedHashSet<String>()
        readableDatabase.rawQuery(
            "SELECT $COL_KV_KEY FROM $KV_TABLE_NAME WHERE $COL_KV_NAMESPACE = ?",
            arrayOf(namespace)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(cursor.getString(0))
            }
        }
        result
    }

    override fun count(namespace: String): Int = synchronized(dbLock) {
        readableDatabase.rawQuery(
            "SELECT COUNT(*) FROM $KV_TABLE_NAME WHERE $COL_KV_NAMESPACE = ?",
            arrayOf(namespace)
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }
    }

    override fun delete(namespace: String, key: String): Boolean = synchronized(dbLock) {
        writableDatabase.delete(
            KV_TABLE_NAME,
            "$COL_KV_NAMESPACE = ? AND $COL_KV_KEY = ?",
            arrayOf(namespace, key)
        ) > 0
    }

    override fun clear(namespace: String): Unit = synchronized(dbLock) {
        writableDatabase.delete(KV_TABLE_NAME, "$COL_KV_NAMESPACE = ?", arrayOf(namespace))
    }

    override fun pop(namespace: String, key: String): String? = synchronized(dbLock) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val payload = db.rawQuery(
                "SELECT $COL_KV_PAYLOAD FROM $KV_TABLE_NAME WHERE $COL_KV_NAMESPACE = ? AND $COL_KV_KEY = ? LIMIT 1",
                arrayOf(namespace, key)
            ).use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
            if (payload != null) {
                db.delete(
                    KV_TABLE_NAME,
                    "$COL_KV_NAMESPACE = ? AND $COL_KV_KEY = ?",
                    arrayOf(namespace, key)
                )
            }
            db.setTransactionSuccessful()
            payload
        } finally {
            db.endTransaction()
        }
    }

    override fun popAll(namespace: String): Map<String, String> = synchronized(dbLock) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val popped = getAllLocked(db, namespace)
            if (popped.isNotEmpty()) {
                db.delete(KV_TABLE_NAME, "$COL_KV_NAMESPACE = ?", arrayOf(namespace))
            }
            db.setTransactionSuccessful()
            popped
        } finally {
            db.endTransaction()
        }
    }

    override fun putAndDelete(
        putNamespace: String,
        putKey: String,
        putPayload: String,
        deleteNamespace: String,
        deleteKey: String
    ): Unit = synchronized(dbLock) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val values = ContentValues().apply {
                put(COL_KV_NAMESPACE, putNamespace)
                put(COL_KV_KEY, putKey)
                put(COL_KV_PAYLOAD, putPayload)
                put(COL_KV_UPDATED_AT, System.currentTimeMillis())
            }
            db.insertWithOnConflict(KV_TABLE_NAME, null, values, SQLiteDatabase.CONFLICT_REPLACE)
            db.delete(
                KV_TABLE_NAME,
                "$COL_KV_NAMESPACE = ? AND $COL_KV_KEY = ?",
                arrayOf(deleteNamespace, deleteKey)
            )
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    private fun getAllLocked(db: SQLiteDatabase, namespace: String): Map<String, String> {
        val map = LinkedHashMap<String, String>()
        db.rawQuery(
            "SELECT $COL_KV_KEY, $COL_KV_PAYLOAD FROM $KV_TABLE_NAME WHERE $COL_KV_NAMESPACE = ?",
            arrayOf(namespace)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                map[cursor.getString(0)] = cursor.getString(1)
            }
        }
        return map
    }

    // MARK: - HoldingQueueStore

    override fun put(item: StoredHoldingQueueItem): Boolean = synchronized(dbLock) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val existed = containsHqLocked(db, item.taskId)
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
            db.insertWithOnConflict(HQ_TABLE_NAME, null, values, SQLiteDatabase.CONFLICT_REPLACE)
            db.setTransactionSuccessful()
            existed
        } finally {
            db.endTransaction()
        }
    }

    override fun contains(taskId: String): Boolean = synchronized(dbLock) {
        containsHqLocked(readableDatabase, taskId)
    }

    override fun peekMetaOrdered(): List<HoldingQueueItemMeta> = synchronized(dbLock) {
        val list = ArrayList<HoldingQueueItemMeta>()
        readableDatabase.rawQuery(
            "SELECT $COL_TASK_ID, $COL_PRIORITY, $COL_CREATION_TIME, $COL_HOST, $COL_GROUP " +
                "FROM $HQ_TABLE_NAME ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC, $COL_TASK_ID ASC",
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
            "SELECT $HQ_FULL_COLUMNS FROM $HQ_TABLE_NAME WHERE $COL_TASK_ID = ? LIMIT 1",
            arrayOf(taskId)
        ).use { cursor ->
            if (cursor.moveToFirst()) readFullItem(cursor) else null
        }
    }

    override fun getByGroup(group: String?): List<StoredHoldingQueueItem> = synchronized(dbLock) {
        val sql = if (group == null) {
            "SELECT $HQ_FULL_COLUMNS FROM $HQ_TABLE_NAME ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC, $COL_TASK_ID ASC"
        } else {
            "SELECT $HQ_FULL_COLUMNS FROM $HQ_TABLE_NAME WHERE $COL_GROUP = ? ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC, $COL_TASK_ID ASC"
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
        writableDatabase.delete(HQ_TABLE_NAME, "$COL_TASK_ID = ?", arrayOf(taskId)) > 0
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
                    "SELECT $HQ_FULL_COLUMNS FROM $HQ_TABLE_NAME WHERE $COL_TASK_ID IN ($placeholders)",
                    args
                ).use { cursor ->
                    while (cursor.moveToNext()) {
                        removed.add(readFullItem(cursor))
                    }
                }
                db.delete(HQ_TABLE_NAME, "$COL_TASK_ID IN ($placeholders)", args)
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
                "SELECT $HQ_FULL_COLUMNS FROM $HQ_TABLE_NAME WHERE $COL_GROUP = ? ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC, $COL_TASK_ID ASC",
                arrayOf(group)
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    removed.add(readFullItem(cursor))
                }
            }
            db.delete(HQ_TABLE_NAME, "$COL_GROUP = ?", arrayOf(group))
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
                "SELECT $HQ_FULL_COLUMNS FROM $HQ_TABLE_NAME ORDER BY $COL_PRIORITY ASC, $COL_CREATION_TIME ASC, $COL_TASK_ID ASC",
                null
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    drained.add(readFullItem(cursor))
                }
            }
            db.delete(HQ_TABLE_NAME, null, null)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        drained
    }

    override fun count(): Int = synchronized(dbLock) {
        readableDatabase.rawQuery("SELECT COUNT(*) FROM $HQ_TABLE_NAME", null).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }
    }

    /**
     * Intentionally a no-op because this database instance is shared across all plugin stores
     * (`BDPlugin`, `TaskRunner`, `HoldingQueue`, `LogicalTaskManager`, `NotificationTapStore`).
     */
    override fun close() = Unit

    private fun containsHqLocked(db: SQLiteDatabase, taskId: String): Boolean =
        db.rawQuery("SELECT 1 FROM $HQ_TABLE_NAME WHERE $COL_TASK_ID = ? LIMIT 1", arrayOf(taskId)).use {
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
        private const val DB_NAME = "com.bbflight.background_downloader.db"
        private const val DB_VERSION = 2

        private const val KV_TABLE_NAME = "kv_store"
        private const val COL_KV_NAMESPACE = "namespace"
        private const val COL_KV_KEY = "item_key"
        private const val COL_KV_PAYLOAD = "payload"
        private const val COL_KV_UPDATED_AT = "updated_at_ms"

        private const val HQ_TABLE_NAME = "holding_queue"
        private const val COL_TASK_ID = "task_id"
        private const val COL_PRIORITY = "priority"
        private const val COL_CREATION_TIME = "creation_time"
        private const val COL_HOST = "host"
        private const val COL_GROUP = "task_group"
        private const val COL_TASK_JSON = "task_json"
        private const val COL_NOTIFICATION_CONFIG_JSON = "notification_config_json"
        private const val COL_RESUME_DATA_JSON = "resume_data_json"
        private const val HQ_FULL_COLUMNS =
            "$COL_TASK_ID, $COL_PRIORITY, $COL_CREATION_TIME, $COL_HOST, $COL_GROUP, " +
                "$COL_TASK_JSON, $COL_NOTIFICATION_CONFIG_JSON, $COL_RESUME_DATA_JSON"
    }
}
