package com.bbflight.background_downloader

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.util.Log
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

internal enum class TaskState(val wireValue: String) {
    dependent("dependent"),
    scheduled("scheduled"),
    queued("queued"),
    running("running"),
    retrying("retrying"),
    paused("paused"),
    failedResumable("failed_resumable");

    companion object {
        fun fromWire(value: String): TaskState? =
            entries.firstOrNull { it.wireValue == value }
    }
}

internal data class StoredTaskRow(
    val taskId: String,
    val group: String,
    val host: String,
    val taskType: String,
    val parentTaskId: String? = null,
    val priority: Int,
    val creationTime: Long,
    val state: TaskState,
    val generation: Long = 1L,
    val taskJson: String,
    val notificationConfigJson: String? = null,
    val resumeDataJson: String? = null,
    val canResume: Boolean? = null,
    val nextRunAtMs: Long? = null,
    val retryHighWaterBytes: Long = 0L,
    val retryTotalUsed: Int = 0,
    val depRequiresStatus: Int? = null,
    val depMatchedAny: Boolean = false,
    val compositeStateJson: String? = null,
    val platformRef: String? = null,
    val tempFilePath: String? = null,
    val createdAtMs: Long,
    val updatedAtMs: Long
)

internal data class QueuedTaskMeta(
    val taskId: String,
    val priority: Int,
    val creationTime: Long,
    val host: String,
    val group: String
)

internal data class RecentCompletionRow(
    val taskId: String,
    val statusOrdinal: Int,
    val finishedAtMs: Long
)

internal data class StoredNotificationTapRow(
    val notificationId: Int,
    val token: String,
    val taskJson: String,
    val notificationConfigJson: String?,
    val notificationType: Int,
    val updatedAtMs: Long
)

internal data class StoredTaskRecordRow(
    val taskId: String,
    val group: String,
    val statusOrdinal: Int,
    val progress: Double,
    val expectedFileSize: Long,
    val creationTime: Long,
    val recordJson: String,
    val updatedAtMs: Long
)

internal interface TaskStore {
    fun <T> inTransaction(block: () -> T): T

    // Tasks
    fun upsertTask(row: StoredTaskRow)
    fun getTask(taskId: String): StoredTaskRow?
    fun hasTask(taskId: String): Boolean
    fun queryTasks(
        group: String? = null,
        states: Set<TaskState>? = null,
        includeChildren: Boolean = false,
        parentTaskId: String? = null
    ): List<StoredTaskRow>

    fun queryQueuedMeta(): List<QueuedTaskMeta>
    fun countTasks(state: TaskState? = null): Int

    /**
     * Atomically reads [taskId], validates optional [expectedState] and [expectedGeneration],
     * applies [transform], and persists the resulting row (returning it, or null if missing/mismatched).
     */
    fun transitionTask(
        taskId: String,
        expectedState: TaskState? = null,
        expectedGeneration: Long? = null,
        transform: (StoredTaskRow) -> StoredTaskRow
    ): StoredTaskRow?

    fun deleteTask(taskId: String): StoredTaskRow?
    fun deleteTasksByIds(
        taskIds: Collection<String>,
        states: Set<TaskState>? = null
    ): List<StoredTaskRow>
    fun deleteTasksByGroup(
        group: String,
        states: Set<TaskState>? = null,
        includeChildren: Boolean = false
    ): List<StoredTaskRow>
    fun clearAllResumeData(): Int

    fun allocateUidtJobId(): Int

    // Dependencies
    fun setDependencies(taskId: String, dependsOnIds: Collection<String>)
    fun getDependencies(taskId: String): List<String>
    fun removeDependency(taskId: String, dependsOnId: String)
    fun removeAllDependenciesForTask(taskId: String)
    fun findDependentTaskIds(dependsOnId: String): List<String>
    fun hasDependencyCycle(taskId: String, dependsOnIds: Collection<String>): Boolean

    // Recent completions
    fun putRecentCompletion(row: RecentCompletionRow)
    fun getRecentCompletion(taskId: String, minFinishedAtMs: Long): RecentCompletionRow?
    fun pruneRecentCompletions(beforeMs: Long): Int
    fun clearRecentCompletions()

    // Undelivered events
    fun putUndeliveredEvent(eventType: String, taskId: String, payload: String, updatedAtMs: Long)
    fun popAllUndeliveredEvents(eventType: String): Map<String, String>
    fun deleteUndeliveredEvent(eventType: String, taskId: String): Boolean

    // Notification taps
    fun putNotificationTap(row: StoredNotificationTapRow)
    fun getNotificationTap(notificationId: Int): StoredNotificationTapRow?
    fun getAllNotificationTaps(): List<StoredNotificationTapRow>
    fun countNotificationTaps(): Int
    fun deleteNotificationTap(notificationId: Int): Boolean

    // Settings
    fun putSetting(key: String, value: String, updatedAtMs: Long)
    fun getSetting(key: String): String?
    fun deleteSetting(key: String): Boolean

    // Task records
    fun upsertTaskRecord(row: StoredTaskRecordRow)
    fun getTaskRecord(taskId: String): StoredTaskRecordRow?
    fun queryTaskRecords(group: String? = null, statusOrdinal: Int? = null): List<StoredTaskRecordRow>
    fun deleteTaskRecord(taskId: String): Boolean
    fun deleteTaskRecordsByIds(taskIds: Collection<String>): Int
    fun deleteAllTaskRecords(group: String? = null): Int
    fun pruneTaskRecords(maxAgeBeforeMs: Long? = null, maxCount: Int? = null): Int
}

internal object TaskStoreProvider {
    @Volatile
    private var instance: SqliteTaskStore? = null

    fun getInstance(context: Context): SqliteTaskStore {
        return instance ?: synchronized(this) {
            instance ?: run {
                val appContext = context.applicationContext
                val nativeStore = NativeStore.getInstance(appContext)
                val store = SqliteTaskStore(nativeStore)
                TaskStoreMigrator.migrateV1ToV2(
                    kvStore = nativeStore,
                    hqStore = nativeStore,
                    taskStore = store,
                    includeLogicalTasks = false
                )
                TaskStoreMigrator.migrateLogicalTasksIfNeeded(
                    kvStore = nativeStore,
                    taskStore = store
                )
                TaskStoreMigrator.migrateNotificationTapsIfNeeded(
                    kvStore = nativeStore,
                    taskStore = store
                )
                instance = store
                store
            }
        }
    }
}

internal object TaskStoreConstants {
    const val EVENT_TYPE_STATUS = "status"
    const val EVENT_TYPE_PROGRESS = "progress"
    const val SETTING_MIGRATED_V1_TO_V2 = "migrated_v1_to_v2"
    const val SETTING_MIGRATED_LOGICAL_TASKS_V2 = "migrated_logical_tasks_v2"
    const val SETTING_MIGRATED_NOTIFICATION_TAPS_V2 = "migrated_notification_taps_v2"
    const val SETTING_MIGRATED_LOCALSTORE_TASK_RECORDS = "migrated_localstore_task_records"
    const val SETTING_NEXT_UIDT_JOB_ID = "next_uidt_job_id"
    const val SQLITE_IN_CHUNK_SIZE = 500
    val activeStates: Set<TaskState> = setOf(
        TaskState.dependent,
        TaskState.scheduled,
        TaskState.queued,
        TaskState.running,
        TaskState.retrying
    )
    val activeStatesWithoutRetry: Set<TaskState> = setOf(
        TaskState.dependent,
        TaskState.scheduled,
        TaskState.queued,
        TaskState.running
    )
    val taskForIdStates: Set<TaskState> = activeStates + TaskState.paused
}

/**
 * SQLite-backed implementation of [TaskStore] sharing [SqliteNativeStore]'s WAL database.
 * Read-only queries use `readableDatabase` concurrently without acquiring `writeLock`, while
 * mutations and transactions synchronize on `nativeStore.writeLock`.
 */
