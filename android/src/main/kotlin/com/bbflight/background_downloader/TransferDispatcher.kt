package com.bbflight.background_downloader

import android.Manifest
import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.PersistableBundle
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.preference.PreferenceManager
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import java.net.MalformedURLException
import java.net.URLDecoder
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlin.math.min

/**
 * Lightweight enqueue payload preserved for `NotificationService.registerEnqueue`, [WiFi], and
 * download timeout resume.
 */
data class EnqueueItem(
    val context: Context,
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val resumeData: ResumeData? = null,
    val created: Long = System.currentTimeMillis(),
    val plugin: BDPlugin? = null
) {
    suspend fun reEnqueue(afterDelayMillis: Long = 1000) {
        val elapsedMillis = System.currentTimeMillis() - created
        if (elapsedMillis < afterDelayMillis) {
            delay(afterDelayMillis - elapsedMillis)
        }
        TaskCoordinator.submit(
            context = context,
            task = task,
            notificationConfigJsonString = notificationConfigJsonString,
            resumeData = resumeData,
            isResume = resumeData != null,
            plugin = plugin
        )
    }
}

internal data class TransferFinishedOutcome(
    val stale: Boolean = false,
    val willRetry: Boolean = false,
    val finalStatus: TaskStatus,
    val reEnqueued: Boolean = false
)

/**
 * Dispatches OS transfer jobs (`WorkManager` / `UIDTJobService`) and delayed wakeup jobs
 * (`DelayedWakeWorker`) with compact `(taskId, generation)` payloads.
 */
internal object TransferDispatcher {

    fun shouldUseUidtJobScheduler(
        taskPriority: Int,
        hasRunningNotification: Boolean,
        sdkInt: Int,
        hasRunUserInitiatedJobsPermission: Boolean,
        canRunUserInitiatedJobs: Boolean
    ): Boolean =
        taskPriority == 0 &&
            hasRunningNotification &&
            sdkInt >= 34 &&
            hasRunUserInitiatedJobsPermission &&
            canRunUserInitiatedJobs

