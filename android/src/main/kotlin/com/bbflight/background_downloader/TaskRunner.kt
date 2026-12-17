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
    val generation: Long
        get() = 0L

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
            TaskCoordinator.emitStatusUpdate(
                task = task,
                status = status,
                prefs = prefs,
                taskException = taskException,
                responseBody = responseBody,
                responseHeaders = responseHeaders,
                responseStatusCode = responseStatusCode,
                mimeType = mimeType,
                charSet = charSet,
                context = context
            )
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
            TaskCoordinator.emitProgressUpdate(
                task = task,
                progress = progress,
                prefs = prefs,
                expectedFileSize = expectedFileSize,
                downloadSpeed = downloadSpeed,
                timeRemaining = timeRemaining,
                context = context
            )
        }

        /**
         * Record whether [task] supports pause/resume natively
         */
        suspend fun processCanResume(task: Task, canResume: Boolean) {
            if (task.logicalParentId() != null) return
            BDPlugin.setTaskCanResume(task.taskId, canResume)
        }

        /**
         * Process resume information by storing [resumeData] natively in [TaskStore].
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
                TaskCoordinator.putResumeData(context, resumeData)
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
    private var foregroundNotifJob: Job? = null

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
                } catch (t: Throwable) {
                    timeoutJob.cancel()
                    withContext(NonCancellable) {
                        val isCanceled = t is CancellationException || isTaskCanceled()
                        TaskCoordinator.onTransferFinished(
                            context = context.appContext,
                            task = task,
                            generation = context.generation,
                            status = if (isCanceled) TaskStatus.canceled else TaskStatus.failed,
                            taskException = if (isCanceled) {
                                null
                            } else {
                                TaskException(
                                    ExceptionType.general,
                                    description = t.message ?: "beforeTaskStart callback failed"
                                )
                            },
                            notificationConfigJsonString = context.notificationConfigJsonString
                                ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
                        )
                    }
                    throw t
                }
                if (statusUpdate != null) {
                    Log.i(
                        TAG,
                        "TaskId ${task.taskId} interrupted by beforeTaskStart callback"
                    )
                    try {
                        TaskCoordinator.onTransferFinished(
                            context = context.appContext,
                            task = task,
                            generation = context.generation,
                            status = statusUpdate.taskStatus,
                            taskException = statusUpdate.exception,
                            responseBody = statusUpdate.responseBody,
                            responseHeaders = statusUpdate.responseHeaders,
                            responseStatusCode = statusUpdate.responseStatusCode,
                            mimeType = statusUpdate.mimeType,
                            charSet = statusUpdate.charSet,
                            notificationConfigJsonString = context.notificationConfigJsonString
                                ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                            retryResumeData = pendingRetryResumeData
                        )
                    } finally {
                        timeoutJob.cancel()
                    }
                    return@withContext // task interrupted
                }
            }

            var status = TaskStatus.failed
            ActiveTransferRegistry.register(
                taskId = task.taskId,
                generation = context.generation,
                host = task.host(),
                group = task.group,
                isUidt = context is UIDTJobService.UIDTJobContext
            )
            try {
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
                TaskCoordinator.emitStatusUpdate(task, TaskStatus.running, prefs, context = context.appContext)
                if (!isResume) {
                    TaskCoordinator.emitProgressUpdate(task, 0.0, prefs, context = context.appContext)
                }
                context.updateNotification(task, TaskStatus.running)
                status = doTask()
            } catch (e: Exception) {
                Log.w(TAG, "TaskRunner.run execution failed for taskId ${task.taskId}: $e")
                if (isTaskCanceled()) {
                    status = TaskStatus.canceled
                } else {
                    setTaskException(e)
                }
            } finally {
                timeoutJob.cancel()
                foregroundNotifJob?.cancel()
                withContext(NonCancellable) {
                    ActiveTransferRegistry.setCancelHook(task.taskId, context.generation, null)
                    val finalStatus = if (status != TaskStatus.complete && isTaskCanceled()) {
                        taskException = null
                        TaskStatus.canceled
                    } else {
                        status
                    }
                    val outcome = TaskCoordinator.onTransferFinished(
                        context = context.appContext,
                        task = task,
                        generation = context.generation,
                        status = finalStatus,
                        taskException = taskException,
                        responseBody = responseBody,
                        responseHeaders = responseHeaders,
                        responseStatusCode = responseStatusCode,
                        mimeType = mimeType,
                        charSet = charSet,
                        notificationConfigJsonString = notificationConfigJsonString
                            ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                        retryResumeData = pendingRetryResumeData
                    )
                    val rowAfter = TaskStoreProvider.getInstance(context.appContext).getTask(task.taskId)
                    if (!outcome.willRetry &&
                        !outcome.reEnqueued &&
                        task.logicalParentId() == null &&
                        (!outcome.stale || (finalStatus == TaskStatus.canceled && rowAfter == null))
                    ) {
                        // Update notification unless retrying, re-enqueued, superseded by a newer generation run,
                        // or owned by a parent LogicalTask (which updates/removes the shared notification).
                        context.updateNotification(task, finalStatus)
                    }
                    val runId = context.runId
                    if (context.isTaskStopped && runId != null) {
                        // WorkManager sets a worker it stopped back to ENQUEUED and runs it again
                        // later, outside the holding queue. Cancel this specific workId if not yet canceled.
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

    private fun isTaskCanceled(): Boolean {
        val row = TaskStoreProvider.getInstance(context.appContext).getTask(task.taskId)
        return row == null ||
            row.state != TaskState.running ||
            (context.generation != 0L && row.generation != context.generation)
    }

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
            ActiveTransferRegistry.setCancelHook(task.taskId, context.generation) {
                activeConnection?.disconnect()
            }
            try {
                return connectAndProcessUntilCanceled(initialConnection)
            } finally {
                ActiveTransferRegistry.setCancelHook(task.taskId, context.generation, null)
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
            if (isTaskCanceled()) {
                Log.i(TAG, "Task ${task.taskId} was canceled, ignoring exception: ${e.message}")
                return TaskStatus.canceled
            }
            if (ActiveTransferRegistry.isPauseRequested(task.taskId, context.generation)) {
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
                    if (isTaskCanceled()) {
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
                        if (ActiveTransferRegistry.isPauseRequested(task.taskId, context.generation)) {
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
                if (ActiveTransferRegistry.isPauseRequested(task.taskId, context.generation)) {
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
        if (task.logicalParentId() == null) {
            context.updateNotification(
                task,
                TaskStatus.running,
                progress, timeRemaining
            )
        }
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
                foregroundNotifJob?.cancel()
                foregroundNotifJob = TaskCoordinator.scope.launch {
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