internal class SqliteTaskStore(
    private val nativeStore: SqliteNativeStore
) : TaskStore {

    override fun <T> inTransaction(block: () -> T): T = synchronized(nativeStore.writeLock) {
        val db = nativeStore.writableDatabase
        db.beginTransaction()
        try {
            val result = block()
            db.setTransactionSuccessful()
            result
        } finally {
            db.endTransaction()
        }
    }

    // MARK: - Tasks

    override fun upsertTask(row: StoredTaskRow): Unit = synchronized(nativeStore.writeLock) {
        upsertTaskLocked(nativeStore.writableDatabase, row)
    }

    override fun getTask(taskId: String): StoredTaskRow? =
        getTaskFromDb(nativeStore.readableDatabase, taskId)

    override fun hasTask(taskId: String): Boolean =
        nativeStore.readableDatabase.rawQuery(
            "SELECT 1 FROM tasks WHERE task_id = ? LIMIT 1",
            arrayOf(taskId)
        ).use { it.moveToFirst() }

    override fun queryTasks(
        group: String?,
        states: Set<TaskState>?,
        includeChildren: Boolean,
        parentTaskId: String?
    ): List<StoredTaskRow> {
        if (states != null && states.isEmpty()) return emptyList()
        val whereClauses = ArrayList<String>()
        val args = ArrayList<String>()
        if (group != null) {
            whereClauses.add("task_group = ?")
            args.add(group)
        }
        if (parentTaskId != null) {
            whereClauses.add("parent_task_id = ?")
            args.add(parentTaskId)
        } else if (!includeChildren) {
            whereClauses.add("parent_task_id IS NULL")
        }
        if (states != null) {
            val placeholders = states.joinToString(",") { "?" }
            whereClauses.add("state IN ($placeholders)")
            states.forEach { args.add(it.wireValue) }
        }
        val whereSql = if (whereClauses.isEmpty()) "" else " WHERE ${whereClauses.joinToString(" AND ")}"
        val sql = "SELECT $TASK_COLUMNS FROM tasks$whereSql ORDER BY priority ASC, creation_time ASC, task_id ASC"
        val result = ArrayList<StoredTaskRow>()
        nativeStore.readableDatabase.rawQuery(sql, args.toTypedArray()).use { cursor ->
            while (cursor.moveToNext()) {
                readTaskRow(cursor)?.let { result.add(it) }
            }
        }
        return result
    }

    override fun queryQueuedMeta(): List<QueuedTaskMeta> {
        val result = ArrayList<QueuedTaskMeta>()
        nativeStore.readableDatabase.rawQuery(
            "SELECT task_id, priority, creation_time, host, task_group FROM tasks " +
                "WHERE state = ? ORDER BY priority ASC, creation_time ASC, task_id ASC",
            arrayOf(TaskState.queued.wireValue)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(
                    QueuedTaskMeta(
                        taskId = cursor.getString(0),
                        priority = cursor.getInt(1),
                        creationTime = cursor.getLong(2),
                        host = cursor.getString(3),
                        group = cursor.getString(4)
                    )
                )
            }
        }
        return result
    }

    override fun countTasks(state: TaskState?): Int {
        val sql = if (state == null) {
            "SELECT COUNT(*) FROM tasks"
        } else {
            "SELECT COUNT(*) FROM tasks WHERE state = ?"
        }
        val args = if (state == null) null else arrayOf(state.wireValue)
        return nativeStore.readableDatabase.rawQuery(sql, args).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }
    }

    override fun transitionTask(
        taskId: String,
        expectedState: TaskState?,
        expectedGeneration: Long?,
        transform: (StoredTaskRow) -> StoredTaskRow
    ): StoredTaskRow? = inTransaction {
        val db = nativeStore.writableDatabase
        val existing = getTaskFromDb(db, taskId) ?: return@inTransaction null
        if (expectedState != null && existing.state != expectedState) {
            return@inTransaction null
        }
        if (expectedGeneration != null && existing.generation != expectedGeneration) {
            return@inTransaction null
        }
        val updated = transform(existing)
        upsertTaskLocked(db, updated)
        updated
    }

    override fun deleteTask(taskId: String): StoredTaskRow? = inTransaction {
        val db = nativeStore.writableDatabase
        val existing = getTaskFromDb(db, taskId)
        if (existing != null) {
            db.delete("tasks", "task_id = ?", arrayOf(taskId))
        }
        db.delete("task_dependencies", "task_id = ?", arrayOf(taskId))
        existing
    }

    override fun deleteTasksByIds(
        taskIds: Collection<String>,
        states: Set<TaskState>?
    ): List<StoredTaskRow> {
        if (taskIds.isEmpty() || (states != null && states.isEmpty())) return emptyList()
        return inTransaction {
            val db = nativeStore.writableDatabase
            val removed = ArrayList<StoredTaskRow>()
            val stateClause = if (states != null) {
                " AND state IN (${states.joinToString(",") { "?" }})"
            } else {
                ""
            }
            val stateArgs = states?.map { it.wireValue } ?: emptyList()
            for (chunk in taskIds.distinct().chunked(TaskStoreConstants.SQLITE_IN_CHUNK_SIZE)) {
                val placeholders = chunk.joinToString(",") { "?" }
                val args = (chunk + stateArgs).toTypedArray()
                db.rawQuery(
                    "SELECT $TASK_COLUMNS FROM tasks WHERE task_id IN ($placeholders)$stateClause",
                    args
                ).use { cursor ->
                    while (cursor.moveToNext()) {
                        readTaskRow(cursor)?.let { removed.add(it) }
                    }
                }
                db.delete("tasks", "task_id IN ($placeholders)$stateClause", args)
            }
            for (removedChunk in removed.map { it.taskId }.chunked(TaskStoreConstants.SQLITE_IN_CHUNK_SIZE)) {
                val placeholders = removedChunk.joinToString(",") { "?" }
                db.delete("task_dependencies", "task_id IN ($placeholders)", removedChunk.toTypedArray())
            }
            removed
        }
    }

    override fun deleteTasksByGroup(
        group: String,
        states: Set<TaskState>?,
        includeChildren: Boolean
    ): List<StoredTaskRow> {
        if (states != null && states.isEmpty()) return emptyList()
        return inTransaction {
            val db = nativeStore.writableDatabase
            val whereClauses = ArrayList<String>()
            val args = ArrayList<String>()
            whereClauses.add("task_group = ?")
            args.add(group)
            if (!includeChildren) {
                whereClauses.add("parent_task_id IS NULL")
            }
            if (states != null) {
                val placeholders = states.joinToString(",") { "?" }
                whereClauses.add("state IN ($placeholders)")
                states.forEach { args.add(it.wireValue) }
            }
            val whereSql = whereClauses.joinToString(" AND ")
            val argsArray = args.toTypedArray()
            val removed = ArrayList<StoredTaskRow>()
            db.rawQuery(
                "SELECT $TASK_COLUMNS FROM tasks WHERE $whereSql ORDER BY priority ASC, creation_time ASC, task_id ASC",
                argsArray
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    readTaskRow(cursor)?.let { removed.add(it) }
                }
            }
            db.delete("tasks", whereSql, argsArray)
            for (removedChunk in removed.map { it.taskId }.chunked(TaskStoreConstants.SQLITE_IN_CHUNK_SIZE)) {
                val placeholders = removedChunk.joinToString(",") { "?" }
                db.delete("task_dependencies", "task_id IN ($placeholders)", removedChunk.toTypedArray())
            }
            removed
        }
    }

    override fun clearAllResumeData(): Int = inTransaction {
        val db = nativeStore.writableDatabase
        var affected = db.delete(
            "tasks",
            "state = ?",
            arrayOf(TaskState.failedResumable.wireValue)
        )
        val values = ContentValues().apply {
            putNull("resume_data_json")
            put("can_resume", 0)
            put("updated_at_ms", System.currentTimeMillis())
        }
        affected += db.update(
            "tasks",
            values,
            "resume_data_json IS NOT NULL",
            null
        )
        affected
    }

    override fun allocateUidtJobId(): Int = inTransaction {
        val current = nativeStore.writableDatabase.rawQuery(
            "SELECT value FROM settings WHERE key = ? LIMIT 1",
            arrayOf(TaskStoreConstants.SETTING_NEXT_UIDT_JOB_ID)
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0).toIntOrNull() else null
        } ?: 100_000
        val allocated = if (current < 100_000 || current >= Int.MAX_VALUE - 1) 100_000 else current
        val next = if (allocated >= Int.MAX_VALUE - 1) 100_000 else allocated + 1
        putSetting(TaskStoreConstants.SETTING_NEXT_UIDT_JOB_ID, next.toString(), System.currentTimeMillis())
        allocated
    }

    private fun upsertTaskLocked(db: SQLiteDatabase, row: StoredTaskRow) {
        val values = ContentValues().apply {
            put("task_id", row.taskId)
            put("task_group", row.group)
            put("host", row.host)
            put("task_type", row.taskType)
            if (row.parentTaskId != null) put("parent_task_id", row.parentTaskId) else putNull("parent_task_id")
            put("priority", row.priority)
            put("creation_time", row.creationTime)
            put("state", row.state.wireValue)
            put("generation", row.generation)
            put("task_json", row.taskJson)
            if (row.notificationConfigJson != null) {
                put("notification_config_json", row.notificationConfigJson)
            } else {
                putNull("notification_config_json")
            }
            if (row.resumeDataJson != null) put("resume_data_json", row.resumeDataJson) else putNull("resume_data_json")
            if (row.canResume != null) put("can_resume", if (row.canResume) 1 else 0) else putNull("can_resume")
            if (row.nextRunAtMs != null) put("next_run_at_ms", row.nextRunAtMs) else putNull("next_run_at_ms")
            put("retry_high_water_bytes", row.retryHighWaterBytes)
            put("retry_total_used", row.retryTotalUsed)
            if (row.depRequiresStatus != null) {
                put("dep_requires_status", row.depRequiresStatus)
            } else {
                putNull("dep_requires_status")
            }
            put("dep_matched_any", if (row.depMatchedAny) 1 else 0)
            if (row.compositeStateJson != null) {
                put("composite_state_json", row.compositeStateJson)
            } else {
                putNull("composite_state_json")
            }
            if (row.platformRef != null) put("platform_ref", row.platformRef) else putNull("platform_ref")
            if (row.tempFilePath != null) put("temp_file_path", row.tempFilePath) else putNull("temp_file_path")
            put("created_at_ms", row.createdAtMs)
            put("updated_at_ms", row.updatedAtMs)
        }
        db.insertWithOnConflict("tasks", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    private fun getTaskFromDb(db: SQLiteDatabase, taskId: String): StoredTaskRow? =
        db.rawQuery(
            "SELECT $TASK_COLUMNS FROM tasks WHERE task_id = ? LIMIT 1",
            arrayOf(taskId)
        ).use { cursor ->
            if (cursor.moveToFirst()) readTaskRow(cursor) else null
        }

    private fun readTaskRow(cursor: Cursor): StoredTaskRow? {
        val stateStr = cursor.getString(7)
        val state = TaskState.fromWire(stateStr)
        if (state == null) {
            Log.w(BDPlugin.TAG, "Skipping task row ${cursor.getString(0)} with unknown state $stateStr")
            return null
        }
        return StoredTaskRow(
            taskId = cursor.getString(0),
            group = cursor.getString(1),
            host = cursor.getString(2),
            taskType = cursor.getString(3),
            parentTaskId = if (cursor.isNull(4)) null else cursor.getString(4),
            priority = cursor.getInt(5),
            creationTime = cursor.getLong(6),
            state = state,
            generation = cursor.getLong(8),
            taskJson = cursor.getString(9),
            notificationConfigJson = if (cursor.isNull(10)) null else cursor.getString(10),
            resumeDataJson = if (cursor.isNull(11)) null else cursor.getString(11),
            canResume = if (cursor.isNull(12)) null else cursor.getInt(12) != 0,
            nextRunAtMs = if (cursor.isNull(13)) null else cursor.getLong(13),
            retryHighWaterBytes = cursor.getLong(14),
            retryTotalUsed = cursor.getInt(15),
            depRequiresStatus = if (cursor.isNull(16)) null else cursor.getInt(16),
            depMatchedAny = cursor.getInt(17) != 0,
            compositeStateJson = if (cursor.isNull(18)) null else cursor.getString(18),
            platformRef = if (cursor.isNull(19)) null else cursor.getString(19),
            tempFilePath = if (cursor.isNull(20)) null else cursor.getString(20),
            createdAtMs = cursor.getLong(21),
            updatedAtMs = cursor.getLong(22)
        )
    }

    // MARK: - Dependencies

    override fun setDependencies(taskId: String, dependsOnIds: Collection<String>): Unit =
        inTransaction {
            val db = nativeStore.writableDatabase
            db.delete("task_dependencies", "task_id = ?", arrayOf(taskId))
            for (depId in dependsOnIds.distinct()) {
                if (depId.isEmpty()) continue
                val values = ContentValues().apply {
                    put("task_id", taskId)
                    put("depends_on_id", depId)
                }
                db.insertWithOnConflict(
                    "task_dependencies",
                    null,
                    values,
                    SQLiteDatabase.CONFLICT_REPLACE
                )
            }
        }

    override fun getDependencies(taskId: String): List<String> =
        getDependenciesFromDb(nativeStore.readableDatabase, taskId)

    private fun getDependenciesFromDb(db: SQLiteDatabase, taskId: String): List<String> {
        val result = ArrayList<String>()
        db.rawQuery(
            "SELECT depends_on_id FROM task_dependencies WHERE task_id = ?",
            arrayOf(taskId)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(cursor.getString(0))
            }
        }
        return result
    }

    override fun removeDependency(taskId: String, dependsOnId: String): Unit =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "task_dependencies",
                "task_id = ? AND depends_on_id = ?",
                arrayOf(taskId, dependsOnId)
            )
        }

    override fun removeAllDependenciesForTask(taskId: String): Unit =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "task_dependencies",
                "task_id = ?",
                arrayOf(taskId)
            )
        }

    override fun findDependentTaskIds(dependsOnId: String): List<String> {
        val result = ArrayList<String>()
        nativeStore.readableDatabase.rawQuery(
            "SELECT task_id FROM task_dependencies WHERE depends_on_id = ?",
            arrayOf(dependsOnId)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(cursor.getString(0))
            }
        }
        return result
    }

    override fun hasDependencyCycle(taskId: String, dependsOnIds: Collection<String>): Boolean {
        val db = nativeStore.readableDatabase
        val visited = HashSet<String>()
        val stack = ArrayDeque(dependsOnIds)
        while (stack.isNotEmpty()) {
            val current = stack.removeLast()
            if (current == taskId) return true
            if (!visited.add(current)) continue
            stack.addAll(getDependenciesFromDb(db, current))
        }
        return false
    }

    // MARK: - Recent completions

    override fun putRecentCompletion(row: RecentCompletionRow): Unit =
        synchronized(nativeStore.writeLock) {
            val values = ContentValues().apply {
                put("task_id", row.taskId)
                put("status_ordinal", row.statusOrdinal)
                put("finished_at_ms", row.finishedAtMs)
            }
            nativeStore.writableDatabase.insertWithOnConflict(
                "recent_completions",
                null,
                values,
                SQLiteDatabase.CONFLICT_REPLACE
            )
        }

    override fun getRecentCompletion(taskId: String, minFinishedAtMs: Long): RecentCompletionRow? =
        nativeStore.readableDatabase.rawQuery(
            "SELECT task_id, status_ordinal, finished_at_ms FROM recent_completions " +
                "WHERE task_id = ? AND finished_at_ms >= ? LIMIT 1",
            arrayOf(taskId, minFinishedAtMs.toString())
        ).use { cursor ->
            if (cursor.moveToFirst()) {
                RecentCompletionRow(
                    taskId = cursor.getString(0),
                    statusOrdinal = cursor.getInt(1),
                    finishedAtMs = cursor.getLong(2)
                )
            } else {
                null
            }
        }

    override fun pruneRecentCompletions(beforeMs: Long): Int =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "recent_completions",
                "finished_at_ms < ?",
                arrayOf(beforeMs.toString())
            )
        }

    override fun clearRecentCompletions(): Unit = synchronized(nativeStore.writeLock) {
        nativeStore.writableDatabase.delete("recent_completions", null, null)
    }

    // MARK: - Undelivered events

    override fun putUndeliveredEvent(
        eventType: String,
        taskId: String,
        payload: String,
        updatedAtMs: Long
    ): Unit = synchronized(nativeStore.writeLock) {
        val values = ContentValues().apply {
            put("event_type", eventType)
            put("task_id", taskId)
            put("payload", payload)
            put("updated_at_ms", updatedAtMs)
        }
        nativeStore.writableDatabase.insertWithOnConflict(
            "undelivered_events",
            null,
            values,
            SQLiteDatabase.CONFLICT_REPLACE
        )
    }

    override fun popAllUndeliveredEvents(eventType: String): Map<String, String> = inTransaction {
        val db = nativeStore.writableDatabase
        val result = LinkedHashMap<String, String>()
        db.rawQuery(
            "SELECT task_id, payload FROM undelivered_events WHERE event_type = ?",
            arrayOf(eventType)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result[cursor.getString(0)] = cursor.getString(1)
            }
        }
        if (result.isNotEmpty()) {
            db.delete("undelivered_events", "event_type = ?", arrayOf(eventType))
        }
        result
    }

    override fun deleteUndeliveredEvent(eventType: String, taskId: String): Boolean =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "undelivered_events",
                "event_type = ? AND task_id = ?",
                arrayOf(eventType, taskId)
            ) > 0
        }

    // MARK: - Notification taps

    override fun putNotificationTap(row: StoredNotificationTapRow): Unit =
        synchronized(nativeStore.writeLock) {
            val values = ContentValues().apply {
                put("notification_id", row.notificationId)
                put("token", row.token)
                put("task_json", row.taskJson)
                if (row.notificationConfigJson != null) {
                    put("notification_config_json", row.notificationConfigJson)
                } else {
                    putNull("notification_config_json")
                }
                put("notification_type", row.notificationType)
                put("updated_at_ms", row.updatedAtMs)
            }
            nativeStore.writableDatabase.insertWithOnConflict(
                "notification_taps",
                null,
                values,
                SQLiteDatabase.CONFLICT_REPLACE
            )
        }

    override fun getNotificationTap(notificationId: Int): StoredNotificationTapRow? =
        nativeStore.readableDatabase.rawQuery(
            "SELECT notification_id, token, task_json, notification_config_json, notification_type, updated_at_ms " +
                "FROM notification_taps WHERE notification_id = ? LIMIT 1",
            arrayOf(notificationId.toString())
        ).use { cursor ->
            if (cursor.moveToFirst()) readTapRow(cursor) else null
        }

    override fun getAllNotificationTaps(): List<StoredNotificationTapRow> {
        val result = ArrayList<StoredNotificationTapRow>()
        nativeStore.readableDatabase.rawQuery(
            "SELECT notification_id, token, task_json, notification_config_json, notification_type, updated_at_ms " +
                "FROM notification_taps",
            null
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(readTapRow(cursor))
            }
        }
        return result
    }

    override fun countNotificationTaps(): Int =
        nativeStore.readableDatabase.rawQuery(
            "SELECT COUNT(*) FROM notification_taps",
            null
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }

    override fun deleteNotificationTap(notificationId: Int): Boolean =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "notification_taps",
                "notification_id = ?",
                arrayOf(notificationId.toString())
            ) > 0
        }

    private fun readTapRow(cursor: Cursor): StoredNotificationTapRow = StoredNotificationTapRow(
        notificationId = cursor.getInt(0),
        token = cursor.getString(1),
        taskJson = cursor.getString(2),
        notificationConfigJson = if (cursor.isNull(3)) null else cursor.getString(3),
        notificationType = cursor.getInt(4),
        updatedAtMs = cursor.getLong(5)
    )

    // MARK: - Settings

    override fun putSetting(key: String, value: String, updatedAtMs: Long): Unit =
        synchronized(nativeStore.writeLock) {
            val values = ContentValues().apply {
                put("key", key)
                put("value", value)
                put("updated_at_ms", updatedAtMs)
            }
            nativeStore.writableDatabase.insertWithOnConflict(
                "settings",
                null,
                values,
                SQLiteDatabase.CONFLICT_REPLACE
            )
        }

    override fun getSetting(key: String): String? =
        nativeStore.readableDatabase.rawQuery(
            "SELECT value FROM settings WHERE key = ? LIMIT 1",
            arrayOf(key)
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }

    override fun deleteSetting(key: String): Boolean =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "settings",
                "key = ?",
                arrayOf(key)
            ) > 0
        }

    // MARK: - Task records

    override fun upsertTaskRecord(row: StoredTaskRecordRow): Unit =
        synchronized(nativeStore.writeLock) {
            val values = ContentValues().apply {
                put("task_id", row.taskId)
                put("task_group", row.group)
                put("status_ordinal", row.statusOrdinal)
                put("progress", row.progress)
                put("expected_file_size", row.expectedFileSize)
                put("creation_time", row.creationTime)
                put("record_json", row.recordJson)
                put("updated_at_ms", row.updatedAtMs)
            }
            nativeStore.writableDatabase.insertWithOnConflict(
                "task_records",
                null,
                values,
                SQLiteDatabase.CONFLICT_REPLACE
            )
        }

    override fun getTaskRecord(taskId: String): StoredTaskRecordRow? =
        nativeStore.readableDatabase.rawQuery(
            "SELECT $TASK_RECORD_COLUMNS FROM task_records WHERE task_id = ? LIMIT 1",
            arrayOf(taskId)
        ).use { cursor ->
            if (cursor.moveToFirst()) readTaskRecordRow(cursor) else null
        }

    override fun queryTaskRecords(group: String?, statusOrdinal: Int?): List<StoredTaskRecordRow> {
        val whereClauses = ArrayList<String>()
        val args = ArrayList<String>()
        if (group != null) {
            whereClauses.add("task_group = ?")
            args.add(group)
        }
        if (statusOrdinal != null) {
            whereClauses.add("status_ordinal = ?")
            args.add(statusOrdinal.toString())
        }
        val whereSql = if (whereClauses.isEmpty()) "" else " WHERE ${whereClauses.joinToString(" AND ")}"
        val result = ArrayList<StoredTaskRecordRow>()
        nativeStore.readableDatabase.rawQuery(
            "SELECT $TASK_RECORD_COLUMNS FROM task_records$whereSql ORDER BY creation_time DESC, task_id ASC",
            args.toTypedArray()
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(readTaskRecordRow(cursor))
            }
        }
        return result
    }

    override fun deleteTaskRecord(taskId: String): Boolean =
        synchronized(nativeStore.writeLock) {
            nativeStore.writableDatabase.delete(
                "task_records",
                "task_id = ?",
                arrayOf(taskId)
            ) > 0
        }

    override fun deleteTaskRecordsByIds(taskIds: Collection<String>): Int {
        if (taskIds.isEmpty()) return 0
        return inTransaction {
            val db = nativeStore.writableDatabase
            var totalDeleted = 0
            for (chunk in taskIds.distinct().chunked(TaskStoreConstants.SQLITE_IN_CHUNK_SIZE)) {
                val placeholders = chunk.joinToString(",") { "?" }
                totalDeleted += db.delete(
                    "task_records",
                    "task_id IN ($placeholders)",
                    chunk.toTypedArray()
                )
            }
            totalDeleted
        }
    }

    override fun deleteAllTaskRecords(group: String?): Int =
        synchronized(nativeStore.writeLock) {
            if (group == null) {
                nativeStore.writableDatabase.delete("task_records", null, null)
            } else {
                nativeStore.writableDatabase.delete(
                    "task_records",
                    "task_group = ?",
                    arrayOf(group)
                )
            }
        }

    override fun pruneTaskRecords(maxAgeBeforeMs: Long?, maxCount: Int?): Int {
        if (maxAgeBeforeMs == null && maxCount == null) return 0
        return inTransaction {
            val db = nativeStore.writableDatabase
            var deleted = 0
            if (maxAgeBeforeMs != null) {
                deleted += db.delete(
                    "task_records",
                    "creation_time < ?",
                    arrayOf(maxAgeBeforeMs.toString())
                )
            }
            if (maxCount != null) {
                deleted += if (maxCount <= 0) {
                    db.delete("task_records", null, null)
                } else {
                    db.delete(
                        "task_records",
                        "task_id NOT IN (SELECT task_id FROM task_records ORDER BY creation_time DESC, task_id ASC LIMIT ?)",
                        arrayOf(maxCount.toString())
                    )
                }
            }
            deleted
        }
    }

    private fun readTaskRecordRow(cursor: Cursor): StoredTaskRecordRow = StoredTaskRecordRow(
        taskId = cursor.getString(0),
        group = cursor.getString(1),
        statusOrdinal = cursor.getInt(2),
        progress = cursor.getDouble(3),
        expectedFileSize = cursor.getLong(4),
        creationTime = cursor.getLong(5),
        recordJson = cursor.getString(6),
        updatedAtMs = cursor.getLong(7)
    )

    companion object {
        private const val TASK_COLUMNS =
            "task_id, task_group, host, task_type, parent_task_id, priority, creation_time, state, " +
                "generation, task_json, notification_config_json, resume_data_json, can_resume, " +
                "next_run_at_ms, retry_high_water_bytes, retry_total_used, dep_requires_status, " +
                "dep_matched_any, composite_state_json, platform_ref, temp_file_path, " +
                "created_at_ms, updated_at_ms"

        private const val TASK_RECORD_COLUMNS =
            "task_id, task_group, status_ordinal, progress, expected_file_size, " +
                "creation_time, record_json, updated_at_ms"
    }
}

