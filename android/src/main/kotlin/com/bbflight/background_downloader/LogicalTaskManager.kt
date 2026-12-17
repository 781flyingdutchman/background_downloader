package com.bbflight.background_downloader

import android.content.Context
import android.util.Log
import androidx.core.content.edit
import androidx.preference.PreferenceManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

@OptIn(InternalSerializationApi::class)
@Serializable
data class LogicalHandlerRegistration(
    val rawHandle: Long,
    val registerPlugins: Boolean = false
)

@OptIn(InternalSerializationApi::class)
@Serializable
data class LogicalSubTaskRequestPayload(
    val task: Task,
    val progressWeight: Double? = null,
    val delayMillis: Long? = null,
    val resumeData: ResumeData? = null
)

@OptIn(InternalSerializationApi::class)
@Serializable
data class LogicalTaskEventPayload(
    val protocol: String,
    val handlerRawHandle: Long,
    val eventType: Int,
    val logicalTask: Task,
    val state: JsonObject = JsonObject(emptyMap()),
    val activeSubTaskIds: List<String> = emptyList(),
    val workingDirectoryRelativePath: String,
    val baseDirectories: Map<String, String> = emptyMap(),
    val subTaskStatusUpdate: TaskStatusUpdate? = null,
    val subTaskResumeData: ResumeData? = null
)

@OptIn(InternalSerializationApi::class)
@Serializable
data class LogicalTaskResponsePayload(
    val tasksToEnqueue: List<LogicalSubTaskRequestPayload>? = null,
    val taskIdsToPause: List<String>? = null,
    val taskIdsToResume: List<String>? = null,
    val taskIdsToCancel: List<String>? = null,
    val pauseAllSubTasks: Boolean = false,
    val resumeAllSubTasks: Boolean = false,
    val cancelAllSubTasks: Boolean = false,
    val status: Int? = null,
    val statusUpdate: TaskStatusUpdate? = null,
    val progress: Double? = null,
    val expectedFileSize: Long? = null,
    val networkSpeed: Double? = null,
    val timeRemainingMillis: Long? = null,
    val canResume: Boolean? = null,
    val updatedState: JsonObject? = null,
    val error: TaskException? = null
)

@OptIn(InternalSerializationApi::class)
@Serializable
data class LogicalTaskRecord(
    var task: Task,
    val workingDirectoryRelativePath: String,
    var notificationConfigJsonString: String? = null,
    var state: JsonObject = JsonObject(emptyMap()),
    var status: TaskStatus = TaskStatus.enqueued,
    var baseProgress: Double = 0.0,
    val subTaskWeights: MutableMap<String, Double> = mutableMapOf(),
    val activeSubTaskIds: MutableSet<String> = mutableSetOf(),
    val pausedSubTaskIds: MutableSet<String> = mutableSetOf(),
    val subTasksById: MutableMap<String, Task> = mutableMapOf(),
    val savedSubTaskResumeData: MutableMap<String, ResumeData> = mutableMapOf()
)

private class LogicalNotificationContext(
    override val appContext: Context,
    override var task: Task,
    override var notificationConfig: NotificationConfig?,
    override var notificationConfigJsonString: String?,
    override var notificationProgress: Double = 2.0,
    override var networkSpeed: Double = -1.0
) : TaskJobContext {
    override var notificationId: Int = task.taskId.hashCode()
    override var taskCanResume: Boolean = task.allowPause
    override val isTaskStopped: Boolean = false
    override val runId: String? = null
    override var runInForeground: Boolean = false
    override val isActive: Boolean = true

    override suspend fun setForegroundNotification(
        notificationId: Int,
        notification: android.app.Notification,
        notificationType: Int
    ) {
    }

    override fun getInputLong(key: String, defaultValue: Long): Long = defaultValue
    override fun getInputString(key: String): String? = null

    override suspend fun updateNotification(
        task: Task,
        status: TaskStatus,
        progress: Double,
        timeRemaining: Long
    ) {
        NotificationService.updateNotification(this, status, progress, timeRemaining)
    }

    override fun updateEstimatedNetworkBytes(downloadBytes: Long, uploadBytes: Long) {}
}

/**
 * Manages [LogicalTask] lifecycle, persistence, per-task serialization,
 * weighted progress aggregation, and sub-task auto-retry on Android.
 */
object LogicalTaskManager {
    private const val TAG = "LogicalTaskManager"
    private const val LOGICAL_TASKS_SUBDIR = "background_downloader/logical_tasks"
    private const val EVENT_START = 0
    private const val EVENT_PAUSE = 1
    private const val EVENT_RESUME = 2
    private const val EVENT_CANCEL = 3
    private const val EVENT_SUBTASK_STATUS_UPDATE = 4
    private const val EVENT_SUBTASK_RESUME_DATA = 5

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val handlersLock = Any()
    private val taskMutexes = ConcurrentHashMap<String, Mutex>()
    private val activeRecords = ConcurrentHashMap<String, LogicalTaskRecord>()
    private val inMemorySubTaskProgress = ConcurrentHashMap<String, ConcurrentHashMap<String, Double>>()
    private val lastProgressEmitTime = ConcurrentHashMap<String, Long>()
    private val lastProgressEmitValue = ConcurrentHashMap<String, Double>()
    private val pendingDelayJobs = ConcurrentHashMap<String, ConcurrentHashMap<String, Job>>()
    private val suppressedSubTaskCancelIds: MutableSet<String> = ConcurrentHashMap.newKeySet()

