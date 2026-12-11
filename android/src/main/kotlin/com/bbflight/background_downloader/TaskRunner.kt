package com.bbflight.background_downloader

import android.app.job.JobParameters
import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.util.Log
import androidx.preference.PreferenceManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.encodeToString
import java.io.DataOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.lang.Double.min as doubleMin
import java.lang.System.currentTimeMillis
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.ProtocolException
import java.net.Proxy
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.URL
import java.net.URLDecoder
import java.net.MalformedURLException
import java.util.UUID
import javax.net.ssl.HttpsURLConnection
import kotlin.concurrent.read
import kotlin.concurrent.write
import androidx.core.content.edit
import androidx.work.WorkInfo
import androidx.work.WorkManager


/**
 * Interface that abstracts the differences between a WorkManager worker and a JobService job
 */
interface TaskJobContext {
    val appContext: Context
    
    // Mutable properties needed for NotificationService and Task execution
    var task: Task
    var notificationConfig: NotificationConfig?
    var notificationId: Int
    var notificationProgress: Double
    var networkSpeed: Double
    var taskCanResume: Boolean
    var notificationConfigJsonString: String?
    val isTaskStopped: Boolean
    val runId: String? // the WorkManager request id, or null where runs can't be told apart

    // Foreground control
    var runInForeground: Boolean
    val isActive: Boolean // maps to !isStopped or Service state

    /**
     * Set the task to run in foreground with the given notification
     */
    suspend fun setForegroundNotification(notificationId: Int, notification: android.app.Notification, notificationType: Int)

    /**
     * Get a Long value from the input data
     */
    fun getInputLong(key: String, defaultValue: Long): Long

    /**
     * Get a String value from the input data
     */
    fun getInputString(key: String): String?

    /**
     * Update the notification for this task. 
     * Implementations should call NotificationService.updateNotification(this, ...).
     */
    suspend fun updateNotification(
        task: Task,
        status: TaskStatus,
        progress: Double = 2.0,
        timeRemaining: Long = -1000
    )

    /**
     * Update the estimated network bytes for this task (Android 14+ UIDT only)
     */
    fun updateEstimatedNetworkBytes(downloadBytes: Long, uploadBytes: Long)
}

/***
 * The runner to execute one task.
 *
 * It is called from [TaskWorker] (WorkManager) or [UIDTJobService] (JobScheduler), which
 * provide the [TaskJobContext]
 */
