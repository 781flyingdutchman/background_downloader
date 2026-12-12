package com.bbflight.background_downloader

import android.content.Context
import androidx.work.WorkerParameters

/**
 * Legacy WorkManager compatibility shim preserved so any persisted pre-Phase-4
 * notification WorkSpecs finish cleanly by delegating to [NotificationService.updateNotificationForTask].
 */
class UpdateNotificationWorker(applicationContext: Context, workerParams: WorkerParameters) :
    TransferWorker(applicationContext, workerParams) {

    companion object {
        const val keyTaskStatusOrdinal = "taskStatusOrdinal"
    }

    override suspend fun doWork(): Result {
        val taskJson = inputData.getString(keyTask) ?: return Result.success()
        val task = runCatching { bdJson.decodeFromString<Task>(taskJson) }.getOrNull()
            ?: return Result.success()
        val configJson = inputData.getString(keyNotificationConfig)
        val taskStatusOrdinal = inputData.getInt(keyTaskStatusOrdinal, -1)
        val taskStatus = if (taskStatusOrdinal >= 0) {
            TaskStatus.entries.getOrNull(taskStatusOrdinal)
        } else {
            null
        }
        NotificationService.updateNotificationForTask(
            context = applicationContext,
            task = task,
            notificationConfigJson = configJson,
            taskStatus = taskStatus
        )
        return Result.success()
    }
}