/**
 * Pure-Kotlin in-memory implementation of [TaskStore] for fast JVM unit testing without Robolectric.
 */
internal class InMemoryTaskStore : TaskStore {
    private val lock = Any()
    private val tasks = LinkedHashMap<String, StoredTaskRow>()
    private val dependencies = LinkedHashMap<String, LinkedHashSet<String>>()
    private val recentCompletions = LinkedHashMap<String, RecentCompletionRow>()
    private val undeliveredEvents = LinkedHashMap<String, LinkedHashMap<String, String>>()
    private val notificationTaps = LinkedHashMap<Int, StoredNotificationTapRow>()
    private val settings = LinkedHashMap<String, String>()
    private val taskRecords = LinkedHashMap<String, StoredTaskRecordRow>()
    private var txDepth = 0

    override fun <T> inTransaction(block: () -> T): T = synchronized(lock) {
        if (txDepth > 0) {
            return block()
        }
        val tasksSnapshot = LinkedHashMap(tasks)
        val depsSnapshot = dependencies.mapValuesTo(LinkedHashMap()) { LinkedHashSet(it.value) }
        val recentSnapshot = LinkedHashMap(recentCompletions)
        val eventsSnapshot = undeliveredEvents.mapValuesTo(LinkedHashMap()) { LinkedHashMap(it.value) }
        val tapsSnapshot = LinkedHashMap(notificationTaps)
        val settingsSnapshot = LinkedHashMap(settings)
        val recordsSnapshot = LinkedHashMap(taskRecords)
        txDepth++
        try {
            block()
        } catch (t: Throwable) {
            tasks.clear(); tasks.putAll(tasksSnapshot)
            dependencies.clear(); dependencies.putAll(depsSnapshot)
            recentCompletions.clear(); recentCompletions.putAll(recentSnapshot)
            undeliveredEvents.clear(); undeliveredEvents.putAll(eventsSnapshot)
            notificationTaps.clear(); notificationTaps.putAll(tapsSnapshot)
            settings.clear(); settings.putAll(settingsSnapshot)
            taskRecords.clear(); taskRecords.putAll(recordsSnapshot)
            throw t
        } finally {
            txDepth--
        }
    }

