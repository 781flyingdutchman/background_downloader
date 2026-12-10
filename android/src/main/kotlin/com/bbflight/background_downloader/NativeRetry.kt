package com.bbflight.background_downloader

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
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
import java.io.File
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlin.math.min

/**
 * Persisted payload describing a task waiting for its next native retry attempt.
 */
@OptIn(InternalSerializationApi::class)
@Serializable
internal data class RetryItem(
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val resumeData: ResumeData? = null,
    val scheduledAtMillis: Long = 0L,
    val retryAtMillis: Long = 0L
)

internal fun KeyValueStore.putRetryItem(item: RetryItem) {
    put(NativeStoreNamespaces.RETRY_TASKS, item.task.taskId, bdJson.encodeToString(item))
}

internal fun KeyValueStore.getRetryItem(taskId: String): RetryItem? {
    val raw = get(NativeStoreNamespaces.RETRY_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<RetryItem>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable retry item $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.popRetryItem(taskId: String): RetryItem? {
    val raw = pop(NativeStoreNamespaces.RETRY_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<RetryItem>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable popped retry item $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.hasRetryItem(taskId: String): Boolean =
    contains(NativeStoreNamespaces.RETRY_TASKS, taskId)

internal fun KeyValueStore.getAllRetryItems(): List<RetryItem> {
    val result = ArrayList<RetryItem>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.RETRY_TASKS)) {
        runCatching { bdJson.decodeFromString<RetryItem>(raw) }
            .onSuccess { result.add(it) }
            .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable retry item $taskId: $it") }
    }
    return result
}

/**
 * Manages native retry scheduling, persistence, cancellation, and inspection for Android.
 */
internal object NativeRetry {
    const val TAG_RETRY = "BackgroundDownloaderRetry"
    private val retryMutex = Mutex()

    fun uniqueWorkName(taskId: String): String = "bd_retry_$taskId"

    /**
     * Computes backoff delay in seconds (`2, 4, 8, ..., 512`) after [task.retriesRemaining]
     * has already been decremented to [nextRetriesRemaining].
     */
    fun calculateBackoffSeconds(retries: Int, nextRetriesRemaining: Int): Long {
        val retryIndex = max(0, retries - nextRetriesRemaining - 1)
        return 2L shl min(retryIndex, 8)
    }

    /**
     * Builds the updated [RetryItem], persists it in [store], and invokes [scheduleWork] before
     * returning it. Split out for unit testing without WorkManager.
     */
    internal fun prepareAndStoreRetry(
        store: KeyValueStore,
        task: Task,
        notificationConfigJsonString: String?,
        resumeData: ResumeData?,
        nowMillis: Long = System.currentTimeMillis(),
        scheduleWork: (RetryItem, Long) -> Unit = { _, _ -> }
    ): RetryItem {
        val nextRetriesRemaining = max(0, task.retriesRemaining - 1)
        val retryTask = task.copyWith(retriesRemaining = nextRetriesRemaining)
        val delaySeconds = calculateBackoffSeconds(task.retries, nextRetriesRemaining)
        val retryResume = resumeData?.copy(task = retryTask)
        val item = RetryItem(
            task = retryTask,
            notificationConfigJsonString = notificationConfigJsonString,
            resumeData = retryResume,
            scheduledAtMillis = nowMillis,
            retryAtMillis = nowMillis + delaySeconds * 1000L
        )
        store.putRetryItem(item)
        scheduleWork(item, delaySeconds)
        return item
    }

    /**
     * Persists a retry item, schedules a delayed [RetryWorker], and emits
     * [TaskStatus.waitingToRetry] + `progressWaitingToRetry` (`-4.0`) to Dart.
     */
    suspend fun scheduleRetry(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?,
        resumeData: ResumeData?,
        prefs: SharedPreferences
    ) {
        val appContext = context.applicationContext
        val item = retryMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            prepareAndStoreRetry(
                store = store,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                resumeData = resumeData
            ) { storedItem, delaySeconds ->
                Log.i(
                    BDPlugin.TAG,
                    "TaskId ${storedItem.task.taskId} failed, waiting $delaySeconds seconds before retrying. ${storedItem.task.retriesRemaining} retries remaining"
                )
                val request = OneTimeWorkRequestBuilder<RetryWorker>()
                    .setInitialDelay(delaySeconds, TimeUnit.SECONDS)
                    .setInputData(workDataOf(RetryWorker.keyTaskId to storedItem.task.taskId))
                    .addTag(TAG_RETRY)
                    .addTag("retryTaskId=${storedItem.task.taskId}")
                    .addTag("retryGroup=${storedItem.task.group}")
                    .build()
                WorkManager.getInstance(appContext).enqueueUniqueWork(
                    uniqueWorkName(storedItem.task.taskId),
                    ExistingWorkPolicy.REPLACE,
                    request
                )
            }
        }
        TaskRunner.processStatusUpdate(
            item.task,
            TaskStatus.waitingToRetry,
            prefs,
            context = appContext
        )
        TaskRunner.processProgressUpdate(
            item.task,
            -4.0,
            prefs,
            context = appContext
        )
    }

    /**
     * Cancels a pending retry for [taskId] if present.
     *
     * When [emitCanceled] is true, also deletes any temp resume file, updates/cancels notifications,
     * and emits [TaskStatus.canceled].
     */
    suspend fun cancelRetry(
        context: Context,
        taskId: String,
        emitCanceled: Boolean
    ): Boolean {
        val appContext = context.applicationContext
        val popped = retryMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val item = store.popRetryItem(taskId)
            cancelUniqueRetryWork(appContext, taskId)
            item
        } ?: return false

        deleteResumeTempFile(popped.resumeData)
        if (emitCanceled) {
            emitCanceledForItem(appContext, popped)
        }
        return true
    }

    /**
     * Cancels all pending retries matching [group], emitting [TaskStatus.canceled] and updating
     * notifications to match `HoldingQueue.cancelAllTasks` and `BDPlugin.methodReset`.
     */
    suspend fun resetGroup(context: Context, group: String): Int {
        val appContext = context.applicationContext
        val removed = retryMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val matching = store.getAllRetryItems().filter { it.task.group == group }
            for (item in matching) {
                store.delete(NativeStoreNamespaces.RETRY_TASKS, item.task.taskId)
                cancelUniqueRetryWork(appContext, item.task.taskId)
            }
            matching
        }
        for (item in removed) {
            deleteResumeTempFile(item.resumeData)
            emitCanceledForItem(appContext, item)
        }
        return removed.size
    }

    fun allTasks(context: Context, group: String?): List<Task> =
        NativeStore.getInstance(context.applicationContext)
            .getAllRetryItems()
            .asSequence()
            .map { it.task }
            .filter { group == null || it.group == group }
            .toList()

    fun taskForId(context: Context, taskId: String): Task? =
        NativeStore.getInstance(context.applicationContext).getRetryItem(taskId)?.task

    fun hasTask(context: Context, taskId: String): Boolean =
        NativeStore.getInstance(context.applicationContext).hasRetryItem(taskId)

    internal suspend fun executeScheduledRetry(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        val item = retryMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val popped = store.popRetryItem(taskId) ?: return true
            val hq = BDPlugin.ensureHoldingQueue(appContext)
            if (hq != null) {
                hq.add(
                    EnqueueItem(
                        context = appContext,
                        task = popped.task,
                        notificationConfigJsonString = popped.notificationConfigJsonString,
                        resumeData = popped.resumeData
                    ),
                    beforeAdvance = {
                        TaskRunner.processStatusUpdate(
                            popped.task,
                            TaskStatus.enqueued,
                            prefs,
                            context = appContext
                        )
                    }
                )
                return true
            }
            popped
        }
        val enqueueOk = BDPlugin.doEnqueue(
            context = appContext,
            task = item.task,
            notificationConfigJsonString = item.notificationConfigJsonString,
            resumeData = item.resumeData
        )
        if (!enqueueOk) {
            handleRetryEnqueueFailure(appContext, item, prefs)
        }
        return enqueueOk
    }

    internal suspend fun handleRetryEnqueueFailure(
        appContext: Context,
        item: RetryItem,
        prefs: SharedPreferences
    ) {
        Log.w(BDPlugin.TAG, "Could not re-enqueue taskId ${item.task.taskId} after retry timeout")
        deleteResumeTempFile(item.resumeData)
        val exception = TaskException(
            ExceptionType.general,
            description = "Could not enqueue taskId ${item.task.taskId} after retry timeout"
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

    private suspend fun emitCanceledForItem(appContext: Context, item: RetryItem) {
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
        Log.i(BDPlugin.TAG, "Canceled retrying task with id ${item.task.taskId}")
    }

    private suspend fun cancelUniqueRetryWork(context: Context, taskId: String) {
        val operation = WorkManager.getInstance(context).cancelUniqueWork(uniqueWorkName(taskId))
        try {
            withContext(Dispatchers.IO + NonCancellable) {
                operation.result.get()
            }
        } catch (t: Throwable) {
            Log.w(BDPlugin.TAG, "Could not cancel retry work for taskId $taskId: $t")
        }
    }

    internal fun deleteResumeTempFile(resumeData: ResumeData?, deleteFile: (File) -> Boolean = { it.delete() }) {
        val path = resumeData?.data ?: return
        if (path.isEmpty()) return
        try {
            val file = File(path)
            if (file.exists()) {
                deleteFile(file)
            }
        } catch (t: Throwable) {
            Log.w(BDPlugin.TAG, "Could not delete temp resume file $path: $t")
        }
    }
}

/**
 * WorkManager worker responsible for executing a scheduled native retry once its initial backoff
 * delay elapses.
 */
class RetryWorker(appContext: Context, workerParams: WorkerParameters) :
    CoroutineWorker(appContext, workerParams) {

    companion object {
        const val keyTaskId = "taskId"
    }

    override suspend fun doWork(): Result {
        val taskId = inputData.getString(keyTaskId)
        if (taskId.isNullOrEmpty()) {
            Log.w(BDPlugin.TAG, "RetryWorker invoked without taskId")
            return Result.success()
        }
        NativeRetry.executeScheduledRetry(applicationContext, taskId)
        return Result.success()
    }
}