    private fun mutexFor(taskId: String): Mutex =
        taskMutexes.getOrPut(taskId) { Mutex() }

    /** Register a [LogicalTaskHandler] for [protocol] */
    fun registerHandler(
        context: Context,
        protocol: String,
        rawHandle: Long,
        registerPlugins: Boolean
    ): Boolean {
        val appContext = context.applicationContext ?: context
        synchronized(handlersLock) {
            val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
            val handlers = loadHandlersLocked(prefs).toMutableMap()
            handlers[protocol] = LogicalHandlerRegistration(rawHandle, registerPlugins)
            return prefs.edit().putString(
                BDPlugin.keyLogicalTaskHandlers,
                bdJson.encodeToString(handlers)
            ).commit()
        }
    }

    /** Unregister the [LogicalTaskHandler] for [protocol] */
    fun unregisterHandler(context: Context, protocol: String): Boolean {
        val appContext = context.applicationContext ?: context
        synchronized(handlersLock) {
            val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
            val handlers = loadHandlersLocked(prefs).toMutableMap()
            handlers.remove(protocol)
            return prefs.edit().putString(
                BDPlugin.keyLogicalTaskHandlers,
                bdJson.encodeToString(handlers)
            ).commit()
        }
    }

    private fun getHandlerRegistration(
        context: Context,
        protocol: String
    ): LogicalHandlerRegistration? {
        val appContext = context.applicationContext ?: context
        synchronized(handlersLock) {
            val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
            return loadHandlersLocked(prefs)[protocol]
        }
    }

    private fun loadHandlersLocked(prefs: android.content.SharedPreferences): Map<String, LogicalHandlerRegistration> {
        val raw = prefs.getString(BDPlugin.keyLogicalTaskHandlers, null) ?: return emptyMap()
        return try {
            bdJson.decodeFromString<Map<String, LogicalHandlerRegistration>>(raw)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to decode logical task handlers: $e")
            emptyMap()
        }
    }

    /** Returns true if [taskId] is an active or paused [LogicalTask] */
    suspend fun hasTask(context: Context, taskId: String): Boolean {
        return getOrLoadRecord(context, taskId) != null
    }

    /** Returns the [Task] for [taskId], or null */
    suspend fun taskForId(context: Context, taskId: String): Task? {
        return getOrLoadRecord(context, taskId)?.task
    }

    /** Returns all active/paused [LogicalTask]s, optionally filtered by [group] */
    suspend fun allTasks(context: Context, group: String?): List<Task> {
        val appContext = context.applicationContext ?: context
        val records = loadAllPersistedRecords(appContext)
        return records.map { it.task }.filter { group == null || it.group == group }
    }

    /** Returns true if a handler is registered for [protocol] */
    fun hasHandler(context: Context, protocol: String): Boolean =
        getHandlerRegistration(context, protocol) != null

    /** Enqueues a [LogicalTask] */
    suspend fun enqueue(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?,
        plugin: BDPlugin? = null,
        skipEnqueuedStatusUpdate: Boolean = false
    ): Boolean {
        val appContext = context.applicationContext ?: context
        val protocol = task.protocol
        if (protocol.isNullOrEmpty()) {
            Log.w(TAG, "LogicalTask ${task.taskId} has empty protocol")
            return false
        }
        val registration = getHandlerRegistration(appContext, protocol)
        if (registration == null) {
            Log.w(TAG, "No LogicalTaskHandler registered for protocol $protocol")
            return false
        }
        val bgChannel = BDPlugin.backgroundChannel(plugin)
        if (bgChannel != null) {
            BDPlugin.bgChannelByTaskId[task.taskId] = bgChannel
        }
        if (notificationConfigJsonString != null) {
            BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
        }
        val safeId = sanitizeTaskId(task.taskId)
        val relWorkDir = "$LOGICAL_TASKS_SUBDIR/$safeId/work"
        withContext(Dispatchers.IO) {
            baseDirPath(appContext, BaseDirectory.applicationSupport)?.let { appSupport ->
                File(appSupport, relWorkDir).mkdirs()
            }
        }
        val record = LogicalTaskRecord(
            task = task,
            workingDirectoryRelativePath = relWorkDir,
            notificationConfigJsonString = notificationConfigJsonString,
            status = TaskStatus.enqueued
        )
        activeRecords[task.taskId] = record
        persistRecord(appContext, record)

        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        if (!skipEnqueuedStatusUpdate) {
            TaskRunner.processStatusUpdate(record.task, TaskStatus.enqueued, prefs, context = appContext)
            NotificationService.registerEnqueue(
                EnqueueItem(
                    context = appContext,
                    task = record.task,
                    notificationConfigJsonString = notificationConfigJsonString
                ),
                success = true
            )
        }
        if (record.task.allowPause) {
            TaskRunner.processCanResume(record.task, true)
        }

        mutexFor(task.taskId).withLock {
            val current = getOrLoadRecord(appContext, task.taskId) ?: return@withLock
            if (current.status.isFinalState()) return@withLock
            current.status = TaskStatus.running
            persistRecord(appContext, current)
            TaskRunner.processStatusUpdate(current.task, TaskStatus.running, prefs, context = appContext)
            updateParentNotification(appContext, current, TaskStatus.running, current.baseProgress)
            dispatchAndProcess(appContext, current, registration, EVENT_START)
        }
        return true
    }