    override fun upsertTask(row: StoredTaskRow): Unit = synchronized(lock) {
        tasks[row.taskId] = row
    }

    override fun getTask(taskId: String): StoredTaskRow? = synchronized(lock) { tasks[taskId] }

    override fun hasTask(taskId: String): Boolean = synchronized(lock) { tasks.containsKey(taskId) }

    override fun queryTasks(
        group: String?,
        states: Set<TaskState>?,
        includeChildren: Boolean,
        parentTaskId: String?
    ): List<StoredTaskRow> = synchronized(lock) {
        if (states != null && states.isEmpty()) return emptyList()
        tasks.values.filter { row ->
            (group == null || row.group == group) &&
                (states == null || row.state in states) &&
                (if (parentTaskId != null) row.parentTaskId == parentTaskId
                else (includeChildren || row.parentTaskId == null))
        }.sortedWith(compareBy({ it.priority }, { it.creationTime }, { it.taskId }))
    }

    override fun queryQueuedMeta(): List<QueuedTaskMeta> = synchronized(lock) {
        tasks.values
            .filter { it.state == TaskState.queued }
            .sortedWith(compareBy({ it.priority }, { it.creationTime }, { it.taskId }))
            .map {
                QueuedTaskMeta(
                    taskId = it.taskId,
                    priority = it.priority,
                    creationTime = it.creationTime,
                    host = it.host,
                    group = it.group
                )
            }
    }

