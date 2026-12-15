package com.bbflight.background_downloader

import android.util.Log
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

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