    /** Pauses a [LogicalTask] */
    suspend fun pause(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext ?: context
        return mutexFor(taskId).withLock {
            val record = getOrLoadRecord(appContext, taskId) ?: return@withLock false
            if (!record.task.allowPause || record.status.isFinalState()) {
                return@withLock false
            }
            val protocol = record.task.protocol ?: return@withLock false
            val registration = getHandlerRegistration(appContext, protocol) ?: return@withLock false
            dispatchAndProcess(appContext, record, registration, EVENT_PAUSE)
            true
        }
    }

    /** Resumes a paused [LogicalTask] */
    suspend fun resume(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?,
        plugin: BDPlugin? = null
    ): Boolean {
        val appContext = context.applicationContext ?: context
        val bgChannel = BDPlugin.backgroundChannel(plugin)
        if (bgChannel != null) {
            BDPlugin.bgChannelByTaskId[task.taskId] = bgChannel
        }
        if (notificationConfigJsonString != null) {
            BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
        }
        return mutexFor(task.taskId).withLock {
            val record = getOrLoadRecord(appContext, task.taskId) ?: return@withLock false
            if (record.status.isFinalState()) return@withLock false
            record.task = task
            if (notificationConfigJsonString != null) {
                record.notificationConfigJsonString = notificationConfigJsonString
            }
            val protocol = record.task.protocol ?: return@withLock false
            val registration = getHandlerRegistration(appContext, protocol) ?: return@withLock false
            dispatchAndProcess(appContext, record, registration, EVENT_RESUME)
            true
        }
    }

    /** Cancels a [LogicalTask] */
    suspend fun cancel(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext ?: context
        return mutexFor(taskId).withLock {
            val record = getOrLoadRecord(appContext, taskId) ?: return@withLock false
            cancelPendingDelayJobs(taskId)
            val protocol = record.task.protocol
            val registration = if (protocol != null) getHandlerRegistration(appContext, protocol) else null
            if (registration != null) {
                dispatchAndProcess(appContext, record, registration, EVENT_CANCEL)
            } else {
                finalizeRecord(
                    appContext,
                    record,
                    TaskStatusUpdate(
                        task = record.task,
                        taskStatus = TaskStatus.canceled,
                        exception = null,
                        responseBody = null,
                        responseStatusCode = null,
                        responseHeaders = null,
                        mimeType = null,
                        charSet = null
                    )
                )
            }
            true
        }
    }

    /** Cancels all active/paused [LogicalTask]s in [group] */
    suspend fun reset(context: Context, group: String): Int {
        val appContext = context.applicationContext ?: context
        val matchingIds = allTasks(appContext, group).map { it.taskId }
        var count = 0
        for (id in matchingIds) {
            if (cancel(appContext, id)) {
                count++
            }
        }
        return count
    }

    /** Handles a sub-task status update intercepted from [TaskRunner.processStatusUpdate] */
    suspend fun onSubTaskStatusUpdate(context: Context, statusUpdate: TaskStatusUpdate) {
        val appContext = context.applicationContext ?: context
        val subTask = statusUpdate.task
        val parentId = subTask.logicalParentId() ?: return
        if (statusUpdate.taskStatus == TaskStatus.canceled &&
            suppressedSubTaskCancelIds.contains(subTask.taskId)
        ) {
            return
        }
        mutexFor(parentId).withLock {
            val record = getOrLoadRecord(appContext, parentId) ?: return@withLock
            if (record.status.isFinalState()) return@withLock
            val subId = subTask.taskId
            val status = statusUpdate.taskStatus

            // Native auto-retry for failed sub-tasks with retries remaining
            if (status == TaskStatus.failed &&
                subTask.retriesRemaining > 0 &&
                record.status != TaskStatus.paused
            ) {
                val nextRetriesRemaining = subTask.retriesRemaining - 1
                val retryTask = subTask.copyWith(retriesRemaining = nextRetriesRemaining)
                record.subTasksById[subId] = retryTask
                inMemorySubTaskProgress[parentId]?.set(subId, 0.0)
                val shift = min(max(0, subTask.retries - nextRetriesRemaining - 1), 8)
                val delayMs = (2L shl shift) * 1000L
                persistRecord(appContext, record)
                val savedResume = record.savedSubTaskResumeData.remove(subId)
                scheduleSubTaskEnqueue(appContext, record, retryTask, delayMs, savedResume)
                return@withLock
            }

            if (record.status == TaskStatus.paused &&
                (status == TaskStatus.paused || status == TaskStatus.canceled)
            ) {
                cancelPendingDelayJob(parentId, subId)
                if (status == TaskStatus.paused) {
                    record.activeSubTaskIds.remove(subId)
                    record.pausedSubTaskIds.add(subId)
                    record.subTasksById[subId] = subTask
                    persistRecord(appContext, record)
                }
                return@withLock
            }

            if (status.isFinalState()) {
                cancelPendingDelayJob(parentId, subId)
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.remove(subId)
                inMemorySubTaskProgress[parentId]?.remove(subId)
                record.subTasksById.remove(subId)
                val weight = record.subTaskWeights.remove(subId)
                if (status == TaskStatus.complete && weight != null) {
                    record.baseProgress = min(0.999, max(0.0, record.baseProgress + weight))
                }
                if (status == TaskStatus.complete) {
                    record.savedSubTaskResumeData.remove(subId)
                }
            } else if (status == TaskStatus.paused) {
                cancelPendingDelayJob(parentId, subId)
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.add(subId)
                record.subTasksById[subId] = subTask
            } else {
                // Ignore enqueued/running/waitingToRetry
                return@withLock
            }

            val protocol = record.task.protocol ?: return@withLock
            val registration = getHandlerRegistration(appContext, protocol)
            if (registration == null) {
                finalizeRecord(
                    appContext,
                    record,
                    TaskStatusUpdate(
                        task = record.task,
                        taskStatus = TaskStatus.failed,
                        exception = TaskException(
                            ExceptionType.general,
                            description = "Missing LogicalTaskHandler for protocol $protocol"
                        ),
                        responseBody = null,
                        responseStatusCode = null,
                        responseHeaders = null,
                        mimeType = null,
                        charSet = null
                    )
                )
                return@withLock
            }
            dispatchAndProcess(
                appContext,
                record,
                registration,
                EVENT_SUBTASK_STATUS_UPDATE,
                subTaskStatusUpdate = statusUpdate
            )
        }
    }