    override fun countTasks(state: TaskState?): Int = synchronized(lock) {
        if (state == null) tasks.size else tasks.values.count { it.state == state }
    }

    override fun transitionTask(
        taskId: String,
        expectedState: TaskState?,
        expectedGeneration: Long?,
        transform: (StoredTaskRow) -> StoredTaskRow
    ): StoredTaskRow? = inTransaction {
        val existing = tasks[taskId] ?: return@inTransaction null
        if (expectedState != null && existing.state != expectedState) return@inTransaction null
        if (expectedGeneration != null && existing.generation != expectedGeneration) return@inTransaction null
        val updated = transform(existing)
        tasks[taskId] = updated
        updated
    }

    override fun deleteTask(taskId: String): StoredTaskRow? = synchronized(lock) {
        dependencies.remove(taskId)
        tasks.remove(taskId)
    }

    override fun deleteTasksByIds(
        taskIds: Collection<String>,
        states: Set<TaskState>?
    ): List<StoredTaskRow> = inTransaction {
        if (taskIds.isEmpty() || (states != null && states.isEmpty())) return@inTransaction emptyList()
        val removed = ArrayList<StoredTaskRow>()
        for (id in taskIds.distinct()) {
            val row = tasks[id] ?: continue
            if (states == null || row.state in states) {
                tasks.remove(id)
                dependencies.remove(id)
                removed.add(row)
            }
        }
        removed
    }

    override fun deleteTasksByGroup(
        group: String,
        states: Set<TaskState>?,
        includeChildren: Boolean
    ): List<StoredTaskRow> = inTransaction {
        if (states != null && states.isEmpty()) return@inTransaction emptyList()
        val matching = tasks.values.filter { row ->
            row.group == group &&
                (states == null || row.state in states) &&
                (includeChildren || row.parentTaskId == null)
        }.sortedWith(compareBy({ it.priority }, { it.creationTime }, { it.taskId }))
        for (row in matching) {
            tasks.remove(row.taskId)
            dependencies.remove(row.taskId)
        }
        matching
    }

    override fun clearAllResumeData(): Int = inTransaction {
        val now = System.currentTimeMillis()
        var affected = 0
        val toRemove = tasks.values.filter { it.state == TaskState.failedResumable }.map { it.taskId }
        for (id in toRemove) {
            tasks.remove(id)
            dependencies.remove(id)
            affected++
        }
        for ((id, row) in tasks.entries.toList()) {
            if (row.resumeDataJson != null) {
                tasks[id] = row.copy(resumeDataJson = null, canResume = false, updatedAtMs = now)
                affected++
            }
        }
        affected
    }

    override fun allocateUidtJobId(): Int = inTransaction {
        val current = settings[TaskStoreConstants.SETTING_NEXT_UIDT_JOB_ID]?.toIntOrNull() ?: 100_000
        val allocated = if (current < 100_000 || current >= Int.MAX_VALUE - 1) 100_000 else current
        val next = if (allocated >= Int.MAX_VALUE - 1) 100_000 else allocated + 1
        settings[TaskStoreConstants.SETTING_NEXT_UIDT_JOB_ID] = next.toString()
        allocated
    }