open class TaskRunner(
    val context: TaskJobContext
) {

    companion object {
        const val TAG = "TaskRunner"
        const val chunkGroup = "chunk"
        const val keyTask = "Task"
        const val keyNotificationConfig = "notificationConfig"
        const val keyResumeDataData = "tempFilename"
        const val keyStartByte = "startByte"
        const val keyETag = "eTag"
        const val bufferSize = 2 shl 12

        const val taskTimeoutMillis = 9 * 60 * 1000L  // 9 minutes
        const val expeditedTaskTimeoutMillis = 2 * 60 * 1000L  // 2 minutes

        /** Converts [Task] to JSON string representation */
        fun taskToJsonString(task: Task): String {
            return bdJson.encodeToString(task)
        }

        /**
         * Post method message on backgroundChannel with arguments
         *
         * If the post is not successful, execute the [onFail] block, if given
         *
         * [arg] can be single variable or a MutableList
         */
        suspend fun postOnBackgroundChannel(
            method: String,
            task: Task,
            arg: Any,
            onFail: (suspend () -> Unit)? = null,
            onSuccess: (suspend () -> Unit)? = null
        ) {
            val bgPost = BackgroundPost(task, method, arg, onFail, onSuccess)
            QueueService.postOnBackgroundChannel(bgPost)
        }

        /**
         * Processes a change in status for the task
         *
         * Sends status update via the background channel to Flutter, if requested
         * If the task is finished, processes a final progressUpdate update and removes
         * task from persistent storage.
         *
         * Optional [taskException] for status .failed
         * */
        suspend fun processStatusUpdate(
            task: Task,
            status: TaskStatus,
            prefs: SharedPreferences,
            taskException: TaskException? = null,
            responseBody: String? = null,
            responseHeaders: Map<String, String>? = null,
            responseStatusCode: Int? = null,
            mimeType: String? = null,
            charSet: String? = null,
            context: Context,
            notificationConfigJsonString: String? = null,
            retryResumeData: ResumeData? = null
        ) {
            // Intercept status updates resulting from re-enqueue request, which
            // themselves are triggered by a change in WiFi requirement. Only an update that ends
            // a run counts: a task collected while enqueued can start before its cancel, and its
            // running update must leave the entry for the cancel's update
            if ((status.isFinalState() || status == TaskStatus.paused) &&
                BDPlugin.tasksToReEnqueue.remove(task)
            ) {
                if (status == TaskStatus.paused || status == TaskStatus.canceled || status == TaskStatus.failed) {
                    val nativeStore = NativeStore.getInstance(context)
                    val reEnqueueResumeData = if (status == TaskStatus.paused) {
                        nativeStore.getResumeData(task.taskId)
                    } else {
                        nativeStore.deleteResumeData(task.taskId)
                        null
                    }
                    WiFi.reEnqueue(
                        EnqueueItem(
                            context,
                            task,
                            BDPlugin.notificationConfigJsonStrings[task.taskId],
                            reEnqueueResumeData
                        )
                    )
                }
                if (BDPlugin.tasksToReEnqueue.isEmpty()) {
                    WiFi.reEnqueue(null) // signal end of batch
                }
                if (status == TaskStatus.paused || status == TaskStatus.canceled || status == TaskStatus.failed) {
                    // the task gives up its slot and waits in the holding queue for a new one.
                    // Posted directly, as a normal update for a canceled task becomes canceled
                    if (BDPlugin.ensureHoldingQueue(context) != null && task.providesStatusUpdates()) {
                        val enqueuedUpdate = TaskStatusUpdate(
                            task = task,
                            taskStatus = TaskStatus.enqueued,
                            exception = null,
                            responseBody = null,
                            responseStatusCode = null,
                            responseHeaders = null,
                            mimeType = null,
                            charSet = null
                        )
                        postOnBackgroundChannel("statusUpdate", task, enqueuedUpdate.argList, onFail = {
                            NativeStore.getInstance(context).put(
                                NativeStoreNamespaces.STATUS_UPDATES,
                                task.taskId,
                                bdJson.encodeToString<TaskStatusUpdate>(enqueuedUpdate)
                            )
                        })
                    }
                    return
                }
            }

            // Normal status update

            // Check if the task was 'programmatically' canceled, in which case a TaskStatus.failed may be
            // incorrectly generated by the WorkManager, so we change it to 'canceled'
            val modifiedStatus =
                if (BDPlugin.canceledTaskIds.contains(task.taskId)) TaskStatus.canceled else status

            val retryNeeded = modifiedStatus == TaskStatus.failed &&
                if (task.options?.retryConfig != null) {
                    NativeRetry.willRetryAfterFailure(
                        context,
                        task,
                        retryResumeData?.requiredStartByte ?: 0L
                    )
                } else {
                    task.retriesRemaining > 0
                }

            // Intercept updates for child sub-tasks of a LogicalTask before posting to Dart
            if (task.logicalParentId() != null) {
                val subTaskStatusUpdate =
                    if (modifiedStatus.isFinalState()) {
                        TaskStatusUpdate(
                            task = task,
                            taskStatus = modifiedStatus,
                            exception = if (modifiedStatus == TaskStatus.failed) taskException
                                ?: TaskException(ExceptionType.general) else null,
                            responseBody = responseBody,
                            responseStatusCode = if (modifiedStatus == TaskStatus.complete || modifiedStatus == TaskStatus.notFound) responseStatusCode else null,
                            responseHeaders = responseHeaders?.filterNotNull()
                                ?.mapKeys { it.key.lowercase() },
                            mimeType = mimeType,
                            charSet = charSet
                        )
                    } else {
                        TaskStatusUpdate(
                            task = task,
                            taskStatus = modifiedStatus,
                            exception = null,
                            responseBody = null,
                            responseStatusCode = null,
                            responseHeaders = null,
                            mimeType = null,
                            charSet = null
                        )
                    }
                if (modifiedStatus.isFinalState()) {
                    if (modifiedStatus == TaskStatus.failed) {
                        val workManager = WorkManager.getInstance(context)
                        val operation = workManager.cancelAllWorkByTag("taskId=${task.taskId}")
                        try {
                            withContext(Dispatchers.IO) {
                                operation.result.get()
                            }
                        } catch (_: Throwable) {
                            Log.w(
                                BDPlugin.TAG,
                                "Could not kill task wih id ${task.taskId} in operation: $operation"
                            )
                        }
                    }
                    NativeStore.getInstance(context).deleteTask(task.taskId)
                    QueueService.cleanupTaskId(task.taskId)
                    if (task.options?.hasOnFinishCallback() == true && !retryNeeded) {
                        Callbacks.invokeOnTaskFinishedCallback(context, subTaskStatusUpdate)
                    }
                }
                if (modifiedStatus.isFinalState() || modifiedStatus == TaskStatus.paused) {
                    LogicalTaskManager.onSubTaskStatusUpdate(context, subTaskStatusUpdate)
                }
                return
            }

            // Intercept failed task with retries remaining and schedule native retry
            if (retryNeeded) {
                val workManager = WorkManager.getInstance(context)
                val operation = workManager.cancelAllWorkByTag("taskId=${task.taskId}")
                try {
                    withContext(Dispatchers.IO) {
                        operation.result.get()
                    }
                } catch (_: Throwable) {
                    Log.w(
                        BDPlugin.TAG,
                        "Could not kill task wih id ${task.taskId} in operation: $operation"
                    )
                }
                NativeStore.getInstance(context).deleteTask(task.taskId)
                QueueService.cleanupTaskId(task.taskId)
                val effectiveNotificationConfigJson =
                    notificationConfigJsonString ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
                NativeRetry.scheduleRetry(
                    context = context,
                    task = task,
                    notificationConfigJsonString = effectiveNotificationConfigJson,
                    resumeData = retryResumeData,
                    prefs = prefs
                )
                return
            }

            if (modifiedStatus.isFinalState()) {
                NativeRetry.clearRetryState(context, task.taskId)
            }

            var canSendStatusUpdate = true  // may become false for cancellations
            // if task is in final state, process a final progressUpdate
            when (modifiedStatus) {
                TaskStatus.complete -> processProgressUpdate(
                    task, 1.0, prefs, context = context
                )

                TaskStatus.failed -> processProgressUpdate(
                    task, -1.0, prefs, context = context
                )

                TaskStatus.canceled -> {
                    canSendStatusUpdate = canSendCancellation(task)
                    if (canSendStatusUpdate) {
                        BDPlugin.cancelUpdateSentForTaskId[task.taskId] =
                            currentTimeMillis()
                        processProgressUpdate(
                            task, -2.0, prefs, context = context
                        )
                    }
                }

                TaskStatus.notFound -> processProgressUpdate(
                    task, -3.0, prefs, context = context
                )

                TaskStatus.paused -> processProgressUpdate(
                    task, -5.0, prefs, context = context
                )

                else -> {}
            }

            val taskStatusUpdate =
                if (modifiedStatus.isFinalState()) {  // last update gets all data
                    TaskStatusUpdate(
                        task = task,
                        taskStatus = modifiedStatus,
                        exception = if (modifiedStatus == TaskStatus.failed) taskException
                            ?: TaskException(ExceptionType.general) else null,
                        responseBody = responseBody,
                        responseStatusCode = if (modifiedStatus == TaskStatus.complete || modifiedStatus == TaskStatus.notFound) responseStatusCode else null,
                        responseHeaders = responseHeaders?.filterNotNull()
                            ?.mapKeys { it.key.lowercase() },
                        mimeType = mimeType,
                        charSet = charSet
                    )
                } else TaskStatusUpdate(  // interim updates are limited
                    task = task,
                    taskStatus = modifiedStatus,
                    exception = null,
                    responseBody = null,
                    responseStatusCode = null,
                    responseHeaders = null,
                    mimeType = null,
                    charSet = null
                )

            if (modifiedStatus == TaskStatus.paused && task.logicalParentId() == null) {
                val nativeStore = NativeStore.getInstance(context)
                if (task.group != chunkGroup) {
                    nativeStore.putPausedTask(task)
                }
                val resolvedCanResume = if (task.isLogicalTask()) {
                    BDPlugin.getTaskCanResume(task.taskId) ?: task.allowPause
                } else {
                    nativeStore.hasResumeData(task.taskId)
                }
                if (task.isLogicalTask() && resolvedCanResume) {
                    nativeStore.putResumeData(ResumeData(task, "", 0L, null))
                }
                if (resolvedCanResume) {
                    BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = true)
                } else {
                    BDPlugin.setTaskCanResume(task.taskId, false)
                }
            }
            if (modifiedStatus.isFinalState() && task.logicalParentId() == null) {
                val nativeStore = NativeStore.getInstance(context)
                nativeStore.deletePausedTask(task.taskId)
                if (modifiedStatus != TaskStatus.failed) {
                    nativeStore.deleteResumeData(task.taskId)
                }
                val finalCanResume = if (modifiedStatus == TaskStatus.failed) {
                    nativeStore.hasResumeData(task.taskId)
                } else {
                    false
                }
                if (finalCanResume) {
                    BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = true)
                } else {
                    BDPlugin.setTaskCanResume(task.taskId, false)
                }
            }

            // Post update if task expects one
            if (canSendStatusUpdate && task.providesStatusUpdates()) {
                val statusUpdateJson = bdJson.encodeToString<TaskStatusUpdate>(taskStatusUpdate)
                val store = NativeStore.getInstance(context)
                if (modifiedStatus.isFinalState()) {
                    // Store final status locally before removing task from tasks store so that if
                    // the process dies before Dart persists the update, resumeFromBackground will
                    // replay it instead of rescheduleKilledTasks re-enqueuing a finished task
                    store.put(
                        NativeStoreNamespaces.STATUS_UPDATES,
                        task.taskId,
                        statusUpdateJson
                    )
                }
                val arg = taskStatusUpdate.argList
                postOnBackgroundChannel(
                    "statusUpdate",
                    task,
                    arg,
                    onFail = {
                        // unsuccessful post, so store locally
                        Log.d(TAG, "Could not post status update -> storing locally")
                        store.put(
                            NativeStoreNamespaces.STATUS_UPDATES,
                            task.taskId,
                            statusUpdateJson
                        )
                    },
                    onSuccess = if (modifiedStatus.isFinalState()) {
                        {
                            store.delete(
                                NativeStoreNamespaces.STATUS_UPDATES,
                                task.taskId
                            )
                        }
                    } else null
                )
            }
            // if task is in final state, cancel the WorkManager job (if failed),
            // remove task from persistent storage, clean up references to taskId
            // and invoke the onTaskFinishedCallback if necessary
            if (modifiedStatus.isFinalState()) {
                if (modifiedStatus == TaskStatus.failed) {
                    // Cancel the WorkManager job.
                    // This is to avoid the WorkManager restarting a job that was
                    // canceled because job constraints are violated (e.g. network unavailable)
                    // We want to manage cancellation ourselves, so we cancel the job
                    val workManager = WorkManager.getInstance(context)
                    val operation = workManager.cancelAllWorkByTag("taskId=${task.taskId}")
                    try {
                        withContext(Dispatchers.IO) {
                            operation.result.get()
                        }
                    } catch (_: Throwable) {
                        Log.w(
                            BDPlugin.TAG,
                            "Could not kill task wih id ${task.taskId} in operation: $operation"
                        )
                    }
                }
                NativeStore.getInstance(context).deleteTask(task.taskId)
                QueueService.cleanupTaskId(task.taskId)
                if (task.options?.hasOnFinishCallback() == true) {
                    Callbacks.invokeOnTaskFinishedCallback(context, taskStatusUpdate)
                }
                if (task.logicalParentId() == null) {
                    NativeDependent.onTaskFinalStatus(context, task.taskId, modifiedStatus)
                }
            }
        }

        /** Return true if we can send a cancellation for this task
         *
         * Cancellation can only be sent if it wasn't already sent by the [BDPlugin]
         *  in the cancelTasksWithId method.  Side effect is to clean out older cancellation entries
         * from the [BDPlugin.cancelUpdateSentForTaskId]
         */
        private fun canSendCancellation(task: Task): Boolean {
            val now = currentTimeMillis()
            // Prune stale cancellation entries older than 3 seconds
            BDPlugin.cancelUpdateSentForTaskId.entries.removeAll { now - it.value >= 3000 }
            return BDPlugin.cancelUpdateSentForTaskId[task.taskId] == null
        }

        /**
         * Processes a progress update for the [task]
         *
         * Sends progress update via the background channel to Flutter, if requested
         */
        suspend fun processProgressUpdate(
            task: Task, progress: Double, prefs: SharedPreferences, expectedFileSize: Long = -1,
            downloadSpeed: Double = -1.0, timeRemaining: Long = -1000, context: Context? = null
        ) {
            if (task.logicalParentId() != null) {
                if (context != null) {
                    LogicalTaskManager.onSubTaskProgressUpdate(
                        context,
                        task,
                        progress,
                        expectedFileSize,
                        downloadSpeed,
                        timeRemaining
                    )
                }
                return
            }
            if (task.providesProgressUpdates()) {
                postOnBackgroundChannel(
                    "progressUpdate", task,
                    mutableListOf(progress, expectedFileSize, downloadSpeed, timeRemaining),
                    onFail =
                        {
                            // unsuccessful post, so store locally
                            Log.d(TAG, "Could not post progress update -> storing locally")
                            if (context != null) {
                                NativeStore.getInstance(context).put(
                                    NativeStoreNamespaces.PROGRESS_UPDATES,
                                    task.taskId,
                                    bdJson.encodeToString<TaskProgressUpdate>(
                                        TaskProgressUpdate(
                                            task,
                                            progress,
                                            expectedFileSize
                                        )
                                    )
                                )
                            }
                        })
            }
        }

        /**
         * Record whether [task] supports pause/resume natively
         */
        suspend fun processCanResume(task: Task, canResume: Boolean) {
            if (task.logicalParentId() != null) return
            BDPlugin.setTaskCanResume(task.taskId, canResume)
        }

        /**
         * Process resume information by storing [resumeData] natively in [NativeStore].
         */
        suspend fun processResumeData(
            resumeData: ResumeData,
            prefs: SharedPreferences,
            context: Context? = null
        ) {
            if (resumeData.task.logicalParentId() != null) {
                if (context != null) {
                    LogicalTaskManager.onSubTaskResumeData(context, resumeData)
                }
                return
            }
            if (context != null) {
                NativeStore.getInstance(context).putResumeData(resumeData)
            }
        }

    }

    var task: Task
        get() = context.task
        set(value) { context.task = value }

    // properties related to pause/resume functionality and progress
    var startByte = 0L // actual starting position within the task range, used for resume
    var bytesTotal = 0L // total bytes read in this download session
    var taskCanResume: Boolean
        get() = context.taskCanResume
        set(value) { context.taskCanResume = value }
    var isResume = false // whether task is a resume
    private var bytesTotalAtLastProgressUpdate = 0L
    private var lastProgressUpdateTime = 0L // in millis
    private var lastProgressUpdate = 0.0
    private var nextProgressUpdateTime = 0L
    var networkSpeed: Double
        get() = context.networkSpeed
        set(value) { context.networkSpeed = value }
    private var isTimedOut = false

    // properties related to notifications
    var notificationConfigJsonString: String?
        get() = context.notificationConfigJsonString
        set(value) { context.notificationConfigJsonString = value }
    var notificationConfig: NotificationConfig?
        get() = context.notificationConfig
        set(value) { context.notificationConfig = value }
    var notificationId: Int
        get() = context.notificationId
        set(value) { context.notificationId = value }
    var notificationProgress: Double
        get() = context.notificationProgress
        set(value) { context.notificationProgress = value }

    @Volatile
    var activeConnection: HttpURLConnection? = null

    // additional parameters for final TaskStatusUpdate
    var taskException: TaskException? = null
    var responseBody: String? = null
    private var responseHeaders: Map<String, String>? = null
    var responseStatusCode: Int? = null
    private var mimeType: String? = null // derived from Content-Type header
    private var charSet: String? = null // derived from Content-Type header
    protected var pendingRetryResumeData: ResumeData? = null

    // related to foreground tasks
    private var runInForegroundFileSize: Int = -1
    var canRunInForeground = false
    var runInForeground: Boolean
        get() = context.runInForeground
        set(value) { context.runInForeground = value }
    private var hasDeliveredResult = false
    val isActive: Boolean
        get() = !hasDeliveredResult && context.isActive

    lateinit var prefs: SharedPreferences

    /**
     * Runner execution entrypoint
     */
    open suspend fun run() {
        prefs = PreferenceManager.getDefaultSharedPreferences(context.appContext)
        runInForegroundFileSize =
            prefs.getInt(BDPlugin.keyConfigForegroundFileSize, -1)
        withContext(Dispatchers.IO) {
            task = context.task
            val isExpedited = task.priority < 5 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
            val timeout = if (isExpedited) expeditedTaskTimeoutMillis else taskTimeoutMillis
            val timeoutJob = CoroutineScope(Dispatchers.Default).launch {
                delay(timeout)
                isTimedOut = true
            }
            if (task.options?.hasBeforeStartCallback() == true) {
                val statusUpdate = try {
                    Callbacks.invokeBeforeTaskStartCallback(context.appContext, task)
                } catch (e: CancellationException) {
                    timeoutJob.cancel()
                    throw e
                }
                if (statusUpdate != null) {
                    Log.i(
                        TAG,
                        "TaskId ${task.taskId} interrupted by beforeTaskStart callback"
                    )
                    processStatusUpdate(
                        task,
                        statusUpdate.taskStatus,
                        prefs,
                        taskException = statusUpdate.exception,
                        responseBody = statusUpdate.responseBody,
                        responseHeaders = statusUpdate.responseHeaders,
                        responseStatusCode = statusUpdate.responseStatusCode,
                        context = context.appContext,
                        notificationConfigJsonString = context.notificationConfigJsonString
                            ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                        retryResumeData = pendingRetryResumeData
                    )
                    if (!slotReleasedByCancel()) {
                        BDPlugin.ensureHoldingQueue(context.appContext)?.taskFinished(task)
                    }
                    timeoutJob.cancel()
                    return@withContext // task interrupted
                }
            }

            var status = TaskStatus.failed
            try {
                // from here a cancel leaves this run its slot, released in the finally block
                context.runId?.let { BDPlugin.startedRunIds.add(it) }
                task = getModifiedTask(
                    context = context.appContext,
                    task = task
                )
                notificationConfig = context.notificationConfig
                notificationConfigJsonString = if (notificationConfig != null) bdJson.encodeToString<NotificationConfig>(notificationConfig!!) else null

                canRunInForeground = (context is UIDTJobService.UIDTJobContext) || (runInForegroundFileSize >= 0 &&
                        notificationConfig?.running != null) // must have notification
                isResume = determineIfResume()
                Log.i(
                    TAG,
                    "${if (isResume) "Resuming" else "Starting"} task with taskId ${task.taskId}"
                )
                processStatusUpdate(task, TaskStatus.running, prefs, context = context.appContext)
                if (!isResume) {
                    processProgressUpdate(task, 0.0, prefs, context = context.appContext)
                }
                context.updateNotification(task, TaskStatus.running)
                status = doTask()
            } catch (e: Exception) {
                Log.w(TAG, "TaskRunner.run execution failed for taskId ${task.taskId}: $e")
                if (isTaskCanceled() ||
                    (e is CancellationException && BDPlugin.cancelUpdateSentForTaskId.containsKey(task.taskId))
                ) {
                    status = TaskStatus.canceled
                } else {
                    setTaskException(e)
                }
            } finally {
                timeoutJob.cancel()
                withContext(NonCancellable) {
                    // NonCancellable to make sure we clean up even if job is being cancelled
                    // a pause request that was not acted upon must not affect a later run
                    BDPlugin.pausedTaskIds.remove(task.taskId)
                    val slotReleased = slotReleasedByCancel()
                    val finalStatus = if (status != TaskStatus.complete && isTaskCanceled()) {
                        taskException = null
                        TaskStatus.canceled
                    } else {
                        status
                    }
                    processStatusUpdate(
                        task,
                        finalStatus,
                        prefs,
                        taskException,
                        responseBody,
                        responseHeaders,
                        responseStatusCode,
                        mimeType,
                        charSet,
                        context.appContext,
                        notificationConfigJsonString = notificationConfigJsonString
                            ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                        retryResumeData = pendingRetryResumeData
                    )
                    if (finalStatus != TaskStatus.failed || task.retriesRemaining == 0) {
                        // update only if not failed, or no retries remaining
                        context.updateNotification(task, finalStatus)
                    }
                    if (!slotReleased && (context.runId != null || finalStatus != TaskStatus.canceled)) {
                        // let the holdingQueue know this task is no longer active
                        // except a canceled UIDT run, handled directly in cancellation and reset methods
                        BDPlugin.ensureHoldingQueue(context.appContext)?.taskFinished(task)
                    }
                    context.runId?.let { BDPlugin.startedRunIds.remove(it) }
                    val runId = context.runId
                    if (context.isTaskStopped && runId != null) {
                        // WorkManager sets a worker it stopped back to ENQUEUED and runs it again
                        // later, outside the holding queue. A cancel also stops the worker, and
                        // leaves its work CANCELLED. Cancelled by id, as cancelling by tag would
                        // also cancel a newer work for this task
                        try {
                            val workManager = WorkManager.getInstance(context.appContext)
                            val workId = UUID.fromString(runId)
                            if (workManager.getWorkInfoById(workId).get()?.state != WorkInfo.State.CANCELLED) {
                                workManager.cancelWorkById(workId).result.get()
                                Log.i(
                                    TAG,
                                    "Cancelled work $runId of taskId ${task.taskId} after a WorkManager stop"
                                )
                            }
                        } catch (e: Exception) {
                            Log.w(TAG, "Could not cancel work $runId of taskId ${task.taskId}: $e")
                        }
                    }
                }
            }
        }
        hasDeliveredResult = true
    }

    private fun isTaskCanceled(): Boolean =
        BDPlugin.canceledTaskIds.contains(task.taskId) ||
            BDPlugin.cancelUpdateSentForTaskId.containsKey(task.taskId)

    /**
     * Returns true if a cancel already released this run's holding queue slot, which a
     * re-enqueued task may hold by now
     */
    private fun slotReleasedByCancel() =
        context.runId?.let { BDPlugin.slotReleasedRunIds.remove(it) } == true

    /** Return true if resume is possible - defaults to false */
    open fun determineIfResume(): Boolean {
        return false
    }

    private var configuredProxy: Proxy = Proxy.NO_PROXY
    private var configuredTimeoutMs: Int = 60_000

    private suspend fun openConfiguredConnection(
        url: URL,
        method: String,
        headers: Map<String, String>
    ): HttpURLConnection {
        val conn = withContext(Dispatchers.IO) {
            url.openConnection(configuredProxy)
        } as HttpURLConnection
        conn.instanceFollowRedirects = false
        if (conn is HttpsURLConnection && isDebuggableApp(context.appContext)) {
            BDPlugin.customSslSocketFactory?.let { customFactory ->
                conn.sslSocketFactory = customFactory
            }
        }
        conn.requestMethod = method
        conn.connectTimeout = configuredTimeoutMs
        conn.readTimeout = configuredTimeoutMs
        for ((key, value) in headers) {
            if (!task.isUploadTask() ||
                (!key.equals("Range", ignoreCase = true) &&
                    !key.equals("Content-Disposition", ignoreCase = true))
            ) {
                conn.setRequestProperty(key, value)
            }
        }
        return conn
    }

    /**
     * Do the task
     *
     * Sets up the HTTP client to use, creates the connection (but does not
     * yet connect) and calls [connectAndProcess]
     *
     * Returns the [TaskStatus]
     */
    private suspend fun doTask(): TaskStatus {
        try {
            val urlString = task.url
            if (!isValidHttpUrl(urlString)) {
                throw MalformedURLException("Invalid or unsupported URL scheme")
            }
            val url = URL(urlString)
            val requestTimeoutSeconds =
                prefs.getInt(BDPlugin.keyConfigRequestTimeout, 60)
            configuredTimeoutMs = requestTimeoutSeconds * 1000
            val proxyAddress =
                prefs.getString(BDPlugin.keyConfigProxyAddress, null)
            val proxyPort = prefs.getInt(BDPlugin.keyConfigProxyPort, 0)
            val proxy = if (!proxyAddress.isNullOrBlank() && proxyPort in 1..65535) Proxy(
                Proxy.Type.HTTP,
                InetSocketAddress(proxyAddress, proxyPort)
            ) else null
            configuredProxy = proxy ?: Proxy.NO_PROXY
            if (!BDPlugin.haveLoggedProxyMessage) {
                Log.i(
                    TAG,
                    if (proxy == null) "Not using proxy for any task"
                    else "Using proxy $proxyAddress:$proxyPort for all tasks"
                )
                BDPlugin.haveLoggedProxyMessage = true
            }
            val initialConnection = openConfiguredConnection(
                url = url,
                method = task.httpRequestMethod,
                headers = task.headers
            )
            activeConnection = initialConnection
            try {
                return connectAndProcessUntilCanceled(initialConnection)
            } finally {
                activeConnection?.disconnect()
                activeConnection = null
            }
        } catch (e: Exception) {
            Log.w(
                TAG, "Error for taskId ${task.taskId}: $e\n${e.stackTraceToString()}"
            )
            setTaskException(e)
        }
        return TaskStatus.failed
    }

    /**
     * Calls [connectAndProcess], and disconnects the [connection] if this run is cancelled, or
     * stopped by WorkManager, before that returns
     *
     * Blocking reads and writes on the connection ignore coroutine cancellation, so without the
     * disconnect a cancelled run keeps transferring, and can complete. The disconnect runs in a
     * child of this run's job, not in a coroutineScope, which would turn the status
     * [connectAndProcess] returns after a cancel into a CancellationException
     */
    private suspend fun connectAndProcessUntilCanceled(connection: HttpURLConnection): TaskStatus {
        var finished = false
        val disconnectOnCancel = CoroutineScope(currentCoroutineContext()).launch(
            start = CoroutineStart.UNDISPATCHED
        ) {
            try {
                awaitCancellation()
            } finally {
                if (!finished) {
                    (activeConnection ?: connection).disconnect()
                }
            }
        }
        try {
            return connectAndProcess(connection)
        } finally {
            finished = true
            disconnectOnCancel.cancel()
        }
    }

    /**
     * Further configures the connection and makes the actual request by
     * calling [process], while catching errors
     *
     * Returns the [TaskStatus]
     * */
    open suspend fun connectAndProcess(connection: HttpURLConnection): TaskStatus {
        var currentConnection = connection
        try {
            if (!task.isUploadTask() && !(task.isParallelDownloadTask() && isResume)) {
                var currentMethod = currentConnection.requestMethod
                var currentHeaders = currentConnection.requestProperties
                    .mapValues { it.value.lastOrNull() ?: "" }
                    .toMutableMap()
                var currentPostBytes =
                    if ((task.isDownloadTask() || task.isDataTask()) && task.post != null) {
                        // binary post holds one byte per character, so encode as Latin-1
                        task.post!!.toByteArray(
                            if (task.postIsBinary) Charsets.ISO_8859_1 else Charsets.UTF_8
                        )
                    } else {
                        null
                    }
                var redirects = 0
                val maxRedirects = 20
                while (true) {
                    if (currentPostBytes != null) {
                        val bytes = currentPostBytes
                        currentConnection.doOutput = true
                        currentConnection.setFixedLengthStreamingMode(bytes.size)
                        withContext(Dispatchers.IO) {
                            DataOutputStream(currentConnection.outputStream).use {
                                it.write(bytes)
                                it.flush()
                            }
                        }
                    }
                    val code = withContext(Dispatchers.IO) {
                        currentConnection.responseCode
                    }
                    if (code !in listOf(301, 302, 303, 307, 308)) {
                        break
                    }
                    val location = currentConnection.getHeaderField("Location")
                    if (location.isNullOrBlank()) {
                        break
                    }
                    val nextUrl = URL(currentConnection.url, location)
                    if (!isValidHttpUrl(nextUrl.toString())) {
                        currentConnection.disconnect()
                        throw MalformedURLException("Unsupported redirect URL scheme: ${nextUrl.protocol}")
                    }
                    if (currentConnection.url.protocol.equals("https", ignoreCase = true) &&
                        nextUrl.protocol.equals("http", ignoreCase = true)
                    ) {
                        currentConnection.disconnect()
                        throw ProtocolException("Refusing HTTPS to HTTP downgrade redirect")
                    }
                    redirects++
                    if (redirects > maxRedirects) {
                        currentConnection.disconnect()
                        throw ProtocolException("Too many follow-up requests: $redirects")
                    }
                    val convertToGet = when (code) {
                        303 -> !currentMethod.equals("GET", ignoreCase = true) &&
                            !currentMethod.equals("HEAD", ignoreCase = true)
                        301, 302 -> currentMethod.equals("POST", ignoreCase = true)
                        else -> false
                    }
                    if (convertToGet) {
                        currentMethod = "GET"
                        currentPostBytes = null
                        val iter = currentHeaders.keys.iterator()
                        while (iter.hasNext()) {
                            val k = iter.next()
                            if (k.equals("Content-Length", ignoreCase = true) ||
                                k.equals("Content-Type", ignoreCase = true) ||
                                k.equals("Content-Encoding", ignoreCase = true) ||
                                k.equals("Transfer-Encoding", ignoreCase = true)
                            ) {
                                iter.remove()
                            }
                        }
                    }
                    if (!isSameOrigin(currentConnection.url, nextUrl)) {
                        currentHeaders =
                            filterCrossOriginRedirectHeaders(currentHeaders).toMutableMap()
                    }
                    currentConnection.disconnect()
                    currentConnection = openConfiguredConnection(
                        url = nextUrl,
                        method = currentMethod,
                        headers = currentHeaders
                    )
                    activeConnection = currentConnection
                }
            }
            return process(currentConnection)
        } catch (e: Exception) {
            if (BDPlugin.canceledTaskIds.contains(task.taskId)) {
                Log.i(TAG, "Task ${task.taskId} was canceled, ignoring exception: ${e.message}")
                return TaskStatus.canceled
            }
            if (BDPlugin.pausedTaskIds.contains(task.taskId)) {
                Log.i(TAG, "Task ${task.taskId} was paused, ignoring exception: ${e.message}")
                return handlePause()
            }
            if (isTimedOut && !runInForeground) {
                Log.i(TAG, "Task ${task.taskId} timed out, ignoring exception: ${e.message}")
                return handleTimeout()
            }
            if (context.isTaskStopped) {
                // stopped by the system (e.g. constraint no longer met), not by
                // the user, so fail (as in [transferBytes]) to allow a retry
                Log.i(TAG, "Task ${task.taskId} was stopped, ignoring exception: ${e.message}")
                taskException = TaskException(
                    ExceptionType.general,
                    description = "Task was stopped by the system"
                )
                return TaskStatus.failed
            }

            setTaskException(e)
            when (e) {
                is SocketException, is SocketTimeoutException -> Log.i(
                    TAG,
                    "Socket exception for taskId ${task.taskId}: ${e.message}"
                )

                is IOException -> Log.w(
                    TAG,
                    "FileSystem/IO exception for taskId ${task.taskId}: ${e.message}"
                )

                is CancellationException -> {
                    if (BDPlugin.cancelUpdateSentForTaskId.containsKey(task.taskId)) {
                        Log.i(
                            TAG,
                            "Canceled task with id ${task.taskId}: ${e.message}"
                        )
                        return TaskStatus.canceled
                    } else {
                        Log.i(
                            TAG,
                            "WorkManager CancellationException for task with id ${task.taskId} without manual cancellation: failing task"
                        )
                        return TaskStatus.failed
                    }
                }

                else -> {
                    Log.w(
                        TAG,
                        "Error for taskId ${task.taskId}: ${e.message}\n${e.stackTraceToString()}"
                    )
                    taskException = TaskException(
                        ExceptionType.general, description =
                            "Error for url ${redactUrl(task.url)}: ${e.message}"
                    )
                }
            }
        } finally {
            // clean up remaining bytes tracking
            BDPlugin.remainingBytesToDownload.remove(task.taskId)
        }
        return TaskStatus.failed
    }

    /**
     * Handle a pause request that interrupted the task outside of [transferBytes]
     *
     * Returns the final [TaskStatus], which is [TaskStatus.paused] only if
     * resume data was posted. Overridden by subclasses that can pause
     */
    open suspend fun handlePause(): TaskStatus {
        BDPlugin.pausedTaskIds.remove(task.taskId)
        taskException = TaskException(
            ExceptionType.resume,
            description = "Task was paused but cannot resume"
        )
        return TaskStatus.failed
    }

    /**
     * Handle a timeout that interrupted the task outside of [transferBytes]
     *
     * Returns the final [TaskStatus], never the special [TaskStatus.enqueued].
     * Overridden by subclasses that can resume after a timeout
     */
    open suspend fun handleTimeout(): TaskStatus {
        taskException = TaskException(ExceptionType.connection, description = "Task timed out")
        return TaskStatus.failed
    }

    /**
     * Process the [task] using the [connection]
     *
     * Returns the [TaskStatus]
     *
     * Overridden by subclasses
     */
    open suspend fun process(
        connection: HttpURLConnection
    ): TaskStatus {
        throw NotImplementedError()
    }

    /**
     * Transfer all bytes from [inputStream] to [outputStream] and provide
     * progress updates for the [task]
     *
     * Will return [TaskStatus.canceled], [TaskStatus.paused], [TaskStatus.failed],
     * [TaskStatus.complete], or special [TaskStatus.enqueued] which signals the task timed out
     *
     * [contentLength] is used to calculate progress. If [contentLength] is 0, no progress updates
     * will be provided
     */
    suspend fun transferBytes(
        inputStream: InputStream, outputStream: OutputStream, contentLength: Long, task: Task
    ): TaskStatus {
        val dataBuffer = ByteArray(bufferSize)
        var numBytes: Int
        return withContext(Dispatchers.Default) {
            var readerJob: Job? = null
            var testerJob: Job? = null
            val doneCompleter = CompletableDeferred<TaskStatus>()
            try {
                readerJob = launch(Dispatchers.IO) {
                    try {
                        while (inputStream.read(
                                dataBuffer, 0,
                                bufferSize
                            )
                                .also { numBytes = it } != -1
                        ) {
                            if (!isActive) {
                                doneCompleter.complete(TaskStatus.failed)
                                break
                            }
                            if (numBytes > 0) {
                                outputStream.write(dataBuffer, 0, numBytes)
                                bytesTotal += numBytes
                                val remainingBytes =
                                    BDPlugin.remainingBytesToDownload[task.taskId]
                                if (remainingBytes != null) {
                                    BDPlugin.remainingBytesToDownload[task.taskId] =
                                        maxOf(0L, remainingBytes - numBytes)
                                }
                            }
                            val expectedFileSize = contentLength + startByte
                            val progress = doubleMin(
                                (bytesTotal + startByte).toDouble() / expectedFileSize,
                                0.999
                            )
                            if (contentLength > 0 && shouldSendProgressUpdate(
                                    progress,
                                    currentTimeMillis()
                                )
                            ) {
                                updateProgressAndNotify(progress, expectedFileSize, task)
                            }
                        }
                        doneCompleter.complete(TaskStatus.complete)
                    } catch (e: Exception) {
                        if (!doneCompleter.isCompleted) {
                            doneCompleter.completeExceptionally(e)
                        }
                    }
                }
                testerJob = launch {
                    while (isActive) {
                        // check if task is canceled, stopped, paused or timed out.
                        // Complete doneCompleter BEFORE disconnecting activeConnection so
                        // readerJob's resulting SocketException cannot beat testerJob.
                        if (isTaskCanceled()) {
                            doneCompleter.complete(TaskStatus.canceled)
                            activeConnection?.disconnect()
                            break
                        }
                        if (context.isTaskStopped) {
                            val stoppedStatus =
                                if (isTaskCanceled()) TaskStatus.canceled else TaskStatus.failed
                            Log.w(TAG, "Task ${task.taskId} stopped")
                            doneCompleter.complete(stoppedStatus)
                            activeConnection?.disconnect()
                            break
                        }
                        // 'pause' is signalled by adding the taskId to a static list
                        if (BDPlugin.pausedTaskIds.contains(task.taskId)) {
                            doneCompleter.complete(TaskStatus.paused)
                            activeConnection?.disconnect()
                            break
                        }
                        if (isTimedOut && !runInForeground) {
                            // special use of .enqueued status, see [processDownload]
                            doneCompleter.complete(TaskStatus.enqueued)
                            activeConnection?.disconnect()
                            break
                        }
                        delay(100)
                    }
                }
                return@withContext doneCompleter.await()
            } catch (e: Exception) {
                if (isTaskCanceled()) {
                    return@withContext TaskStatus.canceled
                }
                if (BDPlugin.pausedTaskIds.contains(task.taskId)) {
                    return@withContext TaskStatus.paused
                }
                Log.i(TAG, "Exception for taskId ${task.taskId}: $e")
                setTaskException(e)
                return@withContext TaskStatus.failed
            } finally {
                readerJob?.cancelAndJoin()
                testerJob?.cancelAndJoin()
            }
        }
    }

    /**
     * Returns true if [currentProgress] > [lastProgressUpdate] + 2% and
     * [now] > [nextProgressUpdateTime], or if there was progress and
     * [now] > [nextProgressUpdateTime] + 2 seconds
     */
    open fun shouldSendProgressUpdate(currentProgress: Double, now: Long): Boolean {
        return (currentProgress - lastProgressUpdate > 0.02 &&
                now > nextProgressUpdateTime) || (currentProgress > lastProgressUpdate &&
                now > nextProgressUpdateTime + 2000)
    }

    /**
     * Calculate network speed and time remaining, then post an update
     * to the Dart side and update the 'running' notification
     *
     * Mst be called at the appropriate frequency, and will update
     * [lastProgressUpdate] and [nextProgressUpdateTime]
     */
    suspend fun updateProgressAndNotify(
        progress: Double,
        expectedFileSize: Long,
        task: Task
    ) {
        val now = currentTimeMillis()
        if (task.isParallelDownloadTask() && expectedFileSize > 0) {
            // approximate based on aggregate progress
            bytesTotal = (progress * expectedFileSize).toLong()
        }
        val timeSinceLastUpdate = now - lastProgressUpdateTime
        // updates within the same millisecond (e.g. from parallel download chunks) would
        // divide by zero and make networkSpeed NaN or Infinity, so they keep the current
        // speed, and their bytes count towards the next update
        if (timeSinceLastUpdate > 0) {
            lastProgressUpdateTime = now
            val bytesSinceLastUpdate = bytesTotal - bytesTotalAtLastProgressUpdate
            bytesTotalAtLastProgressUpdate = bytesTotal
            val currentNetworkSpeed: Double =
                if (timeSinceLastUpdate > 3600000 || bytesSinceLastUpdate < 0)
                    -1.0 else bytesSinceLastUpdate / (timeSinceLastUpdate * 1000.0)
            networkSpeed = when {
                currentNetworkSpeed == -1.0 -> -1.0
                networkSpeed == -1.0 -> currentNetworkSpeed
                else -> (networkSpeed * 3.0 + currentNetworkSpeed) / 4.0
            }
        } else if (timeSinceLastUpdate < 0) {
            lastProgressUpdateTime = now // clock moved backwards
        }
        val remainingBytes = (1 - progress) * expectedFileSize
        val timeRemainingMillis =
            if (networkSpeed > 0 && networkSpeed.isFinite() && expectedFileSize > 0 && remainingBytes >= 0) {
                remainingBytes / networkSpeed / 1000.0
            } else {
                -1000.0
            }
        val timeRemaining: Long =
            if (timeRemainingMillis.isFinite() &&
                timeRemainingMillis >= Long.MIN_VALUE.toDouble() &&
                timeRemainingMillis < Long.MAX_VALUE.toDouble()
            ) {
                timeRemainingMillis.toLong()
            } else {
                -1000L
            }
        // update progress and notification
        processProgressUpdate(
            task,
            progress,
            prefs,
            expectedFileSize,
            networkSpeed,
            timeRemaining,
            context = context.appContext
        )
        context.updateNotification(
            task,
            TaskStatus.running,
            progress, timeRemaining
        )
        lastProgressUpdate = progress
        nextProgressUpdateTime = currentTimeMillis() + 500
    }


    /**
     * Determine if this task should run in the foreground
     *
     * Based on [canRunInForeground] and [contentLength] > [runInForegroundFileSize]
     */
    fun determineRunInForeground(task: Task, contentLength: Long) {
        if (context is UIDTJobService.UIDTJobContext) {
            Log.i(TAG, "TaskId ${task.taskId} will run in foreground (UIDT)")
            return
        }
        val wasRunInForeground = runInForeground
        runInForeground =
            canRunInForeground && contentLength > (runInForegroundFileSize.toLong() shl 20)
        if (runInForeground) {
            Log.i(TAG, "TaskId ${task.taskId} will run in foreground")
            if (!wasRunInForeground) {
                CoroutineScope(Dispatchers.Default).launch {
                    context.updateNotification(task, TaskStatus.running)
                }
            }
        }
    }


    /**
     * Return the response's error content as a String, or null if unable
     */
    fun responseErrorContent(connection: HttpURLConnection): String? {
        try {
            return readBoundedUtf8String(connection.errorStream, maxErrorBodyBytes)
        } catch (e: Exception) {
            Log.i(
                TAG,
                "Could not read response error content from httpResponseCode ${connection.responseCode}: $e"
            )
        }
        return null
    }

    /**
     * Set the [taskException] variable based on Exception [e]
     */
    private fun setTaskException(e: Any) {
        var exceptionType = ExceptionType.general
        if (e is IOException) {
            exceptionType = ExceptionType.fileSystem
        }
        if (e is SocketException || e is SocketTimeoutException) {
            exceptionType = ExceptionType.connection
        }
        taskException = TaskException(exceptionType, description = e.toString())
    }

    /**
     * Extract content type from [headers] and set [mimeType] and [charSet]
     */
    fun extractContentType(headers: MutableMap<String, MutableList<String>>) {
        val contentType = headers["content-type"]?.first()
        if (contentType != null) {
            val regEx = Regex("""(.*);\s*charset\s*=(.*)""")
            val match = regEx.find(contentType)
            if (match != null) {
                mimeType = match.groups[1]?.value
                charSet = match.groups[2]?.value
            } else {
                mimeType = contentType
            }
        }
    }

    /**
     * Extract headers from response [headers] and store in [responseHeaders]
     *
     * Required because the headers object has a List<String> for each key,
     * whereas the Dart convention separates values under the same key by
     * concatenating them, separated by a comma and a space.
     *
     * This method sets the global responseHeaders field based on the Dart
     * convention.
     */
    fun extractResponseHeaders(headers: MutableMap<String, MutableList<String>>) {
        responseHeaders = headers.mapValues { it.value.joinToString() }
    }
}