    /** Handles weighted progress aggregation in-process without waking Dart */
    suspend fun onSubTaskProgressUpdate(
        context: Context,
        subTask: Task,
        progress: Double,
        expectedFileSize: Long = -1L,
        downloadSpeed: Double = -1.0,
        timeRemaining: Long = -1000L
    ) {
        val appContext = context.applicationContext ?: context
        val subOpts = subTask.options?.subTaskOptions ?: return
        val parentId = subOpts.parentTaskId
        val record = getOrLoadRecord(appContext, parentId) ?: return
        if (record.status.isFinalState() || record.status == TaskStatus.paused) return
        if (progress < 0.0 || progress > 1.0) return
        val weight = subOpts.progressWeight ?: record.subTaskWeights[subTask.taskId] ?: return

        val progressMap = inMemorySubTaskProgress.getOrPut(parentId) { ConcurrentHashMap() }
        progressMap[subTask.taskId] = progress

        var weightedSum = 0.0
        for ((id, p) in progressMap) {
            val w = record.subTaskWeights[id] ?: if (id == subTask.taskId) weight else 0.0
            weightedSum += w * p
        }
        val total = min(0.999, max(0.0, record.baseProgress + weightedSum))
        val now = System.currentTimeMillis()
        val lastTime = lastProgressEmitTime[parentId] ?: 0L
        val lastVal = lastProgressEmitValue[parentId] ?: -1.0
        val delta = abs(total - lastVal)
        if (delta >= 0.02 || (now - lastTime >= 500L && delta >= 0.005)) {
            lastProgressEmitTime[parentId] = now
            lastProgressEmitValue[parentId] = total
            val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
            TaskRunner.processProgressUpdate(
                record.task,
                total,
                prefs,
                expectedFileSize,
                downloadSpeed,
                timeRemaining,
                context = appContext
            )
            updateParentNotification(appContext, record, TaskStatus.running, total, timeRemaining)
        }
    }

    /** Handles sub-task [ResumeData] and forwards to the handler */
    suspend fun onSubTaskResumeData(context: Context, resumeData: ResumeData) {
        val appContext = context.applicationContext ?: context
        val parentId = resumeData.task.logicalParentId() ?: return
        mutexFor(parentId).withLock {
            val record = getOrLoadRecord(appContext, parentId) ?: return@withLock
            if (record.status.isFinalState()) return@withLock
            record.savedSubTaskResumeData[resumeData.task.taskId] = resumeData
            persistRecord(appContext, record)
            if (record.status == TaskStatus.paused) return@withLock
            val protocol = record.task.protocol ?: return@withLock
            val registration = getHandlerRegistration(appContext, protocol) ?: return@withLock
            dispatchAndProcess(
                appContext,
                record,
                registration,
                EVENT_SUBTASK_RESUME_DATA,
                subTaskResumeData = resumeData
            )
        }
    }