    override fun setDependencies(taskId: String, dependsOnIds: Collection<String>): Unit =
        inTransaction {
            val set = LinkedHashSet<String>()
            for (depId in dependsOnIds) {
                if (depId.isNotEmpty()) set.add(depId)
            }
            if (set.isEmpty()) {
                dependencies.remove(taskId)
            } else {
                dependencies[taskId] = set
            }
        }

    override fun getDependencies(taskId: String): List<String> = synchronized(lock) {
        dependencies[taskId]?.toList() ?: emptyList()
    }

    override fun removeDependency(taskId: String, dependsOnId: String): Unit = synchronized(lock) {
        dependencies[taskId]?.remove(dependsOnId)
        if (dependencies[taskId]?.isEmpty() == true) {
            dependencies.remove(taskId)
        }
    }

    override fun removeAllDependenciesForTask(taskId: String) {
        synchronized(lock) {
            dependencies.remove(taskId)
        }
    }

    override fun findDependentTaskIds(dependsOnId: String): List<String> = synchronized(lock) {
        dependencies.entries.filter { dependsOnId in it.value }.map { it.key }
    }

    override fun hasDependencyCycle(taskId: String, dependsOnIds: Collection<String>): Boolean =
        synchronized(lock) {
            val visited = HashSet<String>()
            val stack = ArrayDeque(dependsOnIds)
            while (stack.isNotEmpty()) {
                val current = stack.removeLast()
                if (current == taskId) return@synchronized true
                if (!visited.add(current)) continue
                dependencies[current]?.let { stack.addAll(it) }
            }
            false
        }

    override fun putRecentCompletion(row: RecentCompletionRow): Unit = synchronized(lock) {
        recentCompletions[row.taskId] = row
    }

    override fun getRecentCompletion(taskId: String, minFinishedAtMs: Long): RecentCompletionRow? =
        synchronized(lock) {
            recentCompletions[taskId]?.takeIf { it.finishedAtMs >= minFinishedAtMs }
        }

    override fun pruneRecentCompletions(beforeMs: Long): Int = synchronized(lock) {
        val toRemove = recentCompletions.values.filter { it.finishedAtMs < beforeMs }.map { it.taskId }
        toRemove.forEach { recentCompletions.remove(it) }
        toRemove.size
    }

    override fun clearRecentCompletions(): Unit = synchronized(lock) {
        recentCompletions.clear()
    }

    override fun putUndeliveredEvent(
        eventType: String,
        taskId: String,
        payload: String,
        updatedAtMs: Long
    ): Unit = synchronized(lock) {
        undeliveredEvents.getOrPut(eventType) { LinkedHashMap() }[taskId] = payload
    }

    override fun popAllUndeliveredEvents(eventType: String): Map<String, String> = synchronized(lock) {
        undeliveredEvents.remove(eventType) ?: emptyMap()
    }

    override fun deleteUndeliveredEvent(eventType: String, taskId: String): Boolean =
        synchronized(lock) {
            undeliveredEvents[eventType]?.remove(taskId) != null
        }

    override fun putNotificationTap(row: StoredNotificationTapRow): Unit = synchronized(lock) {
        notificationTaps[row.notificationId] = row
    }

    override fun getNotificationTap(notificationId: Int): StoredNotificationTapRow? =
        synchronized(lock) { notificationTaps[notificationId] }

    override fun getAllNotificationTaps(): List<StoredNotificationTapRow> = synchronized(lock) {
        notificationTaps.values.toList()
    }

    override fun countNotificationTaps(): Int = synchronized(lock) {
        notificationTaps.size
    }

    override fun deleteNotificationTap(notificationId: Int): Boolean = synchronized(lock) {
        notificationTaps.remove(notificationId) != null
    }

    override fun putSetting(key: String, value: String, updatedAtMs: Long): Unit =
        synchronized(lock) { settings[key] = value }

    override fun getSetting(key: String): String? = synchronized(lock) { settings[key] }

    override fun deleteSetting(key: String): Boolean = synchronized(lock) {
        settings.remove(key) != null
    }

    override fun upsertTaskRecord(row: StoredTaskRecordRow): Unit = synchronized(lock) {
        taskRecords[row.taskId] = row
    }

    override fun getTaskRecord(taskId: String): StoredTaskRecordRow? = synchronized(lock) {
        taskRecords[taskId]
    }

    override fun queryTaskRecords(group: String?, statusOrdinal: Int?): List<StoredTaskRecordRow> =
        synchronized(lock) {
            taskRecords.values.filter { row ->
                (group == null || row.group == group) &&
                    (statusOrdinal == null || row.statusOrdinal == statusOrdinal)
            }.sortedWith(compareByDescending<StoredTaskRecordRow> { it.creationTime }.thenBy { it.taskId })
        }

    override fun deleteTaskRecord(taskId: String): Boolean = synchronized(lock) {
        taskRecords.remove(taskId) != null
    }

    override fun deleteTaskRecordsByIds(taskIds: Collection<String>): Int = inTransaction {
        var count = 0
        for (id in taskIds.distinct()) {
            if (taskRecords.remove(id) != null) count++
        }
        count
    }

    override fun deleteAllTaskRecords(group: String?): Int = synchronized(lock) {
        if (group == null) {
            val size = taskRecords.size
            taskRecords.clear()
            size
        } else {
            val toRemove = taskRecords.values.filter { it.group == group }.map { it.taskId }
            toRemove.forEach { taskRecords.remove(it) }
            toRemove.size
        }
    }

    override fun pruneTaskRecords(maxAgeBeforeMs: Long?, maxCount: Int?): Int = inTransaction {
        if (maxAgeBeforeMs == null && maxCount == null) return@inTransaction 0
        var deleted = 0
        if (maxAgeBeforeMs != null) {
            val expired = taskRecords.values.filter { it.creationTime < maxAgeBeforeMs }.map { it.taskId }
            expired.forEach { taskRecords.remove(it) }
            deleted += expired.size
        }
        if (maxCount != null) {
            if (maxCount <= 0) {
                deleted += taskRecords.size
                taskRecords.clear()
            } else if (taskRecords.size > maxCount) {
                val ordered = taskRecords.values.sortedWith(
                    compareByDescending<StoredTaskRecordRow> { it.creationTime }.thenBy { it.taskId }
                )
                val overflow = ordered.drop(maxCount)
                overflow.forEach { taskRecords.remove(it.taskId) }
                deleted += overflow.size
            }
        }
        deleted
    }
}

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class RetryItem(
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val resumeData: ResumeData? = null,
    val scheduledAtMillis: Long = 0L,
    val retryAtMillis: Long = 0L
)

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class RetryProgressState(
    val highWaterMarkBytes: Long = 0L,
    val totalRetriesUsed: Int = 0
)

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class ScheduledItem(
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val scheduledAtMillis: Long = 0L,
    val earliestStartTimeMillis: Long = 0L
)

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class DependentItem(
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val remainingDependencyIds: MutableList<String> = mutableListOf(),
    val startAfterRequires: Int? = null,
    val createdAtMillis: Long = 0L,
    var matchedAny: Boolean = false
)

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class RecentCompletion(
    val taskId: String,
    val statusOrdinal: Int,
    val finishedAtMillis: Long
)

/**
 * Idempotent one-time migrator from v1 `kv_store` + `holding_queue` tables to v2 normalized
 * [TaskStore] tables.
 */
internal object TaskStoreMigrator {

