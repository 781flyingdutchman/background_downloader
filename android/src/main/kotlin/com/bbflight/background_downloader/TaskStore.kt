package com.bbflight.background_downloader

import android.content.ContentValues
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.util.Log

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

    override fun deleteUndeliveredEvent(
        eventType: String,
        taskId: String,
        maxUpdatedAtMs: Long?
    ): Boolean =
        synchronized(nativeStore.writeLock) {
            if (maxUpdatedAtMs != null) {
                nativeStore.writableDatabase.delete(
                    "undelivered_events",
                    "event_type = ? AND task_id = ? AND updated_at_ms <= ?",
                    arrayOf(eventType, taskId, maxUpdatedAtMs.toString())
                ) > 0
            } else {
                nativeStore.writableDatabase.delete(
                    "undelivered_events",
                    "event_type = ? AND task_id = ?",
                    arrayOf(eventType, taskId)
                ) > 0
            }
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
            val rowId = nativeStore.writableDatabase.insertWithOnConflict(
                "settings",
                null,
                values,
                SQLiteDatabase.CONFLICT_REPLACE
            )
            if (rowId == -1L) {
                throw IllegalStateException("Failed to write setting $key")
            }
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
            val rowId = nativeStore.writableDatabase.insertWithOnConflict(
                "task_records",
                null,
                values,
                SQLiteDatabase.CONFLICT_REPLACE
            )
            if (rowId == -1L) {
                throw IllegalStateException("Failed to upsert task_record for ${row.taskId}")
            }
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