    private suspend fun dispatchAndProcess(
        context: Context,
        record: LogicalTaskRecord,
        registration: LogicalHandlerRegistration,
        eventType: Int,
        subTaskStatusUpdate: TaskStatusUpdate? = null,
        subTaskResumeData: ResumeData? = null
    ) {
        val baseDirs = resolveBaseDirectories(context)
        val payload = LogicalTaskEventPayload(
            protocol = record.task.protocol ?: "",
            handlerRawHandle = registration.rawHandle,
            eventType = eventType,
            logicalTask = record.task,
            state = record.state,
            activeSubTaskIds = record.activeSubTaskIds.toList(),
            workingDirectoryRelativePath = record.workingDirectoryRelativePath,
            baseDirectories = baseDirs,
            subTaskStatusUpdate = subTaskStatusUpdate,
            subTaskResumeData = subTaskResumeData
        )
        val eventJson = bdJson.encodeToString(payload)
        val responseJson = Callbacks.invokeLogicalTaskEvent(
            context = context,
            eventJson = eventJson,
            registerPlugins = registration.registerPlugins
        )
        if (responseJson == null) {
            Log.e(TAG, "Failed to invoke LogicalTaskHandler for taskId ${record.task.taskId}")
            finalizeRecord(
                context,
                record,
                TaskStatusUpdate(
                    task = record.task,
                    taskStatus = TaskStatus.failed,
                    exception = TaskException(
                        ExceptionType.general,
                        description = "LogicalTaskHandler callback failed or timed out"
                    ),
                    responseBody = null,
                    responseStatusCode = null,
                    responseHeaders = null,
                    mimeType = null,
                    charSet = null
                )
            )
            return
        }
        val response = try {
            bdJson.decodeFromString<LogicalTaskResponsePayload>(responseJson)
        } catch (e: Exception) {
            Log.e(TAG, "Failed to decode LogicalTaskResponse for taskId ${record.task.taskId}: $e")
            finalizeRecord(
                context,
                record,
                TaskStatusUpdate(
                    task = record.task,
                    taskStatus = TaskStatus.failed,
                    exception = TaskException(
                        ExceptionType.general,
                        description = "Invalid LogicalTaskResponse JSON: $e"
                    ),
                    responseBody = null,
                    responseStatusCode = null,
                    responseHeaders = null,
                    mimeType = null,
                    charSet = null
                )
            )
            return
        }
        executeResponse(context, record, response)
    }

    private suspend fun executeResponse(
        context: Context,
        record: LogicalTaskRecord,
        response: LogicalTaskResponsePayload
    ) {
        val prefs = PreferenceManager.getDefaultSharedPreferences(context)
        if (response.updatedState != null) {
            record.state = response.updatedState
        }

        if (response.cancelAllSubTasks) {
            cancelPendingDelayJobs(record.task.taskId)
            val toCancel = (record.activeSubTaskIds + record.pausedSubTaskIds).toList()
            record.activeSubTaskIds.clear()
            record.pausedSubTaskIds.clear()
            record.subTaskWeights.clear()
            inMemorySubTaskProgress[record.task.taskId]?.clear()
            record.subTasksById.clear()
            if (toCancel.isNotEmpty()) {
                suppressedSubTaskCancelIds.addAll(toCancel)
                BDPlugin.cancelTasksWithIds(context, toCancel)
            }
        } else if (!response.taskIdsToCancel.isNullOrEmpty()) {
            val ownedCancelIds = response.taskIdsToCancel.filter { subId ->
                subId != record.task.taskId &&
                    (record.activeSubTaskIds.contains(subId) ||
                        record.pausedSubTaskIds.contains(subId) ||
                        record.subTasksById.containsKey(subId))
            }
            for (subId in ownedCancelIds) {
                cancelPendingDelayJob(record.task.taskId, subId)
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.remove(subId)
                record.subTaskWeights.remove(subId)
                inMemorySubTaskProgress[record.task.taskId]?.remove(subId)
                record.subTasksById.remove(subId)
            }
            if (ownedCancelIds.isNotEmpty()) {
                suppressedSubTaskCancelIds.addAll(ownedCancelIds)
                BDPlugin.cancelTasksWithIds(context, ownedCancelIds)
            }
        }

        if (response.pauseAllSubTasks) {
            val activeIds = record.activeSubTaskIds.toList()
            for (subId in activeIds) {
                cancelPendingDelayJob(record.task.taskId, subId)
                TaskCoordinator.pause(context, subId)
            }
        } else if (!response.taskIdsToPause.isNullOrEmpty()) {
            val ownedPauseIds = response.taskIdsToPause.filter { subId ->
                subId != record.task.taskId &&
                    (record.activeSubTaskIds.contains(subId) ||
                        record.subTasksById.containsKey(subId))
            }
            for (subId in ownedPauseIds) {
                cancelPendingDelayJob(record.task.taskId, subId)
                TaskCoordinator.pause(context, subId)
            }
        }

        val idsToResume = if (response.resumeAllSubTasks) {
            record.pausedSubTaskIds.toList()
        } else {
            response.taskIdsToResume ?: emptyList()
        }
        for (subId in idsToResume) {
            if (!record.pausedSubTaskIds.remove(subId)) continue
            val subTask = record.subTasksById[subId] ?: continue
            record.activeSubTaskIds.add(subId)
            val savedResume = record.savedSubTaskResumeData.remove(subId)
            scheduleSubTaskEnqueue(context, record, subTask, 0L, savedResume)
        }

        response.tasksToEnqueue?.forEach { req ->
            if (req.task.isLogicalTask()) {
                Log.w(TAG, "Ignoring nested LogicalTask ${req.task.taskId}")
                return@forEach
            }
            val subOpts = SubTaskOptions(
                parentTaskId = record.task.taskId,
                progressWeight = req.progressWeight
            )
            val stampedOptions = (req.task.options ?: TaskOptions()).withSubTaskOptions(subOpts)
            val subTask = req.task.copyWith(options = stampedOptions)
            val subId = subTask.taskId
            record.activeSubTaskIds.add(subId)
            record.subTasksById[subId] = subTask
            if (req.progressWeight != null) {
                record.subTaskWeights[subId] = req.progressWeight
            }
            val resumeData = req.resumeData ?: record.savedSubTaskResumeData.remove(subId)
            scheduleSubTaskEnqueue(context, record, subTask, req.delayMillis ?: 0L, resumeData)
        }

        if (response.canResume != null) {
            TaskRunner.processCanResume(record.task, response.canResume)
        }

        if (response.progress != null) {
            val p = min(1.0, max(0.0, response.progress))
            record.baseProgress = p
            lastProgressEmitValue[record.task.taskId] = p
            lastProgressEmitTime[record.task.taskId] = System.currentTimeMillis()
            TaskRunner.processProgressUpdate(
                record.task,
                p,
                prefs,
                response.expectedFileSize ?: -1L,
                response.networkSpeed ?: -1.0,
                response.timeRemainingMillis ?: -1000L,
                context = context
            )
            updateParentNotification(
                context,
                record,
                TaskStatus.running,
                p,
                response.timeRemainingMillis ?: -1000L
            )
        }

        val targetStatus = response.statusUpdate?.taskStatus
            ?: response.status?.let { TaskStatus.entries[it] }
        if (targetStatus != null) {
            val previousStatus = record.status
            val statusUpdate = response.statusUpdate ?: TaskStatusUpdate(
                task = record.task,
                taskStatus = targetStatus,
                exception = null,
                responseBody = null,
                responseStatusCode = null,
                responseHeaders = null,
                mimeType = null,
                charSet = null
            )
            record.status = targetStatus
            if (targetStatus.isFinalState()) {
                finalizeRecord(
                    context,
                    record,
                    statusUpdate,
                    emitProgressSentinel = response.progress == null
                )
                return
            } else {
                val shouldEmitStatus = !(targetStatus == TaskStatus.running &&
                    previousStatus == TaskStatus.running &&
                    response.statusUpdate == null)
                if (targetStatus == TaskStatus.paused) {
                    TaskRunner.processProgressUpdate(record.task, -5.0, prefs, context = context)
                    updateParentNotification(context, record, TaskStatus.paused, record.baseProgress)
                } else if (targetStatus == TaskStatus.running &&
                    response.progress == null &&
                    shouldEmitStatus
                ) {
                    TaskRunner.processProgressUpdate(record.task, record.baseProgress, prefs, context = context)
                    updateParentNotification(context, record, TaskStatus.running, record.baseProgress)
                }
                if (shouldEmitStatus) {
                    TaskRunner.processStatusUpdate(
                        record.task,
                        statusUpdate.taskStatus,
                        prefs,
                        taskException = statusUpdate.exception,
                        responseBody = statusUpdate.responseBody,
                        responseHeaders = statusUpdate.responseHeaders,
                        responseStatusCode = statusUpdate.responseStatusCode,
                        mimeType = statusUpdate.mimeType,
                        charSet = statusUpdate.charSet,
                        context = context
                    )
                }
            }
        }

        persistRecord(context, record)

        if (!record.status.isFinalState() &&
            record.status != TaskStatus.paused &&
            record.activeSubTaskIds.isEmpty()
        ) {
            Log.w(
                TAG,
                "LogicalTask ${record.task.taskId} (${record.task.protocol}) has no active sub-tasks " +
                    "and is not paused or final"
            )
        }
    }

