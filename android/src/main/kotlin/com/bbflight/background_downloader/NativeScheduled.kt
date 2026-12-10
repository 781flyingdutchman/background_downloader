package com.bbflight.background_downloader

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import java.util.concurrent.TimeUnit

/**
 * Persisted payload describing a task scheduled to start at or after [earliestStartTimeMillis].
 */
@OptIn(InternalSerializationApi::class)
@Serializable
internal data class ScheduledItem(
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val scheduledAtMillis: Long = 0L,
    val earliestStartTimeMillis: Long = 0L
)

internal fun KeyValueStore.putScheduledItem(item: ScheduledItem) {
    put(NativeStoreNamespaces.SCHEDULED_TASKS, item.task.taskId, bdJson.encodeToString(item))
}

internal fun KeyValueStore.getScheduledItem(taskId: String): ScheduledItem? {
    val raw = get(NativeStoreNamespaces.SCHEDULED_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<ScheduledItem>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable scheduled item $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.popScheduledItem(taskId: String): ScheduledItem? {
    val raw = pop(NativeStoreNamespaces.SCHEDULED_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<ScheduledItem>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable popped scheduled item $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.hasScheduledItem(taskId: String): Boolean =
    contains(NativeStoreNamespaces.SCHEDULED_TASKS, taskId)

internal fun KeyValueStore.getAllScheduledItems(): List<ScheduledItem> {
    val result = ArrayList<ScheduledItem>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.SCHEDULED_TASKS)) {
        runCatching { bdJson.decodeFromString<ScheduledItem>(raw) }
            .onSuccess { result.add(it) }
            .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable scheduled item $taskId: $it") }
    }
    return result
}

/**
 * Manages scheduling, persistence, cancellation, pausing, and execution of tasks with
 * `TaskOptions.earliestStartTime` on Android.
 */
internal object NativeScheduled {
    const val TAG_SCHEDULED = "BackgroundDownloaderScheduled"
    private val scheduleMutex = Mutex()

    fun uniqueWorkName(taskId: String): String = "bd_scheduled_$taskId"

    /**
     * Returns the positive delay in milliseconds until [task.options?.earliestStartTime],
     * or `null` if [task] should start immediately.
     *
     * [ParallelDownloadTask] ignores `earliestStartTime` and runs immediately.
     */
    fun computeDelayMillis(
        task: Task,
        nowMillis: Long = System.currentTimeMillis()
    ): Long? {
        val earliest = task.options?.earliestStartTime ?: return null
        if (task.isParallelDownloadTask()) {
            if (earliest > nowMillis) {
                Log.w(
                    BDPlugin.TAG,
                    "earliestStartTime is not supported for ParallelDownloadTask ${task.taskId}; starting immediately"
                )
            }
            return null
        }
        val delayMillis = earliest - nowMillis
        return if (delayMillis > 0L) delayMillis else null
    }

    /**
     * Builds the [ScheduledItem], persists it in [store], and invokes [scheduleWork] before
     * returning it. Split out for unit testing without WorkManager.
     */
    internal fun prepareAndStoreScheduled(
        store: KeyValueStore,
        task: Task,
        notificationConfigJsonString: String?,
        nowMillis: Long = System.currentTimeMillis(),
        scheduleWork: (ScheduledItem, Long) -> Unit = { _, _ -> }
    ): ScheduledItem? {
        val delayMillis = computeDelayMillis(task, nowMillis) ?: return null
        val item = ScheduledItem(
            task = task,
            notificationConfigJsonString = notificationConfigJsonString,
            scheduledAtMillis = nowMillis,
            earliestStartTimeMillis = nowMillis + delayMillis
        )
        store.putScheduledItem(item)
        scheduleWork(item, delayMillis)
        return item
    }

    /**
     * Persists [task] in [NativeStoreNamespaces.SCHEDULED_TASKS], schedules a delayed
     * [ScheduledTaskWorker], and emits [TaskStatus.enqueued].
     */
    suspend fun schedule(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?,
        prefs: SharedPreferences,
        plugin: BDPlugin? = null,
        skipEnqueuedStatusUpdate: Boolean = false
    ): Boolean {
        val appContext = context.applicationContext
        if (task.isLogicalTask()) {
            val protocol = task.protocol
            if (protocol.isNullOrEmpty() || !LogicalTaskManager.hasHandler(appContext, protocol)) {
                Log.w(
                    BDPlugin.TAG,
                    "Cannot schedule LogicalTask ${task.taskId}: missing or unregistered protocol $protocol"
                )
                return false
            }
        }

        val item = scheduleMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            prepareAndStoreScheduled(
                store = store,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString
            ) { storedItem, delayMillis ->
                Log.i(
                    BDPlugin.TAG,
                    "Scheduling taskId ${storedItem.task.taskId} to start in ${delayMillis}ms"
                )
                val requestBuilder = OneTimeWorkRequestBuilder<ScheduledTaskWorker>()
                    .setInitialDelay(delayMillis, TimeUnit.MILLISECONDS)
                    .setInputData(workDataOf(ScheduledTaskWorker.keyTaskId to storedItem.task.taskId))
                    .addTag(TAG_SCHEDULED)
                    .addTag("scheduledTaskId=${storedItem.task.taskId}")
                    .addTag("scheduledGroup=${storedItem.task.group}")
                if (storedItem.task.isLogicalTask() && BDPlugin.taskRequiresWifi(storedItem.task)) {
                    val constraints = Constraints.Builder().apply {
                        if (Build.VERSION.SDK_INT >= 28) {
                            setRequiredNetworkRequest(
                                BDPlugin.wifiNetworkRequest(),
                                NetworkType.UNMETERED
                            )
                        } else {
                            setRequiredNetworkType(NetworkType.UNMETERED)
                        }
                    }.build()
                    requestBuilder.setConstraints(constraints)
                }
                WorkManager.getInstance(appContext).enqueueUniqueWork(
                    uniqueWorkName(storedItem.task.taskId),
                    ExistingWorkPolicy.REPLACE,
                    requestBuilder.build()
                )
            }
        } ?: return false

        BDPlugin.backgroundChannel(plugin)?.let { bgChannel ->
            BDPlugin.bgChannelByTaskId[item.task.taskId] = bgChannel
        }
        if (notificationConfigJsonString != null) {
            BDPlugin.notificationConfigJsonStrings[item.task.taskId] = notificationConfigJsonString
        }
        if (!skipEnqueuedStatusUpdate) {
            TaskRunner.processStatusUpdate(
                item.task,
                TaskStatus.enqueued,
                prefs,
                context = appContext
            )
            NotificationService.registerEnqueue(
                EnqueueItem(
                    context = appContext,
                    task = item.task,
                    notificationConfigJsonString = notificationConfigJsonString
                ),
                success = true
            )
        }
        return true
    }

    /**
     * Cancels a scheduled task for [taskId] if present.
     */
    suspend fun cancelScheduled(
        context: Context,
        taskId: String,
        emitCanceled: Boolean
    ): Boolean {
        val appContext = context.applicationContext
        val popped = scheduleMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val item = store.popScheduledItem(taskId)
            cancelUniqueScheduledWork(appContext, taskId)
            item
        } ?: return false

        if (emitCanceled) {
            emitCanceledForItem(appContext, popped)
        }
        return true
    }

    /**
     * Pauses a scheduled non-logical [DownloadTask] if it supports pausing, emitting empty
     * [ResumeData] and [TaskStatus.paused].
     */
    suspend fun pauseScheduled(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext
        val popped = scheduleMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val existing = store.getScheduledItem(taskId) ?: return false
            if (existing.task.isLogicalTask() ||
                !existing.task.allowPause ||
                !existing.task.isDownloadTask() ||
                existing.task.post != null
            ) {
                return false
            }
            val item = store.popScheduledItem(taskId) ?: return false
            cancelUniqueScheduledWork(appContext, taskId)
            item
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        TaskRunner.processResumeData(ResumeData(popped.task, "", 0L, null), prefs, appContext)
        TaskRunner.processStatusUpdate(popped.task, TaskStatus.paused, prefs, context = appContext)
        Log.i(BDPlugin.TAG, "Paused scheduled task with id $taskId")
        return true
    }

    /**
     * Cancels all scheduled tasks matching [group], emitting [TaskStatus.canceled].
     */
    suspend fun resetGroup(context: Context, group: String): Int {
        val appContext = context.applicationContext
        val removed = scheduleMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val matching = store.getAllScheduledItems().filter { it.task.group == group }
            for (item in matching) {
                store.delete(NativeStoreNamespaces.SCHEDULED_TASKS, item.task.taskId)
                cancelUniqueScheduledWork(appContext, item.task.taskId)
            }
            matching
        }
        for (item in removed) {
            emitCanceledForItem(appContext, item)
        }
        return removed.size
    }

    fun allTasks(context: Context, group: String?): List<Task> =
        NativeStore.getInstance(context.applicationContext)
            .getAllScheduledItems()
            .asSequence()
            .map { it.task }
            .filter { group == null || it.group == group }
            .toList()

    fun taskForId(context: Context, taskId: String): Task? =
        NativeStore.getInstance(context.applicationContext).getScheduledItem(taskId)?.task

    fun hasTask(context: Context, taskId: String): Boolean =
        NativeStore.getInstance(context.applicationContext).hasScheduledItem(taskId)

    internal suspend fun executeScheduledTask(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        val item = scheduleMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val popped = store.popScheduledItem(taskId) ?: return true
            if (popped.task.isLogicalTask()) {
                popped
            } else {
                val hq = BDPlugin.ensureHoldingQueue(appContext)
                if (hq != null) {
                    hq.add(
                        EnqueueItem(
                            context = appContext,
                            task = popped.task,
                            notificationConfigJsonString = popped.notificationConfigJsonString,
                            resumeData = null
                        ),
                        beforeAdvance = null
                    )
                    return true
                }
                popped
            }
        }

        if (item.task.isLogicalTask()) {
            val ok = LogicalTaskManager.enqueue(
                context = appContext,
                task = item.task,
                notificationConfigJsonString = item.notificationConfigJsonString,
                skipEnqueuedStatusUpdate = true
            )
            if (!ok) {
                handleScheduledEnqueueFailure(appContext, item, prefs)
            }
            return ok
        }

        val enqueueOk = BDPlugin.doEnqueue(
            context = appContext,
            task = item.task,
            notificationConfigJsonString = item.notificationConfigJsonString,
            resumeData = null,
            skipEnqueuedStatusUpdate = true
        )
        if (!enqueueOk) {
            handleScheduledEnqueueFailure(appContext, item, prefs)
        }
        return enqueueOk
    }

    private suspend fun handleScheduledEnqueueFailure(
        appContext: Context,
        item: ScheduledItem,
        prefs: SharedPreferences
    ) {
        Log.w(BDPlugin.TAG, "Could not start scheduled taskId ${item.task.taskId}")
        val exception = TaskException(
            ExceptionType.general,
            description = "Could not start scheduled taskId ${item.task.taskId}"
        )
        val failedUpdate = TaskStatusUpdate(
            task = item.task,
            taskStatus = TaskStatus.failed,
            exception = exception,
            responseBody = null,
            responseStatusCode = null,
            responseHeaders = null,
            mimeType = null,
            charSet = null
        )
        TaskRunner.processStatusUpdate(
            item.task,
            TaskStatus.failed,
            prefs,
            taskException = exception,
            notificationConfigJsonString = item.notificationConfigJsonString,
            context = appContext
        )
        if (item.notificationConfigJsonString != null) {
            NotificationService.createUpdateNotificationWorker(
                appContext,
                bdJson.encodeToString(item.task),
                item.notificationConfigJsonString,
                TaskStatus.failed.ordinal
            )
        }
        if (item.task.options?.hasOnFinishCallback() == true) {
            Callbacks.invokeOnTaskFinishedCallback(appContext, failedUpdate)
        }
    }

    private suspend fun emitCanceledForItem(appContext: Context, item: ScheduledItem) {
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        TaskRunner.processStatusUpdate(
            item.task,
            TaskStatus.canceled,
            prefs,
            context = appContext
        )
        val notificationConfigJson = item.notificationConfigJsonString
            ?: BDPlugin.notificationConfigJsonStrings[item.task.taskId]
        val notificationGroup = NotificationService.groupNotificationWithTaskId(item.task.taskId)
        if (notificationConfigJson != null) {
            NotificationService.createUpdateNotificationWorker(
                appContext,
                bdJson.encodeToString(item.task),
                notificationConfigJson,
                TaskStatus.canceled.ordinal
            )
        } else if (notificationGroup != null) {
            NotificationService.createUpdateNotificationWorker(
                appContext,
                bdJson.encodeToString(item.task),
                bdJson.encodeToString(notificationGroup.notificationConfig),
                TaskStatus.canceled.ordinal
            )
        } else {
            NotificationManagerCompat.from(appContext).cancel(item.task.taskId.hashCode())
        }
        Log.i(BDPlugin.TAG, "Canceled scheduled task with id ${item.task.taskId}")
    }

    private suspend fun cancelUniqueScheduledWork(context: Context, taskId: String) {
        val operation = WorkManager.getInstance(context).cancelUniqueWork(uniqueWorkName(taskId))
        try {
            withContext(Dispatchers.IO + NonCancellable) {
                operation.result.get()
            }
        } catch (t: Throwable) {
            Log.w(BDPlugin.TAG, "Could not cancel scheduled work for taskId $taskId: $t")
        }
    }
}

/**
 * WorkManager worker responsible for executing a scheduled task once its initial delay elapses.
 */
class ScheduledTaskWorker(appContext: Context, workerParams: WorkerParameters) :
    CoroutineWorker(appContext, workerParams) {

    companion object {
        const val keyTaskId = "taskId"
    }

    override suspend fun doWork(): Result {
        val taskId = inputData.getString(keyTaskId)
        if (taskId.isNullOrEmpty()) {
            Log.w(BDPlugin.TAG, "ScheduledTaskWorker invoked without taskId")
            return Result.success()
        }
        NativeScheduled.executeScheduledTask(applicationContext, taskId)
        return Result.success()
    }
}
