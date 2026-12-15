package com.bbflight.background_downloader

import android.app.ForegroundServiceStartNotAllowedException
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.annotation.Keep
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import com.bbflight.background_downloader.BDPlugin.Companion.TAG
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Receiver for messages from notification, sent via intent
 *
 * Note the two cancellation actions: one for active tasks (running and managed by a
 * [WorkManager] and one for inactive (paused) tasks. Because the latter is not running in a
 * [WorkManager] job, cancellation is simpler, but the [NotificationReceiver] must remove the
 * notification that asked for cancellation directly from here. If an 'error' notification
 * was configured for the task, then it will NOT be shown (as it would when cancelling an active
 * task)
 */
@Suppress("ConstPropertyName")
@Keep
class NotificationReceiver : BroadcastReceiver() {

    companion object {
        const val actionCancelActive = "com.bbflight.background_downloader.cancelActive"
        const val actionCancelInactive = "com.bbflight.background_downloader.cancelInactive"
        const val actionPause = "com.bbflight.background_downloader.pause"
        const val actionResume = "com.bbflight.background_downloader.resume"
        const val actionTap = "com.bbflight.background_downloader.tap"
        const val keyBundle = "com.bbflight.background_downloader.bundle"
        const val keyTaskId = "com.bbflight.background_downloader.taskId"
        const val keyTask = "com.bbflight.background_downloader.task" // as JSON string
        const val keyGroupNotificationName =
            "com.bbflight.background_downloader.groupNotificationName"
        const val keyNotificationConfig =
            "com.bbflight.background_downloader.notificationConfig" // as JSON string
        const val keyNotificationType =
            "com.bbflight.background_downloader.notificationType" // ordinal of enum
        const val keyNotificationId = "com.bbflight.background_downloader.notificationId"
        const val keyTapToken = "com.bbflight.background_downloader.tapToken"

        private val resumeMutex = Mutex()

        internal enum class ResumeActionKind {
            resumeWithData,
            restartWithoutResumeData,
            ignoreAlreadyActive,
            cancelMissingTask
        }

        internal data class ResumeActionPlan(
            val kind: ResumeActionKind,
            val task: Task? = null,
            val resumeData: ResumeData? = null
        )

        internal fun resolveResumeData(
            taskId: String,
            store: TaskStore
        ): ResumeData? {
            val raw = store.getTask(taskId)?.resumeDataJson ?: return null
            return runCatching { bdJson.decodeFromString<ResumeData>(raw) }.getOrNull()
        }

        internal fun planResumeAction(
            taskId: String,
            parsedTask: Task?,
            notificationConfigJsonString: String?,
            isTaskAlreadyActive: Boolean,
            store: TaskStore
        ): ResumeActionPlan {
            if (isTaskAlreadyActive) {
                return ResumeActionPlan(ResumeActionKind.ignoreAlreadyActive)
            }
            val resumeData = resolveResumeData(taskId, store)
            return when {
                resumeData != null && notificationConfigJsonString != null -> ResumeActionPlan(
                    ResumeActionKind.resumeWithData,
                    task = resumeData.task,
                    resumeData = resumeData
                )
                parsedTask != null && notificationConfigJsonString != null -> ResumeActionPlan(
                    ResumeActionKind.restartWithoutResumeData,
                    task = parsedTask,
                    resumeData = null
                )
                else -> ResumeActionPlan(
                    ResumeActionKind.cancelMissingTask,
                    task = parsedTask
                )
            }
        }

        internal suspend fun isTaskActiveOnPlatform(context: Context, taskId: String): Boolean =
            TaskCoordinator.isTaskActive(context, taskId)
    }

    override fun onReceive(context: Context, intent: Intent) {
        val bundle = intent.getBundleExtra(keyBundle)
        val taskId = bundle?.getString(keyTaskId)
        if (taskId != null) {
            // Run on a background dispatcher via goAsync() to avoid blocking the main thread
            val pendingResult = goAsync()
            CoroutineScope(Dispatchers.Default).launch {
                try {
                    handleAction(context, intent, bundle, taskId)
                } finally {
                    pendingResult.finish()
                }
            }
        } else {
            // no taskId -> groupNotification, and can only be a cancel action so
            // no need to check
            val groupNotificationName = bundle?.getString(keyGroupNotificationName)
            if (groupNotificationName != null) {
                // cancel all tasks associated with this group that have not yet completed
                val groupNotification =
                    NotificationService.groupNotifications[groupNotificationName]
                if (groupNotification != null) {
                    val pendingResult = goAsync()
                    CoroutineScope(Dispatchers.Default).launch {
                        try {
                            TaskCoordinator.cancel(
                                context,
                                groupNotification.runningTasks.map { task -> task.taskId }
                            )
                        } finally {
                            pendingResult.finish()
                        }
                    }
                }
            }
        }
    }

    private suspend fun handleAction(
        context: Context,
        intent: Intent,
        bundle: Bundle,
        taskId: String
    ) {
        when (intent.action) {
            actionCancelActive -> {
                TaskCoordinator.cancel(context, listOf(taskId))
            }

            actionCancelInactive -> {
                val taskJsonString = bundle.getString(keyTask)
                val notificationConfigJsonString = bundle.getString(keyNotificationConfig)
                val task = taskJsonString?.let {
                    runCatching { bdJson.decodeFromString<Task>(it) }.getOrNull()
                }
                if (task != null) {
                    cancelInactiveTask(context, task, notificationConfigJsonString)
                } else {
                    Log.d(TAG, "task was null")
                }
            }

            actionPause -> {
                TaskCoordinator.pause(context, taskId)
            }

            actionResume -> {
                val taskJsonString = bundle.getString(keyTask)
                val notificationConfigJsonString = bundle.getString(keyNotificationConfig)
                val parsedTask = taskJsonString?.let {
                    runCatching { bdJson.decodeFromString<Task>(it) }.getOrNull()
                }
                if (parsedTask != null && parsedTask.isLogicalTask()) {
                    TaskCoordinator.resume(context, parsedTask, notificationConfigJsonString)
                    return
                }
                resumeMutex.withLock {
                    val plan = planResumeAction(
                        taskId = taskId,
                        parsedTask = parsedTask,
                        notificationConfigJsonString = notificationConfigJsonString,
                        isTaskAlreadyActive = isTaskActiveOnPlatform(context, taskId),
                        store = TaskStoreProvider.getInstance(context)
                    )
                    when (plan.kind) {
                        ResumeActionKind.ignoreAlreadyActive -> {
                            Log.i(TAG, "TaskId $taskId is already active; ignoring duplicate resume")
                        }

                        ResumeActionKind.resumeWithData -> {
                            attemptResumeWithForegroundRetry(
                                context = context,
                                taskId = taskId,
                                task = plan.task!!,
                                resumeData = plan.resumeData,
                                notificationConfigJsonString = notificationConfigJsonString
                            )
                        }

                        ResumeActionKind.restartWithoutResumeData -> {
                            Log.i(TAG, "Resume data for taskId $taskId no longer available: restarting")
                            attemptResumeWithForegroundRetry(
                                context = context,
                                taskId = taskId,
                                task = plan.task!!,
                                resumeData = null,
                                notificationConfigJsonString = notificationConfigJsonString
                            )
                        }

                        ResumeActionKind.cancelMissingTask -> {
                            if (plan.task != null) {
                                cancelInactiveTask(context, plan.task, notificationConfigJsonString)
                            } else {
                                TaskCoordinator.cancel(context, listOf(taskId))
                                NotificationManagerCompat.from(context).cancel(taskId.hashCode())
                            }
                        }
                    }
                }
            }

            else -> {}
        }
    }

    private suspend fun cancelInactiveTask(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?
    ) {
        val resumeData = TaskCoordinator.getResumeData(context, task.taskId)
        val canceled = TaskCoordinator.cancel(context, listOf(task.taskId))
        if (!task.isLogicalTask()) {
            TaskCoordinator.deleteTempFilesForResumeData(context, task, resumeData)
            TaskCoordinator.deletePausedAndResumeData(context, task.taskId)
        }
        if (!canceled) {
            if (notificationConfigJsonString != null) {
                NotificationService.updateNotificationForTask(
                    context = context,
                    task = task,
                    notificationConfigJson = notificationConfigJsonString,
                    taskStatus = TaskStatus.canceled
                )
            }
            TaskCoordinator.emitStatusUpdate(
                task,
                TaskStatus.canceled,
                androidx.preference.PreferenceManager.getDefaultSharedPreferences(context),
                context = context
            )
        }
        NotificationManagerCompat.from(context).cancel(task.taskId.hashCode())
    }

    private suspend fun attemptResumeWithForegroundRetry(
        context: Context,
        taskId: String,
        task: Task,
        resumeData: ResumeData?,
        notificationConfigJsonString: String?
    ) {
        try {
            attemptResume(
                context,
                taskId,
                task,
                resumeData,
                notificationConfigJsonString
            )
        } catch (e: Exception) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && e is ForegroundServiceStartNotAllowedException) {
                // If resume button is clicked when app is in background,
                // bring app to foreground before attempting resume.
                val launchIntent =
                    context.packageManager.getLaunchIntentForPackage(
                        context.packageName
                    )?.apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                if (launchIntent != null) {
                    CoroutineScope(Dispatchers.Main).launch {
                        try {
                            // Start the activity, wait, then resume
                            context.startActivity(launchIntent)
                            delay(3000)
                            attemptResume(
                                context,
                                taskId,
                                task,
                                resumeData,
                                notificationConfigJsonString
                            )
                        } catch (activityException: ActivityNotFoundException) {
                            Log.e(
                                TAG,
                                "When resuming taskId $taskId, could not find activity to launch for package ${context.packageName}",
                                activityException
                            )
                        } catch (securityException: SecurityException) {
                            Log.e(
                                TAG,
                                "When resuming taskId $taskId, SecurityException starting activity: ${securityException.message}",
                                securityException
                            )
                        } catch (e: Exception) {
                            Log.e(
                                TAG,
                                "Exception resuming taskId $taskId: ${e.message}",
                                e
                            )
                        }
                    }
                } else {
                    Log.e(
                        TAG,
                        "When resuming taskId $taskId, could not get launch intent for package ${context.packageName}"
                    )
                }
            } else {
                Log.e(
                    TAG,
                    "Error resuming taskId $taskId: ${e.message}",
                    e
                )
            }
        }
    }

    private suspend fun attemptResume(
        context: Context,
        taskId: String,
        task: Task,
        resumeData: ResumeData?,
        notificationConfigJsonString: String?
    ) {
        if (!TaskCoordinator.submit(
                context = context,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                resumeData = resumeData,
                isResume = true,
                bypassHoldingQueue = true,
                bypassGates = true
            )
        ) {
            Log.i(TAG, "Could not enqueue taskId $taskId to resume")
        } else {
            Log.i(TAG, "Resumed taskId $taskId from notification")
        }
    }
}