    internal data class ParentNotificationSnapshot(
        val parentTask: Task,
        val progress: Double
    )

    private fun resolveParentConfigJson(record: LogicalTaskRecord): String? =
        record.notificationConfigJsonString
            ?: BDPlugin.notificationConfigJsonStrings[record.task.taskId]

    /**
     * Returns the parent [NotificationConfig] JSON string to forward to [subTask]
     * so download/upload sub-tasks qualify for foreground/UIDT execution on Android,
     * or null for control [DataTask]s or parents without a `running` notification.
     */
    internal fun resolveSubTaskNotificationConfigJson(
        record: LogicalTaskRecord,
        subTask: Task
    ): String? {
        if (!subTask.isDownloadTask() && !subTask.isUploadTask()) {
            return null
        }
        val configJson = resolveParentConfigJson(record) ?: return null
        val config = runCatching {
            bdJson.decodeFromString<NotificationConfig>(configJson)
        }.getOrNull() ?: return null
        return if (config.running != null) configJson else null
    }

    /**
     * Returns the latest parent [Task] and aggregate progress for rendering a
     * foreground/UIDT notification owned by [parentTaskId], falling back to [TaskStore]
     * after process restarts before in-memory state is rehydrated.
     */
    internal fun getParentNotificationSnapshot(
        context: Context,
        parentTaskId: String
    ): ParentNotificationSnapshot? {
        activeRecords[parentTaskId]?.let { record ->
            val progress = lastProgressEmitValue[parentTaskId] ?: record.baseProgress
            return ParentNotificationSnapshot(record.task, progress)
        }
        val stored = TaskStoreProvider.getInstance(context).getTask(parentTaskId) ?: return null
        val parentTask = runCatching { bdJson.decodeFromString<Task>(stored.taskJson) }.getOrNull()
            ?: return null
        val restoredProgress = runCatching {
            stored.compositeStateJson?.let { bdJson.decodeFromString<LogicalTaskRecord>(it).baseProgress }
        }.getOrNull() ?: 2.0
        return ParentNotificationSnapshot(parentTask, restoredProgress)
    }

