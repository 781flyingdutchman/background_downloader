package com.bbflight.background_downloader

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.ForegroundInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext

/**
 * Shared factory creating the concrete [TaskRunner] for any [Task.taskType].
 */
internal object TaskRunnerFactory {
    fun create(context: TaskJobContext, task: Task): TaskRunner? = when (task.taskType) {
        "DownloadTask", "UriDownloadTask" -> DownloadTaskRunner(context)
        "UploadTask", "UriUploadTask", "MultiUploadTask" -> UploadTaskRunner(context)
        "DataTask" -> DataTaskRunner(context)
        "ParallelDownloadTask" -> ParallelDownloadTaskRunner(context)
        else -> null
    }
}

/**
 * Unified WorkManager worker that executes any queued or direct transfer task, hydrated from
 * [TaskStore] using `(taskId, generation)` (with fallback to legacy full-JSON `inputData` for
 * pre-upgrade WorkManager jobs).
 */
@Suppress("ConstPropertyName")
open class TransferWorker(
    val context: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(context, workerParams), TaskJobContext {

    companion object {
        const val keyTaskId = "taskId"
        const val keyGeneration = "generation"
        const val keyTask = "Task"
        const val keyNotificationConfig = "notificationConfig"
        const val keyResumeDataData = "tempFilename"
        const val keyStartByte = "startByte"
        const val keyETag = "eTag"
        const val bufferSize = 2 shl 12

        /** Converts [Task] to JSON string representation */
        fun taskToJsonString(task: Task): String = TaskRunner.taskToJsonString(task)

        /**
         * Processes a change in status for the task, delegating to [TaskRunner.processStatusUpdate]
         */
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
            context: Context
        ) {
            TaskRunner.processStatusUpdate(
                task,
                status,
                prefs,
                taskException,
                responseBody,
                responseHeaders,
                responseStatusCode,
                mimeType,
                charSet,
                context
            )
        }
    }

    override val appContext: Context
        get() = applicationContext
    override val runId: String
        get() = id.toString()

    // TaskJobContext mutable properties
    override lateinit var task: Task
    override var notificationConfig: NotificationConfig? = null
    override var notificationId: Int = 0
    override var notificationProgress: Double = 2.0 // indeterminate
    override var networkSpeed: Double = -1.0
    override var taskCanResume: Boolean = false
    override var notificationConfigJsonString: String? = null
    override var runInForeground: Boolean = false
    override var generation: Long = 0L

    private var rowResumeData: ResumeData? = null

    override val isTaskStopped: Boolean
        get() = isStopped

    override val isActive: Boolean
        get() = !isTaskStopped

    override fun getInputLong(key: String, defaultValue: Long): Long {
        if (key == keyStartByte) {
            rowResumeData?.let { return it.requiredStartByte }
        }
        return inputData.getLong(key, defaultValue)
    }

    override fun getInputString(key: String): String? {
        rowResumeData?.let { resume ->
            when (key) {
                keyResumeDataData -> return resume.data
                keyETag -> return resume.eTag
            }
        }
        return inputData.getString(key)
    }

    override suspend fun setForegroundNotification(
        notificationId: Int,
        notification: Notification,
        notificationType: Int
    ) {
        try {
            setForeground(ForegroundInfo(notificationId, notification, notificationType))
        } catch (e: IllegalStateException) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                e is ForegroundServiceStartNotAllowedException
            ) {
                throw e
            }
            Log.d("TransferWorker", "Ignoring setForeground: worker already completed. ${e.message}")
        }
    }

    override suspend fun updateNotification(
        task: Task,
        status: TaskStatus,
        progress: Double,
        timeRemaining: Long
    ) {
        NotificationService.updateNotification(this, status, progress, timeRemaining)
    }

    override fun updateEstimatedNetworkBytes(downloadBytes: Long, uploadBytes: Long) {
        // No-op for TransferWorker
    }

    override suspend fun doWork(): Result {
        val inputTaskId = inputData.getString(keyTaskId)
        var trackedGeneration = 0L
        return try {
            if (inputTaskId != null) {
                val expectedGen = inputData.getLong(keyGeneration, 0L)
                val store = TaskStoreProvider.getInstance(applicationContext)
                val row = store.getTask(inputTaskId)
                if (row == null ||
                    row.state != TaskState.running ||
                    (expectedGen != 0L && row.generation != expectedGen)
                ) {
                    Log.i(
                        BDPlugin.TAG,
                        "Skipping TransferWorker for taskId $inputTaskId gen $expectedGen " +
                            "(store state=${row?.state}, gen=${row?.generation})"
                    )
                    return Result.success()
                }
                trackedGeneration = row.generation
                task = bdJson.decodeFromString(row.taskJson)
                notificationConfigJsonString = row.notificationConfigJson
                notificationConfig = notificationConfigJsonString?.let {
                    bdJson.decodeFromString(it)
                }
                rowResumeData = row.resumeDataJson?.let {
                    runCatching { bdJson.decodeFromString<ResumeData>(it) }.getOrNull()
                }
                generation = row.generation
            } else {
                // Legacy WorkManager payload compatibility (pre-v2 jobs)
                val taskJson = inputData.getString(keyTask) ?: return Result.failure()
                task = bdJson.decodeFromString(taskJson)
                notificationConfigJsonString = inputData.getString(keyNotificationConfig)
                notificationConfig = notificationConfigJsonString?.let {
                    bdJson.decodeFromString(it)
                }
                generation = 0L
                if (runAttemptCount > 0 && skipLegacyReRun()) {
                    return Result.success()
                }
            }

            runInForeground = false
            val runner = createRunner() ?: run {
                Log.e(BDPlugin.TAG, "Unknown task type: ${task.taskType}")
                withContext(NonCancellable) {
                    TaskCoordinator.cleanupLeakedRunningRow(applicationContext, inputTaskId, trackedGeneration)
                }
                return Result.failure()
            }
            runner.run()
            Result.success()
        } catch (e: Exception) {
            Log.e(BDPlugin.TAG, "TransferWorker failed: $e")
            withContext(NonCancellable) {
                TaskCoordinator.cleanupLeakedRunningRow(applicationContext, inputTaskId, trackedGeneration)
            }
            Result.failure()
        }
    }

    private suspend fun skipLegacyReRun(): Boolean {
        val row = TaskStoreProvider.getInstance(applicationContext).getTask(task.taskId)
        val hasActiveRow = row != null && row.state == TaskState.running
        val otherUnfinished = withContext(Dispatchers.IO) {
            runCatching {
                WorkManager.getInstance(applicationContext)
                    .getWorkInfosByTag("taskId=${task.taskId}").get()
            }.getOrDefault(emptyList())
        }.any { !it.state.isFinished && it.id != id }
        return otherUnfinished || !hasActiveRow
    }

    open fun createRunner(): TaskRunner? = TaskRunnerFactory.create(this, task)
}