    fun migrateV1ToV2(
        kvStore: KeyValueStore,
        hqStore: HoldingQueueStore,
        taskStore: TaskStore,
        nowMs: Long = System.currentTimeMillis(),
        includeLogicalTasks: Boolean = true
    ): Boolean {
        if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2) == "1") {
            return false
        }
        return taskStore.inTransaction {
            if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2) == "1") {
                return@inTransaction false
            }

            val retryStates = HashMap<String, RetryProgressState>()
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.RETRY_STATE)) {
                runCatching { bdJson.decodeFromString<RetryProgressState>(raw) }
                    .onSuccess { retryStates[taskId] = it }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt retry_state $taskId: $it") }
            }

            val resumeDataMap = HashMap<String, Pair<ResumeData, String>>()
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.RESUME_DATA)) {
                runCatching { bdJson.decodeFromString<ResumeData>(raw) }
                    .onSuccess { resumeDataMap[taskId] = it to raw }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt resume_data $taskId: $it") }
            }

            // 1. LOGICAL_TASKS (highest precedence for LogicalTasks so composite state isn't lost; skipped before Phase 3)
            if (includeLogicalTasks) {
                for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.LOGICAL_TASKS)) {
                    val record = runCatching { bdJson.decodeFromString<LogicalTaskRecord>(raw) }
                        .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt logical_task $taskId: $it") }
                        .getOrNull() ?: continue
                    val state = if (record.status == TaskStatus.paused) TaskState.paused else TaskState.running
                    val retryState = retryStates[taskId]
                    val resumeJson = resumeDataMap[taskId]?.second
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = record.task.taskId,
                            group = record.task.group,
                            host = record.task.host(),
                            taskType = record.task.taskType,
                            parentTaskId = record.task.compositeParentId(),
                            priority = record.task.priority,
                            creationTime = record.task.creationTime,
                            state = state,
                            generation = 1L,
                            taskJson = bdJson.encodeToString(record.task),
                            notificationConfigJson = record.notificationConfigJsonString,
                            resumeDataJson = resumeJson,
                            canResume = if (state == TaskState.paused) (resumeJson != null || record.task.allowPause) else null,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            compositeStateJson = raw,
                            createdAtMs = record.task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 2. DEPENDENT_TASKS
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.DEPENDENT_TASKS)) {
                val item = runCatching { bdJson.decodeFromString<DependentItem>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt dependent_task $taskId: $it") }
                    .getOrNull() ?: continue
                if (!taskStore.hasTask(item.task.taskId)) {
                    val retryState = retryStates[item.task.taskId]
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = item.task.taskId,
                            group = item.task.group,
                            host = item.task.host(),
                            taskType = item.task.taskType,
                            parentTaskId = item.task.compositeParentId(),
                            priority = item.task.priority,
                            creationTime = item.task.creationTime,
                            state = TaskState.dependent,
                            generation = 1L,
                            taskJson = bdJson.encodeToString(item.task),
                            notificationConfigJson = item.notificationConfigJsonString,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            depRequiresStatus = item.startAfterRequires,
                            depMatchedAny = item.matchedAny,
                            createdAtMs = if (item.createdAtMillis > 0L) item.createdAtMillis else item.task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                    taskStore.setDependencies(item.task.taskId, item.remainingDependencyIds)
                }
            }

            // 3. SCHEDULED_TASKS
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.SCHEDULED_TASKS)) {
                val item = runCatching { bdJson.decodeFromString<ScheduledItem>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt scheduled_task $taskId: $it") }
                    .getOrNull() ?: continue
                if (!taskStore.hasTask(item.task.taskId)) {
                    val retryState = retryStates[item.task.taskId]
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = item.task.taskId,
                            group = item.task.group,
                            host = item.task.host(),
                            taskType = item.task.taskType,
                            parentTaskId = item.task.compositeParentId(),
                            priority = item.task.priority,
                            creationTime = item.task.creationTime,
                            state = TaskState.scheduled,
                            generation = 1L,
                            taskJson = bdJson.encodeToString(item.task),
                            notificationConfigJson = item.notificationConfigJsonString,
                            nextRunAtMs = item.earliestStartTimeMillis,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            createdAtMs = if (item.scheduledAtMillis > 0L) item.scheduledAtMillis else item.task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 4. RETRY_TASKS
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.RETRY_TASKS)) {
                val item = runCatching { bdJson.decodeFromString<RetryItem>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt retry_task $taskId: $it") }
                    .getOrNull() ?: continue
                if (!taskStore.hasTask(item.task.taskId)) {
                    val retryState = retryStates[item.task.taskId]
                    val resumeJson = item.resumeData?.let { bdJson.encodeToString(it) }
                        ?: resumeDataMap[item.task.taskId]?.second
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = item.task.taskId,
                            group = item.task.group,
                            host = item.task.host(),
                            taskType = item.task.taskType,
                            parentTaskId = item.task.compositeParentId(),
                            priority = item.task.priority,
                            creationTime = item.task.creationTime,
                            state = TaskState.retrying,
                            generation = 1L,
                            taskJson = bdJson.encodeToString(item.task),
                            notificationConfigJson = item.notificationConfigJsonString,
                            resumeDataJson = resumeJson,
                            nextRunAtMs = item.retryAtMillis,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            createdAtMs = if (item.scheduledAtMillis > 0L) item.scheduledAtMillis else item.task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 5. holding_queue
            for (item in hqStore.getByGroup(null)) {
                val decodedTask = runCatching { bdJson.decodeFromString<Task>(item.taskJson) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt holding_queue ${item.taskId}: $it") }
                    .getOrNull() ?: continue
                if (!taskStore.hasTask(item.taskId)) {
                    val retryState = retryStates[item.taskId]
                    val resumeJson = item.resumeDataJson ?: resumeDataMap[item.taskId]?.second
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = item.taskId,
                            group = item.group,
                            host = item.host,
                            taskType = decodedTask.taskType,
                            parentTaskId = decodedTask.compositeParentId(),
                            priority = item.priority,
                            creationTime = item.creationTime,
                            state = TaskState.queued,
                            generation = 1L,
                            taskJson = item.taskJson,
                            notificationConfigJson = item.notificationConfigJson,
                            resumeDataJson = resumeJson,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            createdAtMs = item.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 6. PAUSED_TASKS
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.PAUSED_TASKS)) {
                val task = runCatching { bdJson.decodeFromString<Task>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt paused_task $taskId: $it") }
                    .getOrNull() ?: continue
                if (!taskStore.hasTask(task.taskId)) {
                    val retryState = retryStates[task.taskId]
                    val resumeJson = resumeDataMap[task.taskId]?.second
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = task.taskId,
                            group = task.group,
                            host = task.host(),
                            taskType = task.taskType,
                            parentTaskId = task.compositeParentId(),
                            priority = task.priority,
                            creationTime = task.creationTime,
                            state = TaskState.paused,
                            generation = 1L,
                            taskJson = raw,
                            resumeDataJson = resumeJson,
                            canResume = resumeJson != null,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            createdAtMs = task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 7. TASKS (active WorkManager/UIDT tasks)
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.TASKS)) {
                val task = runCatching { bdJson.decodeFromString<Task>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt task $taskId: $it") }
                    .getOrNull() ?: continue
                if (!taskStore.hasTask(task.taskId)) {
                    val retryState = retryStates[task.taskId]
                    val resumeJson = resumeDataMap[task.taskId]?.second
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = task.taskId,
                            group = task.group,
                            host = task.host(),
                            taskType = task.taskType,
                            parentTaskId = task.compositeParentId(),
                            priority = task.priority,
                            creationTime = task.creationTime,
                            state = TaskState.running,
                            generation = 1L,
                            taskJson = raw,
                            resumeDataJson = resumeJson,
                            retryHighWaterBytes = retryState?.highWaterMarkBytes ?: 0L,
                            retryTotalUsed = retryState?.totalRetriesUsed ?: 0,
                            createdAtMs = task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 7b. Orphan RESUME_DATA (failed-but-resumable tasks or chunk resume data)
            for ((taskId, pair) in resumeDataMap) {
                val (resumeData, raw) = pair
                if (!includeLogicalTasks && resumeData.task.isLogicalTask()) {
                    continue
                }
                if (!taskStore.hasTask(resumeData.task.taskId)) {
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = resumeData.task.taskId,
                            group = resumeData.task.group,
                            host = resumeData.task.host(),
                            taskType = resumeData.task.taskType,
                            parentTaskId = resumeData.task.compositeParentId(),
                            priority = resumeData.task.priority,
                            creationTime = resumeData.task.creationTime,
                            state = TaskState.failedResumable,
                            generation = 1L,
                            taskJson = bdJson.encodeToString(resumeData.task),
                            resumeDataJson = raw,
                            canResume = true,
                            createdAtMs = resumeData.task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
            }

            // 8. RECENT_COMPLETIONS
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.RECENT_COMPLETIONS)) {
                val entry = runCatching { bdJson.decodeFromString<RecentCompletion>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt recent_completion $taskId: $it") }
                    .getOrNull() ?: continue
                taskStore.putRecentCompletion(
                    RecentCompletionRow(
                        taskId = entry.taskId,
                        statusOrdinal = entry.statusOrdinal,
                        finishedAtMs = entry.finishedAtMillis
                    )
                )
            }

            // 9. STATUS_UPDATES & PROGRESS_UPDATES -> undelivered_events
            for ((taskId, payload) in kvStore.getAll(NativeStoreNamespaces.STATUS_UPDATES)) {
                taskStore.putUndeliveredEvent(
                    TaskStoreConstants.EVENT_TYPE_STATUS,
                    taskId,
                    payload,
                    nowMs
                )
            }
            for ((taskId, payload) in kvStore.getAll(NativeStoreNamespaces.PROGRESS_UPDATES)) {
                taskStore.putUndeliveredEvent(
                    TaskStoreConstants.EVENT_TYPE_PROGRESS,
                    taskId,
                    payload,
                    nowMs
                )
            }

            // 10. NOTIFICATION_TAPS
            for ((key, raw) in kvStore.getAll(NativeStoreNamespaces.NOTIFICATION_TAPS)) {
                val tap = runCatching { bdJson.decodeFromString<StoredNotificationTap>(raw) }
                    .onFailure { Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt notification_tap $key: $it") }
                    .getOrNull() ?: continue
                taskStore.putNotificationTap(
                    StoredNotificationTapRow(
                        notificationId = tap.notificationId,
                        token = tap.token,
                        taskJson = tap.taskJson,
                        notificationConfigJson = tap.notificationConfigJson,
                        notificationType = tap.notificationTypeOrdinal,
                        updatedAtMs = tap.createdAtMillis
                    )
                )
            }

            taskStore.putSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2, "1", nowMs)
            true
        }
    }

    /**
     * Phase 3 idempotent migration: moves legacy [NativeStoreNamespaces.LOGICAL_TASKS] and any
     * skipped logical paused/resumable entries into `tasks.composite_state_json`.
     * Uses its own [TaskStoreConstants.SETTING_MIGRATED_LOGICAL_TASKS_V2] key so Phase 2
     * installations where `migrated_v1_to_v2` is already "1" are still migrated cleanly.
     */
    fun migrateLogicalTasksIfNeeded(
        kvStore: KeyValueStore,
        taskStore: TaskStore,
        nowMs: Long = System.currentTimeMillis()
    ): Boolean {
        if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_LOGICAL_TASKS_V2) == "1") {
            return false
        }
        return taskStore.inTransaction {
            if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_LOGICAL_TASKS_V2) == "1") {
                return@inTransaction false
            }

            val retryStates = HashMap<String, RetryProgressState>()
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.RETRY_STATE)) {
                runCatching { bdJson.decodeFromString<RetryProgressState>(raw) }
                    .onSuccess { retryStates[taskId] = it }
            }

            val resumeDataMap = HashMap<String, Pair<ResumeData, String>>()
            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.RESUME_DATA)) {
                runCatching { bdJson.decodeFromString<ResumeData>(raw) }
                    .onSuccess { resumeDataMap[taskId] = it to raw }
            }

            val storedLogical = kvStore.getAll(NativeStoreNamespaces.LOGICAL_TASKS)
            for ((taskId, raw) in storedLogical) {
                val record = runCatching { bdJson.decodeFromString<LogicalTaskRecord>(raw) }
                    .onFailure {
                        Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt logical_task $taskId: $it")
                    }
                    .getOrNull()
                if (record != null) {
                    val existing = taskStore.getTask(record.task.taskId)
                    if (existing == null || existing.compositeStateJson == null) {
                        val state = if (record.status == TaskStatus.paused) TaskState.paused else TaskState.running
                        val retryState = retryStates[record.task.taskId]
                        val canResume = existing?.canResume
                            ?: (resumeDataMap[record.task.taskId] != null || record.task.allowPause)
                        val resumeJson = existing?.resumeDataJson
                            ?: resumeDataMap[record.task.taskId]?.second
                            ?: if (state == TaskState.paused && canResume) {
                                bdJson.encodeToString(ResumeData(record.task, "", 0L, null))
                            } else {
                                null
                            }
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId = record.task.taskId,
                                group = record.task.group,
                                host = record.task.host(),
                                taskType = record.task.taskType,
                                parentTaskId = record.task.compositeParentId(),
                                priority = record.task.priority,
                                creationTime = record.task.creationTime,
                                state = state,
                                generation = (existing?.generation ?: 0L) + 1L,
                                taskJson = bdJson.encodeToString(record.task),
                                notificationConfigJson = record.notificationConfigJsonString ?: existing?.notificationConfigJson,
                                resumeDataJson = resumeJson,
                                canResume = if (state == TaskState.paused) canResume else existing?.canResume,
                                retryHighWaterBytes = retryState?.highWaterMarkBytes ?: existing?.retryHighWaterBytes ?: 0L,
                                retryTotalUsed = retryState?.totalRetriesUsed ?: existing?.retryTotalUsed ?: 0,
                                compositeStateJson = raw,
                                createdAtMs = existing?.createdAtMs ?: record.task.creationTime,
                                updatedAtMs = nowMs
                            )
                        )
                    }
                }
                kvStore.delete(NativeStoreNamespaces.LOGICAL_TASKS, taskId)
            }

            for ((taskId, raw) in kvStore.getAll(NativeStoreNamespaces.PAUSED_TASKS)) {
                val task = runCatching { bdJson.decodeFromString<Task>(raw) }.getOrNull() ?: continue
                if (!task.isLogicalTask()) continue
                if (!taskStore.hasTask(task.taskId)) {
                    val resumeJson = resumeDataMap[task.taskId]?.second
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId = task.taskId,
                            group = task.group,
                            host = task.host(),
                            taskType = task.taskType,
                            parentTaskId = task.compositeParentId(),
                            priority = task.priority,
                            creationTime = task.creationTime,
                            state = TaskState.paused,
                            generation = 1L,
                            taskJson = bdJson.encodeToString(task),
                            resumeDataJson = resumeJson,
                            canResume = resumeJson != null || task.allowPause,
                            createdAtMs = task.creationTime,
                            updatedAtMs = nowMs
                        )
                    )
                }
                kvStore.delete(NativeStoreNamespaces.PAUSED_TASKS, taskId)
            }

            taskStore.putSetting(TaskStoreConstants.SETTING_MIGRATED_LOGICAL_TASKS_V2, "1", nowMs)
            true
        }
    }

    /**
     * Phase 4 idempotent migration: moves any remaining [NativeStoreNamespaces.NOTIFICATION_TAPS]
     * entries into the normalized `notification_taps` table and clears the legacy namespace.
     */
    fun migrateNotificationTapsIfNeeded(
        kvStore: KeyValueStore,
        taskStore: TaskStore,
        nowMs: Long = System.currentTimeMillis()
    ): Boolean {
        if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_NOTIFICATION_TAPS_V2) == "1") {
            return false
        }
        return taskStore.inTransaction {
            if (taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_NOTIFICATION_TAPS_V2) == "1") {
                return@inTransaction false
            }
            for ((key, raw) in kvStore.getAll(NativeStoreNamespaces.NOTIFICATION_TAPS)) {
                val tap = runCatching { bdJson.decodeFromString<StoredNotificationTap>(raw) }
                    .onFailure {
                        Log.w(BDPlugin.TAG, "TaskStoreMigrator: skipping corrupt notification_tap $key: $it")
                    }
                    .getOrNull() ?: continue
                if (taskStore.getNotificationTap(tap.notificationId) == null) {
                    taskStore.putNotificationTap(
                        StoredNotificationTapRow(
                            notificationId = tap.notificationId,
                            token = tap.token,
                            taskJson = tap.taskJson,
                            notificationConfigJson = tap.notificationConfigJson,
                            notificationType = tap.notificationTypeOrdinal,
                            updatedAtMs = tap.createdAtMillis
                        )
                    )
                }
            }
            kvStore.clear(NativeStoreNamespaces.NOTIFICATION_TAPS)
            taskStore.putSetting(TaskStoreConstants.SETTING_MIGRATED_NOTIFICATION_TAPS_V2, "1", nowMs)
            true
        }
    }
}