    private suspend fun scheduleSubTaskEnqueue(
        context: Context,
        record: LogicalTaskRecord,
        subTask: Task,
        delayMillis: Long,
        resumeData: ResumeData?
    ) {
        suppressedSubTaskCancelIds.remove(subTask.taskId)
        if (delayMillis <= 0L) {
            TaskCoordinator.submit(
                context = context,
                task = subTask,
                notificationConfigJsonString = resolveSubTaskNotificationConfigJson(record, subTask),
                resumeData = resumeData,
                isResume = resumeData != null,
                bypassHoldingQueue = false,
                bypassGates = true,
                skipEnqueuedStatusUpdate = true
            )
            return
        }
        val parentId = record.task.taskId
        val subId = subTask.taskId
        val jobsForParent = pendingDelayJobs.getOrPut(parentId) { ConcurrentHashMap() }
        jobsForParent[subId]?.cancel()
        jobsForParent[subId] = scope.launch {
            delay(delayMillis)
            mutexFor(parentId).withLock {
                jobsForParent.remove(subId)
                val current = getOrLoadRecord(context, parentId) ?: return@withLock
                if (current.status.isFinalState() ||
                    current.status == TaskStatus.paused ||
                    !current.activeSubTaskIds.contains(subId)
                ) {
                    return@withLock
                }
                TaskCoordinator.submit(
                    context = context,
                    task = subTask,
                    notificationConfigJsonString = resolveSubTaskNotificationConfigJson(current, subTask),
                    resumeData = resumeData,
                    isResume = resumeData != null,
                    bypassHoldingQueue = false,
                    bypassGates = true,
                    skipEnqueuedStatusUpdate = true
                )
            }
        }
    }

