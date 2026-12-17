package com.bbflight.background_downloader

import android.app.Notification
import android.app.job.JobParameters
import android.app.job.JobService
import android.content.Context
import android.os.Build
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.coroutines.coroutineContext

class UIDTJobService : JobService() {

    internal val jobs = java.util.concurrent.ConcurrentHashMap<Int, Job>()
    internal val jobContexts = java.util.concurrent.ConcurrentHashMap<Int, UIDTJobContext>()
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onStartJob(params: JobParameters?): Boolean {
        Log.d(TaskRunner.TAG, "Starting UIDT JobService")
        if (params == null) return false

        val extras = params.extras
        val jobContext = UIDTJobContext(this, params)
        val inputTaskId = extras.getString(TransferWorker.keyTaskId)
        var trackedGeneration = 0L
        try {
            if (inputTaskId != null) {
                val expectedGen = extras.getLong(TransferWorker.keyGeneration, 0L)
                val row = TaskStoreProvider.getInstance(applicationContext).getTask(inputTaskId)
                if (row == null ||
                    row.state != TaskState.running ||
                    (expectedGen != 0L && row.generation != expectedGen)
                ) {
                    Log.i(
                        TaskRunner.TAG,
                        "Skipping UIDT job for taskId $inputTaskId gen $expectedGen " +
                            "(store state=${row?.state}, gen=${row?.generation})"
                    )
                    return false
                }
                trackedGeneration = row.generation
                jobContext.task = bdJson.decodeFromString(row.taskJson)
                jobContext.notificationConfigJsonString = row.notificationConfigJson
                if (jobContext.notificationConfigJsonString != null) {
                    jobContext.notificationConfig = bdJson.decodeFromString(jobContext.notificationConfigJsonString!!)
                }
                jobContext.rowResumeData = row.resumeDataJson?.let {
                    runCatching { bdJson.decodeFromString<ResumeData>(it) }.getOrNull()
                }
                jobContext.generation = row.generation
            } else {
                val taskJson = extras.getString(TransferWorker.keyTask)
                if (taskJson == null) {
                    Log.e(TaskRunner.TAG, "Task JSON not found in job parameters")
                    return false
                }
                jobContext.task = bdJson.decodeFromString(taskJson)
                jobContext.notificationConfigJsonString = extras.getString(TransferWorker.keyNotificationConfig)
                if (jobContext.notificationConfigJsonString != null) {
                    jobContext.notificationConfig = bdJson.decodeFromString(jobContext.notificationConfigJsonString!!)
                }
                jobContext.generation = 0L
            }
        } catch (e: Exception) {
            Log.e(TaskRunner.TAG, "Failed to decode task or notification config: $e")
            serviceScope.launch {
                TaskCoordinator.cleanupLeakedRunningRow(applicationContext, inputTaskId, trackedGeneration)
            }
            return false
        }

        val runner = TaskRunnerFactory.create(jobContext, jobContext.task) ?: run {
            Log.e(TaskRunner.TAG, "Unknown task type: ${jobContext.task.taskType}")
            serviceScope.launch {
                TaskCoordinator.cleanupLeakedRunningRow(applicationContext, inputTaskId, trackedGeneration)
            }
            return false
        }

        jobContexts[params.jobId] = jobContext
        ActiveTransferRegistry.register(
            taskId = jobContext.task.taskId,
            generation = jobContext.generation,
            host = jobContext.task.host(),
            group = jobContext.task.group,
            isUidt = true
        )
        val job = serviceScope.launch {
            try {
                runner.run()
                Log.d(TaskRunner.TAG, "UIDT JobService finished for taskId ${jobContext.task.taskId}")
            } finally {
                withContext(NonCancellable) {
                    NotificationService.beforeUIDTJobFinished(jobContext)
                }
                val currentJob = coroutineContext[Job]
                if (currentJob != null) {
                    jobs.remove(params.jobId, currentJob)
                }
                jobContexts.remove(params.jobId, jobContext)
                ActiveTransferRegistry.unregister(jobContext.task.taskId, jobContext.generation)
                if (!jobContext.isStopped) {
                    jobFinished(params, false) // retries managed internally
                }
                NotificationService.onUIDTJobFinished(jobContext)
            }
        }
        jobs[params.jobId] = job

        return true // Work is still running on background thread
    }

    override fun onStopJob(params: JobParameters?): Boolean {
        Log.i(TaskRunner.TAG, "Stopping UIDT JobService")
        if (params != null) {
            jobContexts[params.jobId]?.isStopped = true
            jobs.remove(params.jobId)?.cancel()
            jobContexts.remove(params.jobId)
        }
        return false // Do not reschedule automatically; background_downloader manages retries internally
    }

