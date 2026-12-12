package com.bbflight.background_downloader

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters

/**
 * Unified WorkManager wakeup worker for delayed scheduled tasks, retrying tasks, and delayed
 * LogicalTask dependency launches. Carries only `(taskId, generation, wakeKind)` so canceled or
 * superseded runs are safely skipped without side effects.
 */
@Suppress("ConstPropertyName")
class DelayedWakeWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {

    companion object {
        const val TAG_WAKE = "BackgroundDownloaderWake"
        const val keyWakeKind = "wakeKind"
    }

    override suspend fun doWork(): Result {
        val taskId = inputData.getString(TransferWorker.keyTaskId)
        if (taskId.isNullOrEmpty()) {
            Log.w(BDPlugin.TAG, "DelayedWakeWorker called with missing taskId")
            return Result.failure()
        }
        val generation = inputData.getLong(TransferWorker.keyGeneration, 0L)
        val wakeKind = inputData.getString(keyWakeKind) ?: "scheduled"
        return if (TaskCoordinator.onDelayedWake(applicationContext, taskId, generation, wakeKind)) {
            Result.success()
        } else {
            Result.failure()
        }
    }
}

/**
 * Deprecated WorkManager forwarding shim retained so retry jobs enqueued prior to upgrade finish cleanly.
 */
@Deprecated("Use DelayedWakeWorker directly")
@Suppress("ConstPropertyName")
class RetryWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {
    companion object {
        const val keyTaskId = "taskId"
    }

    override suspend fun doWork(): Result {
        val taskId = inputData.getString(keyTaskId) ?: return Result.failure()
        return if (TaskCoordinator.onLegacyDelayedWake(applicationContext, taskId, "retry")) {
            Result.success()
        } else {
            Result.failure()
        }
    }
}

/**
 * Deprecated WorkManager forwarding shim retained so scheduled jobs enqueued prior to upgrade finish cleanly.
 */
@Deprecated("Use DelayedWakeWorker directly")
@Suppress("ConstPropertyName")
class ScheduledTaskWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {
    companion object {
        const val keyTaskId = "taskId"
    }

    override suspend fun doWork(): Result {
        val taskId = inputData.getString(keyTaskId) ?: return Result.failure()
        return if (TaskCoordinator.onLegacyDelayedWake(applicationContext, taskId, "scheduled")) {
            Result.success()
        } else {
            Result.failure()
        }
    }
}

/**
 * Deprecated WorkManager forwarding shim retained so dependent launch jobs enqueued prior to upgrade finish cleanly.
 */
@Deprecated("Use DelayedWakeWorker directly")
class DependentTaskLaunchWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {

    override suspend fun doWork(): Result {
        val taskId = inputData.getString(TransferWorker.keyTaskId)
        if (!taskId.isNullOrEmpty()) {
            return if (TaskCoordinator.onLegacyDelayedWake(applicationContext, taskId, "dependent_launch")) {
                Result.success()
            } else {
                Result.failure()
            }
        }
        val taskJson = inputData.getString(TransferWorker.keyTask) ?: return Result.success()
        val notificationConfigJson = inputData.getString(TransferWorker.keyNotificationConfig)
        val task = runCatching { bdJson.decodeFromString<Task>(taskJson) }.getOrNull()
            ?: return Result.failure()
        val ok = LogicalTaskManager.enqueue(
            applicationContext,
            task,
            notificationConfigJson,
            skipEnqueuedStatusUpdate = true
        )
        return if (ok) Result.success() else Result.failure()
    }
}