    private suspend fun finalizeRecord(
        context: Context,
        record: LogicalTaskRecord,
        finalUpdate: TaskStatusUpdate,
        emitProgressSentinel: Boolean = true
    ) {
        val taskId = record.task.taskId
        cancelPendingDelayJobs(taskId)
        val remaining = (record.activeSubTaskIds + record.pausedSubTaskIds).toList()
        record.activeSubTaskIds.clear()
        record.pausedSubTaskIds.clear()
        if (remaining.isNotEmpty()) {
            suppressedSubTaskCancelIds.addAll(remaining)
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(context)
        if (emitProgressSentinel) {
            val sentinel = when (finalUpdate.taskStatus) {
                TaskStatus.complete -> 1.0
                TaskStatus.failed -> -1.0
                TaskStatus.canceled -> -2.0
                TaskStatus.notFound -> -3.0
                TaskStatus.paused -> -5.0
                else -> null
            }
            if (sentinel != null) {
                TaskRunner.processProgressUpdate(record.task, sentinel, prefs, context = context)
            }
        }
        updateParentNotification(context, record, finalUpdate.taskStatus, record.baseProgress)
        activeRecords.remove(taskId)
        inMemorySubTaskProgress.remove(taskId)
        lastProgressEmitTime.remove(taskId)
        lastProgressEmitValue.remove(taskId)
        BDPlugin.notificationConfigJsonStrings.remove(taskId)
        deleteRecordDirectory(context, taskId)
        TaskRunner.processStatusUpdate(
            record.task,
            finalUpdate.taskStatus,
            prefs,
            taskException = finalUpdate.exception,
            responseBody = finalUpdate.responseBody,
            responseHeaders = finalUpdate.responseHeaders,
            responseStatusCode = finalUpdate.responseStatusCode,
            mimeType = finalUpdate.mimeType,
            charSet = finalUpdate.charSet,
            context = context
        )
        if (remaining.isNotEmpty()) {
            val appCtx = context.applicationContext ?: context
            scope.launch {
                BDPlugin.cancelTasksWithIds(appCtx, remaining)
            }
        }
    }

    private suspend fun updateParentNotification(
        context: Context,
        record: LogicalTaskRecord,
        status: TaskStatus,
        progress: Double,
        timeRemaining: Long = -1000L
    ) {
        val configJson = resolveParentConfigJson(record) ?: return
        val config = try {
            bdJson.decodeFromString<NotificationConfig>(configJson)
        } catch (_: Exception) {
            return
        }
        val notificationContext = LogicalNotificationContext(
            appContext = context,
            task = record.task,
            notificationConfig = config,
            notificationConfigJsonString = configJson,
            notificationProgress = progress
        )
        NotificationService.updateNotification(notificationContext, status, progress, timeRemaining)
    }

    private fun cancelPendingDelayJob(parentId: String, subId: String) {
        pendingDelayJobs[parentId]?.remove(subId)?.cancel()
    }

    private fun cancelPendingDelayJobs(parentId: String) {
        pendingDelayJobs.remove(parentId)?.values?.forEach { it.cancel() }
    }

    private fun resolveBaseDirectories(context: Context): Map<String, String> {
        val map = mutableMapOf<String, String>()
        for (dir in BaseDirectory.entries) {
            val resolved = baseDirPath(context, dir)
            if (resolved != null) {
                map[dir.ordinal.toString()] = resolved
            }
        }
        return map
    }

    private fun taskRootDir(context: Context, taskId: String): File? {
        val appSupport = baseDirPath(context, BaseDirectory.applicationSupport) ?: return null
        return File(File(appSupport, LOGICAL_TASKS_SUBDIR), sanitizeTaskId(taskId))
    }

    private suspend fun getOrLoadRecord(context: Context, taskId: String): LogicalTaskRecord? {
        activeRecords[taskId]?.let { return it }
        return withContext(Dispatchers.IO) {
            val raw = TaskStoreProvider.getInstance(context.applicationContext)
                .getTask(taskId)
                ?.compositeStateJson
                ?: return@withContext null
            try {
                val decoded = bdJson.decodeFromString<LogicalTaskRecord>(raw)
                activeRecords.putIfAbsent(taskId, decoded) ?: decoded
            } catch (e: Exception) {
                Log.w(TAG, "Could not load persisted record for $taskId: $e")
                null
            }
        }
    }

    private suspend fun loadAllPersistedRecords(context: Context): List<LogicalTaskRecord> {
        return withContext(Dispatchers.IO) {
            val rows = TaskStoreProvider.getInstance(context.applicationContext).queryTasks(
                states = setOf(TaskState.running, TaskState.paused),
                includeChildren = false
            )
            val byId = LinkedHashMap<String, LogicalTaskRecord>()
            for (row in rows) {
                if (row.taskType != "LogicalTask") continue
                val raw = row.compositeStateJson ?: continue
                try {
                    val rec = bdJson.decodeFromString<LogicalTaskRecord>(raw)
                    if (!rec.status.isFinalState()) {
                        val cached = activeRecords.putIfAbsent(rec.task.taskId, rec) ?: rec
                        byId[rec.task.taskId] = cached
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "Skipping undecodable LogicalTaskRecord ${row.taskId}: $e")
                }
            }
            activeRecords.values.forEach { rec ->
                if (!rec.status.isFinalState() && !byId.containsKey(rec.task.taskId)) {
                    byId[rec.task.taskId] = rec
                }
            }
            byId.values.toList()
        }
    }

    private suspend fun persistRecord(context: Context, record: LogicalTaskRecord) {
        if (record.status.isFinalState() || activeRecords[record.task.taskId] !== record) {
            return
        }
        withContext(Dispatchers.IO) {
            if (record.status.isFinalState() || activeRecords[record.task.taskId] !== record) {
                return@withContext
            }
            try {
                val appContext = context.applicationContext ?: context
                val store = TaskStoreProvider.getInstance(appContext)
                val now = System.currentTimeMillis()
                val encodedComposite = bdJson.encodeToString(record)
                val encodedTask = bdJson.encodeToString(record.task)
                val targetState = if (record.status == TaskStatus.paused) {
                    TaskState.paused
                } else {
                    TaskState.running
                }
                store.inTransaction {
                    val existing = store.getTask(record.task.taskId)
                    val generation = if (existing != null) {
                        if (existing.state != targetState) existing.generation + 1L else existing.generation
                    } else {
                        1L
                    }
                    val resolvedCanResume = if (targetState == TaskState.paused) {
                        BDPlugin.getTaskCanResume(record.task.taskId) ?: record.task.allowPause
                    } else {
                        existing?.canResume
                    }
                    val resolvedResumeJson = if (targetState == TaskState.paused) {
                        existing?.resumeDataJson ?: if (resolvedCanResume == true) {
                            bdJson.encodeToString(ResumeData(record.task, "", 0L, null))
                        } else {
                            null
                        }
                    } else {
                        null
                    }
                    store.upsertTask(
                        StoredTaskRow(
                            taskId = record.task.taskId,
                            group = record.task.group,
                            host = record.task.host(),
                            taskType = record.task.taskType,
                            parentTaskId = null,
                            priority = record.task.priority,
                            creationTime = record.task.creationTime,
                            state = targetState,
                            generation = generation,
                            taskJson = encodedTask,
                            notificationConfigJson = record.notificationConfigJsonString
                                ?: existing?.notificationConfigJson
                                ?: BDPlugin.notificationConfigJsonStrings[record.task.taskId],
                            resumeDataJson = resolvedResumeJson,
                            canResume = resolvedCanResume,
                            retryHighWaterBytes = existing?.retryHighWaterBytes ?: 0L,
                            retryTotalUsed = existing?.retryTotalUsed ?: 0,
                            compositeStateJson = encodedComposite,
                            createdAtMs = existing?.createdAtMs ?: now,
                            updatedAtMs = now
                        )
                    )
                }
            } catch (e: Exception) {
                Log.w(TAG, "Failed to persist LogicalTask record ${record.task.taskId}: $e")
            }
        }
    }

    private suspend fun deleteRecordDirectory(context: Context, taskId: String) {
        withContext(Dispatchers.IO) {
            try {
                TaskStoreProvider.getInstance(context.applicationContext ?: context)
                    .deleteTask(taskId)
                taskRootDir(context, taskId)?.deleteRecursively()
            } catch (e: Exception) {
                Log.d(TAG, "Failed to delete directory for $taskId: $e")
            }
        }
    }

    private fun sanitizeTaskId(taskId: String): String {
        val prefix = taskId.replace(Regex("""[^a-zA-Z0-9_-]"""), "_").take(32)
            .ifEmpty { "task" }
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(taskId.toByteArray(Charsets.UTF_8))
        val hex = digest.take(12).joinToString("") { "%02x".format(it) }
        return "${prefix}_$hex"
    }
}