    /**
     * Context for a single job execution, holding the state for that specific task/job
     */
    internal class UIDTJobContext(val service: JobService, val params: JobParameters) : UIDTNotificationTarget {
        // TaskJobContext Properties
        override lateinit var task: Task
        override var notificationConfig: NotificationConfig? = null
        override var notificationId: Int = 0
        override var notificationProgress: Double = 2.0
        override var networkSpeed: Double = -1.0
        override var taskCanResume: Boolean = false
        override var notificationConfigJsonString: String? = null
        override var generation: Long = 0L
        internal var rowResumeData: ResumeData? = null
        override val runId: String? = null
        override var runInForeground: Boolean
            get() = true
            set(_) {} // UIDT always runs in foreground service

        @Volatile
        var isStopped: Boolean = false

        @Volatile
        override var isFinishing: Boolean = false

        @Volatile
        override var pendingTerminalNotification: PendingTerminalNotification? = null

        private val notificationLock = Any()

        @Volatile
        private var foregroundNotificationId: Int = 0

        @Volatile
        private var foregroundNotification: Notification? = null

        override val appContext: Context
            get() = service.applicationContext

        override val isTaskStopped: Boolean
            get() = isStopped || !isActive

        override val isActive: Boolean
            get() = !isStopped && !isFinishing && ((service as? UIDTJobService)?.jobs?.get(params.jobId)?.isActive ?: true)


        override fun getInputLong(key: String, defaultValue: Long): Long {
            if (key == TransferWorker.keyStartByte) {
                rowResumeData?.let { return it.requiredStartByte }
            }
            return params.extras.getLong(key, defaultValue)
        }

        override fun getInputString(key: String): String? {
            rowResumeData?.let { resume ->
                when (key) {
                    TransferWorker.keyResumeDataData -> return resume.data
                    TransferWorker.keyETag -> return resume.eTag
                }
            }
            return params.extras.getString(key)
        }

        override suspend fun setForegroundNotification(
            notificationId: Int,
            notification: Notification,
            notificationType: Int
        ) {
            synchronized(notificationLock) {
                if (isStopped || isFinishing) return
                if (Build.VERSION.SDK_INT >= 34) {
                    service.setNotification(
                        params,
                        notificationId,
                        notification,
                        JobService.JOB_END_NOTIFICATION_POLICY_DETACH
                    )
                    foregroundNotificationId = notificationId
                    foregroundNotification = notification
                } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    service.startForeground(notificationId, notification, notificationType)
                } else {
                    service.startForeground(notificationId, notification)
                }
            }
        }

        override fun markNotificationForRemovalOnJobEnd(notificationId: Int): Boolean {
            if (Build.VERSION.SDK_INT < 34) return false
            synchronized(notificationLock) {
                if (isStopped) return false
                val notification = foregroundNotification ?: return false
                if (foregroundNotificationId != notificationId) return false
                return try {
                    notification.flags = notification.flags or Notification.FLAG_ONLY_ALERT_ONCE
                    service.setNotification(
                        params,
                        notificationId,
                        notification,
                        JobService.JOB_END_NOTIFICATION_POLICY_REMOVE
                    )
                    true
                } catch (e: Exception) {
                    Log.w(TaskRunner.TAG, "Could not mark UIDT notification for removal: ${e.message}")
                    false
                }
            }
        }

        override fun setFinalNotification(
            notificationId: Int,
            notification: Notification,
            jobEndNotificationPolicy: Int
        ): Boolean {
            if (Build.VERSION.SDK_INT < 34) return false
            synchronized(notificationLock) {
                if (isStopped) return false
                return try {
                    service.setNotification(
                        params,
                        notificationId,
                        notification,
                        jobEndNotificationPolicy
                    )
                    foregroundNotificationId = notificationId
                    foregroundNotification = notification
                    true
                } catch (e: Exception) {
                    Log.w(TaskRunner.TAG, "Could not set final UIDT notification: ${e.message}")
                    false
                }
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
            if (Build.VERSION.SDK_INT >= 34 && !isStopped && !isFinishing) {
                try {
                    service.updateEstimatedNetworkBytes(params, downloadBytes, uploadBytes)
                } catch (e: Exception) {
                    Log.w(TaskRunner.TAG, "Could not update estimated network bytes: ${e.message}")
                }
            }
        }
    }
}
