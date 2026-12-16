package com.bbflight.background_downloader

import android.content.Context
import android.content.SharedPreferences
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.util.Log
import androidx.preference.PreferenceManager
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

internal object NativeStore {
    internal const val LEGACY_TAP_PREFS_NAME = "com.bbflight.background_downloader.notification_taps"
    internal const val UPGRADE_FAILURE_DESCRIPTION = "Task failed due to storage upgrade"

    private val legacyKvNamespaces = arrayOf(
        "tasks",
        "paused_tasks",
        "retry_tasks",
        "scheduled_tasks",
        "dependent_tasks",
        "logical_tasks"
    )
    private val wrappedKvNamespaces = setOf(
        "retry_tasks",
        "scheduled_tasks",
        "dependent_tasks",
        "logical_tasks"
    )
    private val finalLogicalStatuses = setOf(
        "complete",
        "failed",
        "canceled",
        "notFound"
    )

    @Volatile
    private var instance: SqliteNativeStore? = null

    fun getInstance(context: Context): SqliteNativeStore {
        return instance ?: synchronized(this) {
            instance ?: SqliteNativeStore(context.applicationContext).also { instance = it }
        }
    }

    /**
     * One-time idempotent fail-and-drop cleanup for legacy SharedPreferences and v1 `kv_store` /
     * `holding_queue` SQLite tables.
     *
     * Any unfinished top-level legacy tasks are recorded as failed in `undelivered_events`, legacy
     * SQLite tables are dropped, and legacy SharedPreferences keys are removed only after the
     * database transaction commits.
     */
    internal fun cleanupLegacyV1StorageIfNeeded(
        context: Context,
        nativeStore: SqliteNativeStore?,
        taskStore: TaskStore,
        nowMs: Long = System.currentTimeMillis(),
        defaultPrefs: SharedPreferences = PreferenceManager.getDefaultSharedPreferences(context.applicationContext),
        tapPrefs: SharedPreferences =
            context.applicationContext.getSharedPreferences(LEGACY_TAP_PREFS_NAME, Context.MODE_PRIVATE)
    ): Boolean {
        if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2) == "1") {
            return false
        }

        val legacyTasks = LinkedHashMap<String, Task>()
        collectTasksFromLegacyPrefs(defaultPrefs, legacyTasks)

        val migrated = taskStore.inTransaction {
            if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2) == "1") {
                return@inTransaction false
            }

            nativeStore?.writableDatabase?.let { db ->
                if (tableExists(db, "kv_store")) {
                    collectTasksFromLegacyKvTable(db, legacyTasks)
                    db.execSQL("DROP TABLE IF EXISTS kv_store")
                }
                if (tableExists(db, "holding_queue")) {
                    collectTasksFromLegacyHoldingQueue(db, legacyTasks)
                    db.execSQL("DROP INDEX IF EXISTS idx_hq_order")
                    db.execSQL("DROP INDEX IF EXISTS idx_hq_group")
                    db.execSQL("DROP TABLE IF EXISTS holding_queue")
                }
            }

            failLegacyTasks(legacyTasks.values, taskStore, nowMs)
            taskStore.putSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2, "1", nowMs)
            true
        }

        if (migrated) {
            clearLegacyPrefs(defaultPrefs, tapPrefs)
        }
        return migrated
    }

    internal fun collectTasksFromLegacyPrefs(
        defaultPrefs: SharedPreferences,
        out: MutableMap<String, Task>
    ) {
        val rawTasksMap = runCatching { defaultPrefs.getString(BDPlugin.keyTasksMap, null) }.getOrNull()
        if (rawTasksMap.isNullOrEmpty() || rawTasksMap == "{}") return
        runCatching { bdJson.parseToJsonElement(rawTasksMap).jsonObject }
            .onSuccess { obj ->
                for ((taskId, element) in obj) {
                    runCatching { bdJson.decodeFromJsonElement<Task>(element) }
                        .onSuccess { task ->
                            if (task.compositeParentId() == null) {
                                out[task.taskId] = task
                            }
                        }
                        .onFailure {
                            Log.w(BDPlugin.TAG, "Legacy cleanup: skipping corrupt pref task $taskId: $it")
                        }
                }
            }
            .onFailure {
                Log.w(BDPlugin.TAG, "Legacy cleanup: failed parsing legacy taskMap: $it")
            }
    }

    internal fun failLegacyTasks(
        tasks: Collection<Task>,
        taskStore: TaskStore,
        nowMs: Long
    ) {
        for (task in tasks) {
            if (task.compositeParentId() != null) continue
            val update = TaskStatusUpdate(
                task = task,
                taskStatus = TaskStatus.failed,
                exception = TaskException(
                    type = ExceptionType.general,
                    description = UPGRADE_FAILURE_DESCRIPTION
                )
            )
            taskStore.putUndeliveredEvent(
                eventType = TaskStoreConstants.EVENT_TYPE_STATUS,
                taskId = task.taskId,
                payload = bdJson.encodeToString(update),
                updatedAtMs = nowMs
            )
        }
    }

    private fun collectTasksFromLegacyKvTable(
        db: SQLiteDatabase,
        out: MutableMap<String, Task>
    ) {
        val placeholders = legacyKvNamespaces.joinToString(",") { "?" }
        db.rawQuery(
            "SELECT namespace, item_key, payload FROM kv_store WHERE namespace IN ($placeholders)",
            legacyKvNamespaces
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val namespace = cursor.getString(0)
                val key = cursor.getString(1)
                val payload = cursor.getString(2)
                val task = decodeLegacyKvTask(namespace, payload) ?: run {
                    Log.w(BDPlugin.TAG, "Legacy cleanup: skipping kv_store[$namespace/$key]")
                    continue
                }
                if (task.compositeParentId() == null) {
                    out[task.taskId] = task
                }
            }
        }
    }

    private fun decodeLegacyKvTask(namespace: String, payload: String): Task? {
        return if (namespace in wrappedKvNamespaces) {
            runCatching {
                val obj = bdJson.parseToJsonElement(payload).jsonObject
                if (namespace == "logical_tasks") {
                    val status = obj["status"]?.jsonPrimitive?.contentOrNull
                    if (status in finalLogicalStatuses) return null
                }
                val taskElement = obj["task"] ?: return null
                bdJson.decodeFromJsonElement<Task>(taskElement)
            }.getOrNull()
        } else {
            runCatching { bdJson.decodeFromString<Task>(payload) }.getOrNull()
        }
    }

    private fun collectTasksFromLegacyHoldingQueue(
        db: SQLiteDatabase,
        out: MutableMap<String, Task>
    ) {
        db.rawQuery("SELECT task_id, task_json FROM holding_queue", null).use { cursor ->
            while (cursor.moveToNext()) {
                val taskId = cursor.getString(0)
                val taskJson = cursor.getString(1)
                val task = runCatching { bdJson.decodeFromString<Task>(taskJson) }
                    .onFailure { Log.w(BDPlugin.TAG, "Legacy cleanup: skipping corrupt holding_queue $taskId: $it") }
                    .getOrNull() ?: continue
                if (task.compositeParentId() == null) {
                    out[task.taskId] = task
                }
            }
        }
    }

    private fun tableExists(db: SQLiteDatabase, tableName: String): Boolean {
        return db.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
            arrayOf(tableName)
        ).use { cursor ->
            cursor.moveToFirst()
        }
    }

    private fun clearLegacyPrefs(defaultPrefs: SharedPreferences, tapPrefs: SharedPreferences) {
        val hasDefaultLegacyKeys = defaultPrefs.contains(BDPlugin.keyTasksMap) ||
            defaultPrefs.contains(BDPlugin.keyStatusUpdateMap) ||
            defaultPrefs.contains(BDPlugin.keyProgressUpdateMap) ||
            defaultPrefs.contains(BDPlugin.keyResumeDataMap)
        if (hasDefaultLegacyKeys) {
            defaultPrefs.edit().apply {
                remove(BDPlugin.keyTasksMap)
                remove(BDPlugin.keyStatusUpdateMap)
                remove(BDPlugin.keyProgressUpdateMap)
                remove(BDPlugin.keyResumeDataMap)
                apply()
            }
        }
        val hasTapPrefs = runCatching { tapPrefs.all.isNotEmpty() }.getOrDefault(false)
        if (hasTapPrefs) {
            tapPrefs.edit().clear().apply()
        }
    }
}

internal class SqliteNativeStore(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION) {

    private val dbLock = Any()
    internal val writeLock: Any
        get() = dbLock

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        db.enableWriteAheadLogging()
    }

    override fun onOpen(db: SQLiteDatabase) {
        super.onOpen(db)
        db.rawQuery("PRAGMA synchronous=NORMAL", null).use { it.moveToFirst() }
        db.rawQuery("PRAGMA busy_timeout=5000", null).use { it.moveToFirst() }
    }

    override fun onCreate(db: SQLiteDatabase) {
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

    /**
     * Intentionally a no-op because this database instance is shared across all plugin stores
     * (`BDPlugin`, `TaskRunner`, `HoldingQueue`, `LogicalTaskManager`, `NotificationTapStore`).
     */
    override fun close() = Unit

    companion object {
        private const val DB_NAME = "com.bbflight.background_downloader.db"
        private const val DB_VERSION = 2
    }
}