/**
 * Returns a [task] that may be modified through callbacks
 *
 * Callbacks would be attached to the task via its [Task.options] property, and if
 * present will be invoked by starting a taskDispatcher on a background isolate, then
 * sending the callback request via the MethodChannel
 *
 * First test is for auth refresh (the onAuth callback), then the onStart callback. Both
 * callbacks run in a Dart isolate, and may return a modified task, which will be used
 * for the actual task execution
 */
suspend fun getModifiedTask(context: Context, task: Task): Task {
    var authTask: Task? = null
    val auth = task.options?.auth
    if (auth != null) {
        // Refresh token if needed
        if (auth.isTokenExpired() && auth.hasOnAuthCallback()) {
            val refreshedTask = withContext(Dispatchers.IO) {
                Callbacks.invokeOnAuthCallback(context, task)
            }
            if (refreshedTask != null) {
                authTask = task.copyWith(
                    url = refreshedTask.url,
                    urls = refreshedTask.urls,
                    headers = refreshedTask.headers,
                    options = refreshedTask.options ?: task.options
                )
            }
        }
        authTask = authTask ?: task // Either original or newly authorized
        val newAuth = authTask.options?.auth ?: return authTask
        // Insert query parameters and headers
        val queryParams = newAuth.getExpandedAccessQueryParams()
        val uri = newAuth.addOrUpdateQueryParams(
            url = authTask.url,
            queryParams = queryParams
        )
        val updatedUrls = authTask.urls.map {
            newAuth.addOrUpdateQueryParams(
                url = it,
                queryParams = queryParams
            ).toString()
        }
        val headers =
            authTask.headers.toMutableMap().apply { putAll(newAuth.getExpandedAccessHeaders()) }
        authTask = authTask.copyWith(
            url = uri.toString(),
            urls = updatedUrls,
            headers = headers
        )
    }
    authTask = authTask ?: task
    if (task.options?.hasOnStartCallback() != true) {
        return authTask
    }
    // onStart callback
    val modifiedTask = withContext(Dispatchers.IO) {
        Callbacks.invokeOnTaskStartCallback(context, authTask)
    }
    return if (modifiedTask != null) {
        authTask.copyWith(
            url = modifiedTask.url,
            urls = modifiedTask.urls,
            headers = modifiedTask.headers
        )
    } else {
        authTask
    }
}

/**
 * Returns the length of the [string] in bytes when utf-8 encoded
 */
fun lengthInBytes(string: String): Int {
    return string.toByteArray().size
}