    fun shouldUseUidtJobScheduler(
        context: Context,
        taskPriority: Int,
        notificationConfigJsonString: String?
    ): Boolean {
        if (taskPriority != 0 || notificationConfigJsonString == null) {
            return false
        }
        val notificationConfig = runCatching {
            bdJson.decodeFromString<NotificationConfig>(notificationConfigJsonString)
        }.getOrNull() ?: return false
        if (notificationConfig.running == null || Build.VERSION.SDK_INT < 34) {
            return false
        }
        val hasPerm = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.RUN_USER_INITIATED_JOBS
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasPerm) {
            Log.w(
                BDPlugin.TAG,
                "Priority 0 task with running notification cannot use UIDT: RUN_USER_INITIATED_JOBS permission missing. Falling back to WorkManager."
            )
            return false
        }
        val jobScheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        val canRunUidt = try {
            jobScheduler.canRunUserInitiatedJobs()
        } catch (e: Exception) {
            Log.w(BDPlugin.TAG, "Could not check canRunUserInitiatedJobs: $e")
            true
        }
        if (!canRunUidt) {
            Log.w(
                BDPlugin.TAG,
                "Priority 0 task with running notification cannot use UIDT: OS denied canRunUserInitiatedJobs(). Falling back to WorkManager."
            )
            return false
        }
        return shouldUseUidtJobScheduler(
            taskPriority = taskPriority,
            hasRunningNotification = true,
            sdkInt = Build.VERSION.SDK_INT,
            hasRunUserInitiatedJobsPermission = true,
            canRunUserInitiatedJobs = true
        )
    }

    fun wifiNetworkRequest(): NetworkRequest = NetworkRequest.Builder()
        .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
        .build()

    fun parseUidtJobId(platformRef: String?): Int? {
        if (platformRef == null || !platformRef.startsWith("uidt:")) return null
        return platformRef.removePrefix("uidt:").toIntOrNull()
    }

    fun wakeWorkName(taskId: String, generation: Long): String = "bd_wake_${taskId}_$generation"

    suspend fun cancelDelayedWakeWork(context: Context, taskId: String) {
        val workManager = WorkManager.getInstance(context)
        val uniqueNames = listOf(
            "bd_wake_$taskId",
            "bd_retry_$taskId",
            "bd_scheduled_$taskId",
            "bd_dependent_launch_$taskId"
        )
        withContext(Dispatchers.IO) {
            runCatching { workManager.cancelAllWorkByTag("wakeTaskId=$taskId").result.get() }
            for (name in uniqueNames) {
                runCatching { workManager.cancelUniqueWork(name).result.get() }
            }
        }
    }

    suspend fun cancelWorkManagerByTag(context: Context, tag: String) {
        val workManager = WorkManager.getInstance(context)
        withContext(Dispatchers.IO) {
            runCatching { workManager.cancelAllWorkByTag(tag).result.get() }
                .onFailure {
                    Log.w(BDPlugin.TAG, "Could not cancel WorkManager tag $tag: ${it.message}")
                }
        }
    }

    suspend fun cancelUidtJob(context: Context, taskId: String, platformRef: String?) {
        if (Build.VERSION.SDK_INT < 34) return
        val jobScheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        val explicitId = parseUidtJobId(platformRef)
        if (explicitId != null) {
            runCatching { jobScheduler.cancel(explicitId) }
        }
        // Fallback for legacy pre-v2 UIDT jobs keyed by taskId.hashCode()
        val legacyJob = runCatching { jobScheduler.getPendingJob(taskId.hashCode()) }.getOrNull()
        if (legacyJob != null) {
            val legacyTaskId = legacyJob.extras.getString(TransferWorker.keyTaskId)
                ?: legacyJob.extras.getString(TransferWorker.keyTask)?.let { raw ->
                    runCatching { bdJson.decodeFromString<Task>(raw).taskId }.getOrNull()
                }
            if (legacyTaskId == taskId) {
                runCatching { jobScheduler.cancel(legacyJob.id) }
            }
        }
    }

    fun enqueueDelayedWake(
        context: Context,
        wakeKind: String,
        task: Task,
        generation: Long,
        delayMillis: Long,
        requireWifiForLogicalTask: Boolean = false
    ) {
        val builder = OneTimeWorkRequestBuilder<DelayedWakeWorker>()
            .setInitialDelay(max(0L, delayMillis), TimeUnit.MILLISECONDS)
            .setInputData(
                Data.Builder()
                    .putString(TransferWorker.keyTaskId, task.taskId)
                    .putLong(TransferWorker.keyGeneration, generation)
                    .putString(DelayedWakeWorker.keyWakeKind, wakeKind)
                    .build()
            )
            .addTag(DelayedWakeWorker.TAG_WAKE)
            .addTag("wakeTaskId=${task.taskId}")
            .addTag("wakeGroup=${task.group}")
            .addTag("gen=${task.taskId}:$generation")
        if (task.isLogicalTask() && requireWifiForLogicalTask) {
            val constraintsBuilder = Constraints.Builder()
            if (Build.VERSION.SDK_INT >= 28) {
                constraintsBuilder.setRequiredNetworkRequest(
                    wifiNetworkRequest(),
                    NetworkType.UNMETERED
                )
            } else {
                constraintsBuilder.setRequiredNetworkType(NetworkType.UNMETERED)
            }
            builder.setConstraints(constraintsBuilder.build())
        }
        WorkManager.getInstance(context).enqueueUniqueWork(
            wakeWorkName(task.taskId, generation),
            ExistingWorkPolicy.REPLACE,
            builder.build()
        )
    }

    suspend fun dispatchTransfer(
        context: Context,
        task: Task,
        generation: Long,
        notificationConfigJsonString: String?,
        uidtJobId: Int?,
        initialDelayMillis: Long = 0L
    ): Boolean {
        val expedited = task.priority < 5 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
        var actualDelayMillis = initialDelayMillis
        if (actualDelayMillis > 0 && expedited) {
            delay(actualDelayMillis)
            actualDelayMillis = 0L
        }

        val requiresWifi = BDPlugin.taskRequiresWifi(task)
        if (uidtJobId != null && Build.VERSION.SDK_INT >= 34) {
            val jobScheduler =
                context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            val extras = PersistableBundle().apply {
                putString(TransferWorker.keyTaskId, task.taskId)
                putLong(TransferWorker.keyGeneration, generation)
            }
            val builder = JobInfo.Builder(
                uidtJobId,
                ComponentName(context, UIDTJobService::class.java)
            ).setExtras(extras)
                .setRequiresCharging(false)
            if (requiresWifi) {
                builder.setRequiredNetwork(wifiNetworkRequest())
            } else {
                builder.setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            }
            builder.setUserInitiated(true)
            builder.setEstimatedNetworkBytes(10 * 1024 * 1024L, JobInfo.NETWORK_BYTES_UNKNOWN.toLong())
            try {
                val result = jobScheduler.schedule(builder.build())
                if (result == JobScheduler.RESULT_SUCCESS) {
                    Log.i(BDPlugin.TAG, "Scheduled UIDT job $uidtJobId for taskId ${task.taskId} gen $generation")
                    return true
                }
                Log.w(BDPlugin.TAG, "UIDT JobScheduler returned $result for ${task.taskId}, falling back to WorkManager")
            } catch (e: Exception) {
                Log.w(BDPlugin.TAG, "UIDT JobScheduler threw for ${task.taskId}, falling back to WorkManager: $e")
            }
        }

        val data = Data.Builder()
            .putString(TransferWorker.keyTaskId, task.taskId)
            .putLong(TransferWorker.keyGeneration, generation)
            .build()
        val constraintsBuilder = Constraints.Builder()
        if (requiresWifi) {
            if (Build.VERSION.SDK_INT >= 28) {
                constraintsBuilder.setRequiredNetworkRequest(
                    wifiNetworkRequest(),
                    NetworkType.UNMETERED
                )
            } else {
                constraintsBuilder.setRequiredNetworkType(NetworkType.UNMETERED)
            }
        } else {
            constraintsBuilder.setRequiredNetworkType(NetworkType.CONNECTED)
        }
        val constraints = constraintsBuilder.build()

        fun buildRequest(allowExpedited: Boolean): OneTimeWorkRequest {
            val builder = OneTimeWorkRequestBuilder<TransferWorker>()
                .setInputData(data)
                .setConstraints(constraints)
                .addTag(BDPlugin.TAG)
                .addTag("taskId=${task.taskId}")
                .addTag("gen=${task.taskId}:$generation")
                .addTag("group=${task.group}")
            if (actualDelayMillis != 0L) {
                builder.setInitialDelay(actualDelayMillis, TimeUnit.MILLISECONDS)
            }
            if (allowExpedited) {
                builder.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            }
            return builder.build()
        }

        val workManager = WorkManager.getInstance(context)
        val operation = try {
            workManager.enqueue(buildRequest(allowExpedited = expedited))
        } catch (e: IllegalStateException) {
            Log.w(BDPlugin.TAG, "Exception scheduling WorkManager job for ${task.taskId}: ${e.message}")
            if (!expedited) return false
            try {
                workManager.enqueue(buildRequest(allowExpedited = false))
            } catch (e2: Exception) {
                Log.e(BDPlugin.TAG, "Fallback WorkManager schedule failed for ${task.taskId}: ${e2.message}")
                return false
            }
        }
        return try {
            withContext(Dispatchers.IO) {
                operation.result.get()
            }
            if (actualDelayMillis != 0L) {
                delay(min(100L, actualDelayMillis))
            }
            true
        } catch (e: Exception) {
            Log.w(BDPlugin.TAG, "Unable to enqueue taskId ${task.taskId} in WorkManager: $e")
            false
        }
    }
}
