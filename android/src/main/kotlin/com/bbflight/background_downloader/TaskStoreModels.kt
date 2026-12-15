package com.bbflight.background_downloader

import android.content.Context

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
