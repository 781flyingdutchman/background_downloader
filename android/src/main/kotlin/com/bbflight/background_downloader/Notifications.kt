package com.bbflight.background_downloader

import android.annotation.SuppressLint
import android.app.ActivityManager
import android.app.ForegroundServiceStartNotAllowedException
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobService
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.annotation.Keep
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationCompat.Builder
import androidx.core.app.NotificationManagerCompat
import com.bbflight.background_downloader.BDPlugin.Companion.TAG
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.roundToInt

/**
 * Notification specification
 *
 * [body] may contain special string {filename] to insert the filename
 *   and/or special string {progress} to insert progress in %
 *
 * Actual appearance of notification is dependent on the platform, e.g.
 * on iOS {progress} and progressBar are not available and ignored
 */
@OptIn(InternalSerializationApi::class)
@Serializable
class TaskNotification(val title: String, val body: String) {
    override fun toString(): String {
        return "Notification(title='$title', body='$body')"
    }
}

/**
 * Notification configuration object
 *
 * [running] is the notification used while the task is in progress
 * [complete] is the notification used when the task completed
 * [error] is the notification used when something went wrong,
 * including pause, failed and notFound status
 */
@OptIn(InternalSerializationApi::class)
@Serializable
class NotificationConfig(
    val running: TaskNotification?,
    val complete: TaskNotification?,
    val error: TaskNotification?,
    val paused: TaskNotification?,
    val canceled: TaskNotification?,
    val progressBar: Boolean,
    val tapOpensFile: Boolean,
    val groupNotificationId: String
) {
    override fun toString(): String {
        return "NotificationConfig(running=$running, complete=$complete, error=$error, paused=$paused, progressBar=$progressBar, tapOpensFile=$tapOpensFile, groupNotificationId=$groupNotificationId)"
    }
}

/**
 * Data associated with a groupNotification
 */
class GroupNotification(
    val name: String,
    val notificationConfig: NotificationConfig
) {
    companion object {
        /** Minimum time between notification updates caused by progress alone */
        const val PROGRESS_UPDATE_INTERVAL_MS = 1000L
    }

    private var notifications = ConcurrentHashMap<Task, NotificationType>()

    /** Progress (0 to 1) of running tasks, by taskId */
    private val taskProgress = ConcurrentHashMap<String, Double>()

    /** True if the notification shows progress, so progress updates are worth posting */
    private val showsProgress = notificationConfig.running != null && (
        notificationConfig.progressBar ||
            notificationConfig.running.title.contains("{progress}", ignoreCase = true) ||
            notificationConfig.running.body.contains("{progress}", ignoreCase = true)
        )

    private var shownProgressPercent = -1
    private var shownProgressTime = 0L

    /** NotificationId derived from group name */
    val notificationId get() = "groupNotification$name".hashCode()

    /** Total number of notifications in this group */
    val numTotal get() = notifications.size

    /** Progress of the group, from 0 to 1: a finished task counts whole and a
     * running task as far as it got, so progress moves while tasks run rather
     * than only when one finishes.
     * Returns 2.0 if numTotal is 0, to suggest that progress is undetermined
     */
    val progress get() = if (numTotal == 0) 2.0 else (numFinished + runningProgress) / numTotal.toDouble()

    private val runningProgress
        get() = notifications.entries.sumOf { (task, notificationType) ->
            if (notificationType == NotificationType.running) taskProgress[task.taskId] ?: 0.0 else 0.0
        }

    /** Number of "finished" notifications in this group.
     *
     * A "finished" notification is one that is not .running,
     * so includes .complete, .error, .paused
     * */
    val numFinished get() = notifications.filter { (_, v) -> v != NotificationType.running }.size

    /** Number of "failed" notifications in this group.
     *
     * A "failed" notification is one of type .error
     * */
    val numFailed get() = notifications.filter { (_, v) -> v == NotificationType.error }.size

    /** True if all tasks finished, regardless of outcome */
    val isFinished get() = numFinished == numTotal

    /**
     * Return true if this group has an error
     */
    val hasError get() = numFailed > 0

    /** Returns a Set of running tasks in this groupNotification */
    val runningTasks
        get() = notifications.filter { (_, notificationType) ->
            notificationType == NotificationType.running
        }.keys

    /** Triple representing this group's state. If this value
     * does not change, the group state did not change.
     *
     * State is determined by the number of total, finished,
     * and failed notifications
     */
    private val groupState get() = Triple(numTotal, numFinished, numFailed)

    /** Update a [task] and [notificationType] to this group,
     * and return True if this led to change in [groupState]
     *
     * Must be synchronized to avoid concurrent modification
     */
    fun update(task: Task, notificationType: NotificationType): Boolean {
        if (notifications[task] == notificationType) {
            return false
        }
        val priorState = groupState
        notifications[task] = notificationType
        taskProgress.remove(task.taskId)
        return priorState != groupState
    }

    /** Record the [progress] (0 to 1) of running [task], and return True if the
     * notification should show it: it shows progress, the group's progress moved
     * to another whole percentage, and the progress was last shown at least
     * [PROGRESS_UPDATE_INTERVAL_MS] before [now]
     *
     * Must be synchronized to avoid concurrent modification
     */
    fun updateProgress(task: Task, progress: Double, now: Long): Boolean {
        if (!showsProgress || notifications[task] != NotificationType.running) {
            return false
        }
        taskProgress[task.taskId] = progress.coerceIn(0.0, 1.0)
        return now - shownProgressTime >= PROGRESS_UPDATE_INTERVAL_MS &&
                (this.progress * 100).roundToInt() != shownProgressPercent
    }

    /** Record that the notification now shows [progress], at time [now] */
    fun progressShown(progress: Double, now: Long) {
        shownProgressPercent = (progress * 100).roundToInt()
        shownProgressTime = now
    }
}

@Suppress("EnumEntryName")
enum class NotificationType { running, complete, error, paused, canceled }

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

/**
 * Singleton service to manage notifications
 */
@Suppress("ConstPropertyName")
object NotificationService {
    var groupNotifications = ConcurrentHashMap<String, GroupNotification>()
    private val removedNotificationIds: MutableSet<Int> = ConcurrentHashMap.newKeySet()

    private const val notificationChannelId = "background_downloader"

    private val mutex = Mutex()
    private val queue = Channel<Unit>(Channel.CONFLATED)
    private val pendingNotifications = java.util.ArrayDeque<NotificationData>()
    private val scope = CoroutineScope(Dispatchers.Default)
    private var lastNotificationTime: Long = 0
    private var createdNotificationChannel = false
    private const val MIN_NOTIFICATION_INTERVAL_MS = 300L

    /**
     * Starts listening to the queue and processes each item
     *
     * Each item is a NotificationData object that represents a
     * new or updated notification
     */
    init {
        scope.launch {
            for (event in queue) processQueue()
        }
    }

    /**
     * Process the queue, one by one, but collapsing progress updates
     * for the same notificationId
     */
    private suspend fun processQueue() {
        while (true) {
            val timeSinceLastNotification = System.currentTimeMillis() - lastNotificationTime
            if (timeSinceLastNotification < MIN_NOTIFICATION_INTERVAL_MS) {
                delay(MIN_NOTIFICATION_INTERVAL_MS - timeSinceLastNotification)
            }
            val notificationData = mutex.withLock {
                dequeueNextNotificationLocked(pendingNotifications)
            }
            if (notificationData != null) {
                processNotificationData(notificationData)
                lastNotificationTime = System.currentTimeMillis()
            } else {
                break
            }
        }
    }

    /**
     * Pops the next [NotificationData] from [queue], collapsing subsequent updates
     * when appropriate while preserving distinct foreground/UIDT workers.
     *
     * Must be called while holding [mutex].
     */
    internal fun dequeueNextNotificationLocked(
        queue: java.util.ArrayDeque<NotificationData>
    ): NotificationData? {
        if (queue.isEmpty()) {
            return null
        }
        var candidate = queue.removeFirst()
        // if the candidate is a progress update, check if there are more
        // progress updates for the same notificationId in the queue
        // and if so, use the last one
        if (candidate.notificationType == NotificationType.running) {
            val iterator = queue.iterator()
            while (iterator.hasNext()) {
                val next = iterator.next()
                if (next.taskWorker.notificationId == candidate.taskWorker.notificationId) {
                    val canCollapseAcrossWorkers =
                        next.taskWorker === candidate.taskWorker ||
                            (!candidate.taskWorker.runInForeground && !next.taskWorker.runInForeground)
                    if (next.notificationType == NotificationType.running) {
                        // Only collapse updates from the same worker (or non-foreground workers),
                        // so foreground/UIDT jobs sharing a group notificationId never lose their
                        // required setForegroundNotification call.
                        if (canCollapseAcrossWorkers) {
                            // Found a newer progress update, supersede the current candidate
                            candidate = next
                            iterator.remove()
                        }
                    } else if (next.notificationType == null && next.builder == null) {
                        // Found a removal for this notification, supersede candidate and remove
                        if (canCollapseAcrossWorkers) {
                            candidate = next
                            iterator.remove()
                            break
                        }
                    } else if (canCollapseAcrossWorkers) {
                        // Found a non-running update (barrier), stop looking for this task
                        break
                    }
                }
            }
        }
        if (candidate.notificationType == null && candidate.builder == null) {
            // Deduplicate subsequent removals for the same notificationId
            val iterator = queue.iterator()
            while (iterator.hasNext()) {
                val next = iterator.next()
                if (next.taskWorker.notificationId == candidate.taskWorker.notificationId &&
                    next.notificationType == null && next.builder == null
                ) {
                    iterator.remove()
                }
            }
        }
        return candidate
    }

    /**
     * Lightweight [TaskJobContext] used when updating or removing a notification
     * outside an actively executing worker.
     */
    private class StandaloneNotificationContext(
        context: Context,
        override var task: Task,
        override var notificationConfig: NotificationConfig?,
        override var notificationConfigJsonString: String?
    ) : TaskJobContext {
        override val appContext: Context = context.applicationContext ?: context
        override var notificationId: Int = task.taskId.hashCode()
        override var notificationProgress: Double = 2.0
        override var networkSpeed: Double = -1.0
        override var taskCanResume: Boolean = false
        override var runInForeground: Boolean = false
        override val isTaskStopped: Boolean = false
        override val runId: String? = null
        override val isActive: Boolean = false

        override suspend fun setForegroundNotification(
            notificationId: Int,
            notification: android.app.Notification,
            notificationType: Int
        ) {}

        override fun getInputLong(key: String, defaultValue: Long): Long = defaultValue

        override fun getInputString(key: String): String? = null

        override suspend fun updateNotification(
            task: Task,
            status: TaskStatus,
            progress: Double,
            timeRemaining: Long
        ) {
            NotificationService.updateNotification(this, status, progress, timeRemaining)
        }

        override fun updateEstimatedNetworkBytes(downloadBytes: Long, uploadBytes: Long) {}
    }

    /**
     * Update or remove the notification associated with [task] directly without
     * scheduling a WorkManager worker (avoiding WorkManager overhead and 10KB payload limits).
     *
     * If [taskStatus] is null, the notification is removed.
     */
    suspend fun updateNotificationForTask(
        context: Context,
        task: Task,
        notificationConfigJson: String?,
        taskStatus: TaskStatus?
    ) {
        val notificationConfig = notificationConfigJson?.let {
            runCatching { bdJson.decodeFromString<NotificationConfig>(it) }.getOrNull()
        }
        val jobContext = StandaloneNotificationContext(
            context = context,
            task = task,
            notificationConfig = notificationConfig,
            notificationConfigJsonString = notificationConfigJson
        )
        if (taskStatus == null) {
            addToNotificationQueue(jobContext)
        } else {
            updateNotification(jobContext, taskStatus)
        }
    }

    /**
     * Create or update the notification for this [taskWorker], associated with this [taskStatus]
     * [progress] and [timeRemaining]
     *
     * [taskStatus] determines the type of notification, and whether absence of one will
     * cancel the notification
     * The [progress] field is only relevant for [NotificationType.running]. If progress is
     * negative no progress bar will be shown. If progress > 1 an indeterminate progress bar
     * will be shown
     * [timeRemaining] is only relevant for [NotificationType.running]
     *
     * If this notification is part of a group, then the notification will be built
     * using [updateGroupNotification] and enqueued to avoid overloading the
     * notification system.
     *
     * For normal notification, the caller must throttle the notifications to a
     * reasonable rate
     */
    @SuppressLint("MissingPermission")
    suspend fun updateNotification(
        taskWorker: TaskJobContext,
        taskStatus: TaskStatus,
        progress: Double = 2.0,
        timeRemaining: Long = -1000
    ) {
        val notificationConfig = taskWorker.notificationConfig ?: return
        val notificationType = notificationTypeForTaskStatus(taskStatus)
        val logicalParentId = taskWorker.task.logicalParentId()
        if (logicalParentId != null) {
            updateLogicalSubTaskForegroundNotification(
                taskWorker = taskWorker,
                logicalParentId = logicalParentId,
                notificationConfig = notificationConfig,
                notificationType = notificationType
            )
            return
        }
        val groupNotificationId = notificationConfig.groupNotificationId
        if (groupNotificationId.isNotEmpty()) {
            if (progress == 2.0 && timeRemaining == -1000L) {
                updateGroupNotification(taskWorker, groupNotificationId, notificationType)
            } else if (notificationType == NotificationType.running && progress in 0.0..1.0) {
                updateGroupNotification(
                    taskWorker, groupNotificationId, notificationType, taskProgress = progress
                )
            }
            return
        }
        // Ignore 'enqueued' status for normal notifications
        if (taskStatus == TaskStatus.enqueued) {
            return
        }
        // regular notification
        val notification = when (notificationType) {
            NotificationType.running -> taskWorker.notificationConfig?.running
            NotificationType.complete -> taskWorker.notificationConfig?.complete
            NotificationType.error -> taskWorker.notificationConfig?.error
            NotificationType.paused -> taskWorker.notificationConfig?.paused
            NotificationType.canceled -> taskWorker.notificationConfig?.canceled
        }
        if (notification == null) {
            addToNotificationQueue(taskWorker) // removes notification
            return
        }
        // need to show a notification
        taskWorker.notificationId = taskWorker.task.taskId.hashCode()
        val iconDrawable = when (notificationType) {
            NotificationType.running -> if (taskWorker.task.isDownloadTask() || taskWorker.task.isLogicalTask()) R.drawable.outline_file_download_24 else R.drawable.outline_file_upload_24
            NotificationType.complete -> R.drawable.outline_download_done_24
            NotificationType.error -> R.drawable.outline_error_outline_24
            NotificationType.paused -> R.drawable.outline_pause_24
            NotificationType.canceled -> R.drawable.outline_cancel_24
        }
        // use stored progress if notificationType is .paused
        taskWorker.notificationProgress =
            if (notificationType == NotificationType.paused) taskWorker.notificationProgress else progress
        val title = replaceTokens(
            notification.title,
            taskWorker.task,
            taskWorker.notificationProgress,
            networkSpeed = taskWorker.networkSpeed,
            timeRemaining = timeRemaining
        )
        val body = replaceTokens(
            notification.body,
            taskWorker.task,
            taskWorker.notificationProgress,
            networkSpeed = taskWorker.networkSpeed,
            timeRemaining = timeRemaining
        )
        val showProgressBar =
            taskWorker.notificationConfig?.progressBar == true && (notificationType == NotificationType.running || notificationType == NotificationType.paused)
        val builder = buildBaseNotification(
            context = taskWorker.appContext,
            iconDrawable = iconDrawable,
            showWhen = notificationType != NotificationType.running,
            onlyAlertOnce = notificationType == NotificationType.running,
            title = title,
            body = body,
            showProgressBar = showProgressBar,
            progress = taskWorker.notificationProgress
        )
        if (notificationType == NotificationType.running) {
            // Keep concurrent download notifications in a stable order
            builder.setWhen(taskWorker.task.creationTime)
                .setSortKey(taskWorker.task.taskId)
        }
        addNotificationActions(taskWorker, notificationType, builder)
        addToNotificationQueue(taskWorker, notificationType, builder)
    }

    /**
     * Binds a foreground/UIDT sub-task worker's notification to its parent [LogicalTask]
     * notification ID and aggregate content without creating per-chunk notifications or
     * mutating [groupNotifications] task counts.
     */
    private suspend fun updateLogicalSubTaskForegroundNotification(
        taskWorker: TaskJobContext,
        logicalParentId: String,
        notificationConfig: NotificationConfig,
        notificationType: NotificationType
    ) {
        if (notificationType != NotificationType.running || !taskWorker.runInForeground) {
            return
        }
        val runningSpec = notificationConfig.running ?: return
        val parentSnapshot = LogicalTaskManager.getParentNotificationSnapshot(
            taskWorker.appContext,
            logicalParentId
        )
        val parentTask = parentSnapshot?.parentTask ?: taskWorker.task
        val parentProgress = parentSnapshot?.progress ?: 2.0
        val groupNotificationId = notificationConfig.groupNotificationId
        val parentNotificationId = if (groupNotificationId.isNotEmpty()) {
            "groupNotification$groupNotificationId".hashCode()
        } else {
            logicalParentId.hashCode()
        }
        taskWorker.notificationId = parentNotificationId
        val renderContext = StandaloneNotificationContext(
            context = taskWorker.appContext,
            task = parentTask,
            notificationConfig = notificationConfig,
            notificationConfigJsonString = taskWorker.notificationConfigJsonString
        ).apply {
            notificationId = parentNotificationId
            notificationProgress = parentProgress
            taskCanResume = parentTask.allowPause
        }
        if (groupNotificationId.isNotEmpty()) {
            mutex.withLock {
                val existingGroup = groupNotifications[groupNotificationId]
                val displayProgress = existingGroup?.progress ?: parentProgress
                val numTotal = existingGroup?.numTotal ?: 1
                val numFinished = existingGroup?.numFinished ?: 0
                val numFailed = existingGroup?.numFailed ?: 0
                val groupSpec = existingGroup?.notificationConfig?.running ?: runningSpec
                val showProgressBar =
                    (existingGroup?.notificationConfig?.progressBar ?: notificationConfig.progressBar)
                val iconDrawable =
                    if (parentTask.isDownloadTask() || parentTask.isLogicalTask()) {
                        R.drawable.outline_file_download_24
                    } else {
                        R.drawable.outline_file_upload_24
                    }
                val builder = buildBaseNotification(
                    context = taskWorker.appContext,
                    iconDrawable = iconDrawable,
                    showWhen = false,
                    onlyAlertOnce = true,
                    title = replaceTokens(
                        groupSpec.title,
                        parentTask,
                        displayProgress,
                        numTotal = numTotal,
                        numFinished = numFinished,
                        numFailed = numFailed
                    ),
                    body = replaceTokens(
                        groupSpec.body,
                        parentTask,
                        displayProgress,
                        numTotal = numTotal,
                        numFinished = numFinished,
                        numFailed = numFailed
                    ),
                    showProgressBar = showProgressBar,
                    progress = displayProgress
                )
                if (existingGroup != null) {
                    addGroupNotificationActions(
                        renderContext,
                        NotificationType.running,
                        existingGroup,
                        builder
                    )
                } else {
                    addTapIntent(renderContext, "", NotificationType.running, builder)
                }
                addToNotificationQueueLocked(taskWorker, NotificationType.running, builder)
            }
            return
        }
        val iconDrawable =
            if (parentTask.isDownloadTask() || parentTask.isLogicalTask()) {
                R.drawable.outline_file_download_24
            } else {
                R.drawable.outline_file_upload_24
            }
        val builder = buildBaseNotification(
            context = taskWorker.appContext,
            iconDrawable = iconDrawable,
            showWhen = false,
            onlyAlertOnce = true,
            title = replaceTokens(runningSpec.title, parentTask, parentProgress),
            body = replaceTokens(runningSpec.body, parentTask, parentProgress),
            showProgressBar = notificationConfig.progressBar,
            progress = parentProgress
        )
        builder.setWhen(parentTask.creationTime)
            .setSortKey(parentTask.taskId)
        addNotificationActions(renderContext, NotificationType.running, builder)
        addToNotificationQueue(taskWorker, NotificationType.running, builder)
    }

    /**
     * Register that [item] was enqueued, with [success] or failure
     *
     * This is only relevant for tasks that are part of a group notification, so that the
     * 'numTotal' count is based on enqueued tasks, not on running tasks (which may be limited
     * by holdingQueue or OS restrictions).
     */
    suspend fun registerEnqueue(item: EnqueueItem, success: Boolean) {
        if (item.task.logicalParentId() != null) {
            return
        }
        val notificationConfigJsonString = item.notificationConfigJsonString ?: return
        val notificationConfig =
            runCatching { bdJson.decodeFromString<NotificationConfig>(notificationConfigJsonString) }
                .getOrNull() ?: return
        if (notificationConfig.groupNotificationId.isNotEmpty()) {
            updateNotificationForTask(
                context = item.context,
                task = item.task,
                notificationConfigJson = notificationConfigJsonString,
                taskStatus = if (success) TaskStatus.enqueued else TaskStatus.failed
            )
        }
    }

    /**
     * Update notification for this [taskWorker] in group
     * [groupNotificationId] and type [notificationType].
     *
     * A group notification aggregates the state of all tasks in a group and
     * presents a notification based on that value
     *
     * With [taskProgress], this is a progress update of a running task, which only
     * refreshes the progress an existing group notification shows, at a limited rate
     */
    private suspend fun updateGroupNotification(
        taskWorker: TaskJobContext,
        groupNotificationId: String,
        notificationType: NotificationType,
        taskProgress: Double? = null
    ) {
        mutex.withLock {
            val groupNotification =
                groupNotifications[groupNotificationId] ?: if (taskProgress != null) return else GroupNotification(
                    groupNotificationId, taskWorker.notificationConfig!!
                )
            val stateChange = if (taskProgress != null) {
                if (!groupNotification.updateProgress(
                        taskWorker.task, taskProgress, System.currentTimeMillis()
                    )
                ) return
                true
            } else groupNotification.update(taskWorker.task, notificationType)
            groupNotifications[groupNotificationId] = groupNotification
            if (stateChange || taskWorker.runInForeground) {
                // need to update the group notification
                taskWorker.notificationId = groupNotification.notificationId
                val hasError = groupNotification.hasError
                val isFinished = groupNotification.isFinished
                val notification = if (isFinished) {
                    if (hasError) groupNotification.notificationConfig.error else groupNotification.notificationConfig.complete
                } else groupNotification.notificationConfig.running
                if (notification == null) {
                    addToNotificationQueueLocked(taskWorker) // removes notification
                } else {
                    // need to show a notification
                    val iconDrawable = if (isFinished) {
                        if (hasError) R.drawable.outline_error_outline_24 else R.drawable.outline_download_done_24
                    } else {
                        if (taskWorker.task.isDownloadTask() || taskWorker.task.isLogicalTask()) R.drawable.outline_file_download_24 else R.drawable.outline_file_upload_24
                    }
                    // title and body interpolation of tokens
                    val progress = groupNotification.progress
                    if (!isFinished) {
                        groupNotification.progressShown(progress, System.currentTimeMillis())
                    }
                    val numTotal = groupNotification.numTotal
                    val numFinished = groupNotification.numFinished
                    val numFailed = groupNotification.numFailed
                    val title = replaceTokens(
                        notification.title,
                        taskWorker.task,
                        progress,
                        numTotal = numTotal,
                        numFinished = numFinished,
                        numFailed = numFailed
                    )
                    val body = replaceTokens(
                        notification.body,
                        taskWorker.task,
                        progress,
                        numTotal = numTotal,
                        numFinished = numFinished,
                        numFailed = numFailed
                    )
                    val showProgressBar =
                        groupNotification.notificationConfig.progressBar && (notification == groupNotification.notificationConfig.running)
                    val builder = buildBaseNotification(
                        context = taskWorker.appContext,
                        iconDrawable = iconDrawable,
                        showWhen = isFinished,
                        onlyAlertOnce = !isFinished,
                        title = title,
                        body = body,
                        showProgressBar = showProgressBar,
                        progress = progress
                    )
                    val groupNotificationType = if (isFinished) {
                        if (hasError) NotificationType.error else NotificationType.complete
                    } else NotificationType.running

                    addGroupNotificationActions(
                        taskWorker,
                        groupNotificationType,
                        groupNotification,
                        builder
                    )
                    addToNotificationQueueLocked(
                        taskWorker,
                        groupNotificationType,
                        builder
                    ) // shows notification
                }
                if (isFinished) {
                    // remove only if not re-activated within 5 seconds
                    scope.launch {
                        delay(5000)
                        mutex.withLock {
                            if (groupNotifications[groupNotificationId]?.isFinished == true) {
                                groupNotifications.remove(groupNotificationId)
                            }
                        }
                    }
                }
            }
        }
    }

    internal fun resolveNotificationButtonText(
        key: String,
        buttonTextMap: Map<String, String> = BDPlugin.notificationButtonText,
        fallbackProvider: () -> String
    ): String = buttonTextMap[key]?.takeIf { it.isNotEmpty() } ?: fallbackProvider()

    private fun notificationButtonText(context: Context, key: String, resId: Int): String =
        resolveNotificationButtonText(key) { context.getString(resId) }

    private fun buildBaseNotification(
        context: Context,
        iconDrawable: Int,
        showWhen: Boolean,
        onlyAlertOnce: Boolean,
        title: String,
        body: String,
        showProgressBar: Boolean,
        progress: Double
    ): Builder {
        if (!createdNotificationChannel) {
            createNotificationChannel(context)
        }
        val builder = Builder(context, notificationChannelId)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setSmallIcon(iconDrawable)
            .setShowWhen(showWhen)
            .setSilent(appIsInForeground())
        if (onlyAlertOnce) {
            builder.setOnlyAlertOnce(true)
        }
        if (title.isNotEmpty()) {
            builder.setContentTitle(title)
        }
        if (body.isNotEmpty()) {
            builder.setContentText(body)
        }
        if (showProgressBar && progress >= 0) {
            if (progress <= 1) {
                builder.setProgress(100, (progress * 100).roundToInt(), false)
            } else {
                builder.setProgress(100, 0, true)
            }
        }
        return builder
    }

    private fun addBroadcastAction(
        context: Context,
        builder: Builder,
        requestCode: Int,
        action: String,
        bundle: Bundle,
        iconResId: Int,
        labelKey: String,
        labelResId: Int
    ) {
        val intent = Intent(context, NotificationReceiver::class.java).apply {
            this.action = action
            putExtra(NotificationReceiver.keyBundle, bundle)
        }
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        builder.addAction(
            iconResId,
            notificationButtonText(context, labelKey, labelResId),
            pendingIntent
        )
    }

    /**
     * Add action to notification via buttons or tap
     *
     * Which button(s) depends on the [notificationType], and the actions require
     * access to [taskWorker] and the [builder]
     */
    private fun addNotificationActions(
        taskWorker: TaskJobContext, notificationType: NotificationType, builder: Builder
    ) {
        val taskJsonString = bdJson.encodeToString<Task>(taskWorker.task)
        // add tap action for all notifications
        addTapIntent(taskWorker, taskJsonString, notificationType, builder)
        // add buttons depending on notificationType
        when (notificationType) {
            NotificationType.running -> {
                val cancelOrPauseBundle = Bundle().apply {
                    putString(NotificationReceiver.keyTaskId, taskWorker.task.taskId)
                }
                addBroadcastAction(
                    context = taskWorker.appContext,
                    builder = builder,
                    requestCode = taskWorker.notificationId,
                    action = NotificationReceiver.actionCancelActive,
                    bundle = cancelOrPauseBundle,
                    iconResId = R.drawable.outline_cancel_24,
                    labelKey = "Cancel",
                    labelResId = R.string.bg_downloader_cancel
                )
                if (taskWorker.taskCanResume && (taskWorker.notificationConfig?.paused != null)) {
                    addBroadcastAction(
                        context = taskWorker.appContext,
                        builder = builder,
                        requestCode = taskWorker.notificationId,
                        action = NotificationReceiver.actionPause,
                        bundle = cancelOrPauseBundle,
                        iconResId = R.drawable.outline_pause_24,
                        labelKey = "Pause",
                        labelResId = R.string.bg_downloader_pause
                    )
                }
            }

            NotificationType.paused -> {
                val pausedBundle = Bundle().apply {
                    putString(NotificationReceiver.keyTaskId, taskWorker.task.taskId)
                    putString(NotificationReceiver.keyTask, taskJsonString)
                    putString(
                        NotificationReceiver.keyNotificationConfig,
                        taskWorker.notificationConfigJsonString
                    )
                }
                addBroadcastAction(
                    context = taskWorker.appContext,
                    builder = builder,
                    requestCode = taskWorker.notificationId,
                    action = NotificationReceiver.actionCancelInactive,
                    bundle = pausedBundle,
                    iconResId = R.drawable.outline_cancel_24,
                    labelKey = "Cancel",
                    labelResId = R.string.bg_downloader_cancel
                )
                addBroadcastAction(
                    context = taskWorker.appContext,
                    builder = builder,
                    requestCode = taskWorker.notificationId,
                    action = NotificationReceiver.actionResume,
                    bundle = pausedBundle,
                    iconResId = R.drawable.outline_play_arrow_24,
                    labelKey = "Resume",
                    labelResId = R.string.bg_downloader_resume
                )
            }

            NotificationType.complete -> {}
            NotificationType.error -> {}
            NotificationType.canceled -> {}
        }
    }

    /**
     * Add tap intent to the [builder] for this notification
     *
     * If [taskJsonString] is not empty, information will be added such that
     * the activity can send a "notificationTap" message to Flutter
     */
    private fun addTapIntent(
        taskWorker: TaskJobContext,
        taskJsonString: String,
        notificationType: NotificationType,
        builder: Builder
    ) {
        val tapIntent = taskWorker.appContext.packageManager.getLaunchIntentForPackage(
            taskWorker.appContext.packageName
        )
        if (tapIntent != null) {
            val tapToken = NotificationTapStore.register(
                context = taskWorker.appContext,
                notificationId = taskWorker.notificationId,
                taskJson = taskJsonString,
                notificationConfigJson = taskWorker.notificationConfigJsonString,
                notificationTypeOrdinal = notificationType.ordinal
            )
            tapIntent.apply {
                setPackage(null)
                action = NotificationReceiver.actionTap
                addCategory(Intent.CATEGORY_LAUNCHER)
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
                putExtra(NotificationReceiver.keyTapToken, tapToken)
                putExtra(NotificationReceiver.keyNotificationId, taskWorker.notificationId)
            }
            val tapPendingIntent: PendingIntent = PendingIntent.getActivity(
                taskWorker.appContext,
                taskWorker.notificationId,
                tapIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.setContentIntent(tapPendingIntent)
        }
    }

    /**
     * Add Cancel action to groupNotification notification
     */
    private fun addGroupNotificationActions(
        taskWorker: TaskJobContext,
        notificationType: NotificationType,
        groupNotification: GroupNotification,
        builder: Builder
    ) {
        // add tap action for all notifications
        addTapIntent(taskWorker, "", notificationType, builder)
        // add cancel button for running notification
        if (notificationType == NotificationType.running) {
            val cancelBundle = Bundle().apply {
                putString(NotificationReceiver.keyGroupNotificationName, groupNotification.name)
            }
            addBroadcastAction(
                context = taskWorker.appContext,
                builder = builder,
                requestCode = groupNotification.notificationId,
                action = NotificationReceiver.actionCancelActive,
                bundle = cancelBundle,
                iconResId = R.drawable.outline_cancel_24,
                labelKey = "Cancel",
                labelResId = R.string.bg_downloader_cancel
            )
        }
    }

    /**
     * Display the notification presented by the [builder], for this
     * [notificationType]
     *
     * Checks for permissions, and if necessary asks for it
     */
    @SuppressLint("MissingPermission")
    private suspend fun displayNotification(
        taskWorker: TaskJobContext, notificationType: NotificationType, builder: Builder
    ) {
        with(NotificationManagerCompat.from(taskWorker.appContext)) {
            if (!taskWorker.runInForeground && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                // On Android 33+, check/ask for permission
                val status = PermissionsService.getPermissionStatus(
                    taskWorker.appContext,
                    PermissionType.notifications
                )
                if (status != PermissionStatus.granted) {
                    return
                }
            }
            val androidNotification = builder.build()
            if (taskWorker.runInForeground) {
                if (notificationType == NotificationType.running) {
                    if (taskWorker.isActive) {
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                                taskWorker.setForegroundNotification(
                                    taskWorker.notificationId,
                                    androidNotification,
                                    FOREGROUND_SERVICE_TYPE_DATA_SYNC
                                )
                            } else {
                                taskWorker.setForegroundNotification(
                                    taskWorker.notificationId, androidNotification, 0
                                )
                            }
                        } catch (e: Exception) {
                            Log.w(TAG, "Could not set foreground notification: ${e.message}")
                            taskWorker.runInForeground = false
                            notify(taskWorker.notificationId, androidNotification)
                        }
                    } else {
                        val groupId = taskWorker.notificationConfig?.groupNotificationId
                        val groupStillRunning = !groupId.isNullOrEmpty() &&
                            !removedNotificationIds.contains(taskWorker.notificationId) &&
                            mutex.withLock { groupNotifications[groupId]?.isFinished == false }
                        if (groupStillRunning) {
                            notify(taskWorker.notificationId, androidNotification)
                        }
                    }
                } else {
                    // to prevent the 'not running' notification getting killed as the foreground
                    // process is terminated, this notification is shown regularly, but with
                    // a delay
                    delay(200)
                    notify(taskWorker.notificationId, androidNotification)
                }
            } else {
                notify(taskWorker.notificationId, androidNotification)
            }
        }
    }


    /**
     * Returns true if the app is in the foreground, i.e. one of its activities is visible.
     *
     * Notifications are then posted silently (no sound, vibration or heads-up), even if the
     * app raised the channel's importance, matching iOS, where notifications are not presented
     * as a banner while the app is in the foreground
     */
    private fun appIsInForeground(): Boolean {
        val appProcessInfo = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(appProcessInfo)
        return appProcessInfo.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
    }

    /**
     * Create the notification channel to use for download notifications
     */
    private fun createNotificationChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager: NotificationManager = context.getSystemService(
                Context.NOTIFICATION_SERVICE
            ) as NotificationManager
            val name = context.getString(R.string.bg_downloader_notification_channel_name)
            val descriptionText = context.getString(
                R.string.bg_downloader_notification_channel_description
            )
            // Keep the importance of an existing channel (e.g. pre-created by the app),
            // as re-creating it with a lower importance would downgrade it.
            // Name and description are still updated, e.g. after a locale change
            val importance =
                notificationManager.getNotificationChannel(notificationChannelId)?.importance
                    ?: NotificationManager.IMPORTANCE_LOW
            val channel = NotificationChannel(
                notificationChannelId, name, importance
            ).apply {
                description = descriptionText
            }
            // Register the channel with the system
            notificationManager.createNotificationChannel(channel)
        }
        createdNotificationChannel = true
    }

    /**
     * Returns the notificationType related to this [status]
     */
    private fun notificationTypeForTaskStatus(status: TaskStatus): NotificationType {
        return when (status) {
            TaskStatus.enqueued, TaskStatus.running -> NotificationType.running
            TaskStatus.complete -> NotificationType.complete
            TaskStatus.paused -> NotificationType.paused
            TaskStatus.canceled -> NotificationType.canceled
            else -> NotificationType.error
        }
    }

    // Single-pass token regex so untrusted {filename} values cannot trigger secondary {metadata} expansion
    private val notificationTokenRegEx = Regex(
        """\{(displayName|filename|metadata|progress|networkSpeed|timeRemaining|numFinished|numFailed|numTotal)\}""",
        RegexOption.IGNORE_CASE
    )


    /**
     * Replace special tokens {displayName}, {filename}, {metadata}, {progress}, {networkSpeed},
     * {timeRemaining}, {numFinished} and {numTotal} with their respective values in a single pass.
     */
    internal fun replaceTokens(
        input: String,
        task: Task,
        progress: Double,
        networkSpeed: Double = -1.0,
        timeRemaining: Long? = null,
        groupNotification: GroupNotification? = null,
        numTotal: Int? = null,
        numFinished: Int? = null,
        numFailed: Int? = null
    ): String {
        val (unpackedFilename, _) = UriUtils.unpack(task.filename)
        val safeFilename = unpackedFilename ?: task.filename
        val progressString =
            if (progress in 0.0..1.0) (progress * 100).roundToInt().toString() + "%"
            else ""
        val networkSpeedString =
            if (networkSpeed <= 0.0 || !networkSpeed.isFinite()) "-- MB/s"
            else if (networkSpeed > 1) "${networkSpeed.roundToInt()} MB/s"
            else "${(networkSpeed * 1000).roundToInt()} kB/s"
        val timeRemainingString: String? = if (timeRemaining != null) {
            val hours = timeRemaining.div(3600000L)
            val minutes = (timeRemaining.mod(3600000L)).div(60000L)
            val seconds = (timeRemaining.mod(60000L)).div(1000L)
            if (timeRemaining < 0) "--:--"
            else if (hours > 0) String.format(Locale.US, "%02d:%02d:%02d", hours, minutes, seconds)
            else String.format(Locale.US, "%02d:%02d", minutes, seconds)
        } else {
            null
        }
        val effectiveNumTotal = numTotal ?: groupNotification?.numTotal
        val effectiveNumFinished = numFinished ?: groupNotification?.numFinished
        val effectiveNumFailed = numFailed ?: groupNotification?.numFailed
        val hasGroupCounts =
            effectiveNumTotal != null && effectiveNumFinished != null && effectiveNumFailed != null

        return notificationTokenRegEx.replace(input) { match ->
            when (match.groupValues[1].lowercase(Locale.ROOT)) {
                "displayname" -> task.displayName
                "filename" -> safeFilename
                "metadata" -> task.metaData
                "progress" -> progressString
                "networkspeed" -> networkSpeedString
                "timeremaining" -> timeRemainingString ?: match.value
                "numfinished" -> if (hasGroupCounts) "$effectiveNumFinished" else match.value
                "numfailed" -> if (hasGroupCounts) "$effectiveNumFailed" else match.value
                "numtotal" -> if (hasGroupCounts) "$effectiveNumTotal" else match.value
                else -> match.value
            }
        }
    }

    /** Add display notification request to the queue, and start the
     * queue if needed
     */
    private suspend fun addToNotificationQueue(
        taskWorker: TaskJobContext,
        notificationType: NotificationType? = null,
        builder: Builder? = null
    ) {
        mutex.withLock {
            addToNotificationQueueLocked(taskWorker, notificationType, builder)
        }
    }

    /** Add display notification request to the queue while [mutex] is already held */
    private fun addToNotificationQueueLocked(
        taskWorker: TaskJobContext,
        notificationType: NotificationType? = null,
        builder: Builder? = null
    ) {
        if (enqueueNotificationLocked(
                pendingNotifications,
                removedNotificationIds,
                taskWorker,
                notificationType,
                builder
            )
        ) {
            queue.trySend(Unit)
        }
    }

    internal fun enqueueNotificationLocked(
        pendingQueue: java.util.ArrayDeque<NotificationData>,
        removedIds: MutableSet<Int>,
        taskWorker: TaskJobContext,
        notificationType: NotificationType? = null,
        builder: Builder? = null,
        sdkInt: Int = Build.VERSION.SDK_INT
    ): Boolean {
        if (taskWorker.notificationId != 0) {
            if (notificationType != null && builder != null) {
                removedIds.remove(taskWorker.notificationId)
                if (taskWorker is UIDTNotificationTarget &&
                    notificationType != NotificationType.running &&
                    sdkInt >= 34
                ) {
                    taskWorker.pendingTerminalNotification = PendingTerminalNotification(
                        taskWorker.notificationId,
                        notificationType,
                        builder
                    )
                    val iterator = pendingQueue.iterator()
                    while (iterator.hasNext()) {
                        if (iterator.next().taskWorker === taskWorker) {
                            iterator.remove()
                        }
                    }
                    return false
                }
            } else {
                removedIds.add(taskWorker.notificationId)
                if (taskWorker is UIDTNotificationTarget) {
                    taskWorker.pendingTerminalNotification = null
                }
            }
        }
        pendingQueue.add(NotificationData(taskWorker, notificationType, builder))
        return true
    }

    internal fun finalizeUIDTJobNotificationLocked(
        pendingQueue: java.util.ArrayDeque<NotificationData>,
        removedIds: MutableSet<Int>,
        target: UIDTNotificationTarget,
        buildNotification: (Builder) -> android.app.Notification,
        detachPolicy: Int = JobService.JOB_END_NOTIFICATION_POLICY_DETACH
    ): UIDTFinishResult {
        target.isFinishing = true
        val notificationId = target.notificationId
        if (notificationId == 0) {
            return UIDTFinishResult(enqueueFallback = false, shouldRemoveTapStore = false)
        }

        val terminal = target.pendingTerminalNotification
        target.pendingTerminalNotification = null
        if (terminal != null) {
            val iterator = pendingQueue.iterator()
            while (iterator.hasNext()) {
                if (iterator.next().taskWorker === target) {
                    iterator.remove()
                }
            }
            val updated = target.setFinalNotification(
                terminal.notificationId,
                buildNotification(terminal.builder),
                detachPolicy
            )
            if (!updated) {
                pendingQueue.add(
                    NotificationData(target, terminal.notificationType, terminal.builder)
                )
                return UIDTFinishResult(enqueueFallback = true, shouldRemoveTapStore = false)
            }
            return UIDTFinishResult(enqueueFallback = false, shouldRemoveTapStore = false)
        }

        if (removedIds.contains(notificationId)) {
            val iterator = pendingQueue.iterator()
            while (iterator.hasNext()) {
                val next = iterator.next()
                if (next.notificationType == NotificationType.running &&
                    next.taskWorker.notificationId == notificationId
                ) {
                    iterator.remove()
                }
            }
            target.markNotificationForRemovalOnJobEnd(notificationId)
            return UIDTFinishResult(enqueueFallback = false, shouldRemoveTapStore = true)
        }

        return UIDTFinishResult(enqueueFallback = false, shouldRemoveTapStore = false)
    }

    /**
     * Finalize a UIDT job's notification before [JobService.jobFinished] is called so
     * `system_server` removes or detaches the final notification atomically even if
     * the app process is killed immediately after `jobFinished` (e.g. swiped from Recents).
     */
    internal suspend fun beforeUIDTJobFinished(jobContext: UIDTJobService.UIDTJobContext) {
        jobContext.isFinishing = true
        val notificationId = jobContext.notificationId
        val result = mutex.withLock {
            finalizeUIDTJobNotificationLocked(
                pendingQueue = pendingNotifications,
                removedIds = removedNotificationIds,
                target = jobContext,
                buildNotification = { it.build() }
            )
        }
        if (result.enqueueFallback) {
            queue.trySend(Unit)
        }
        if (result.shouldRemoveTapStore && notificationId != 0) {
            NotificationTapStore.remove(jobContext.appContext, notificationId)
        }
    }

    /**
     * Cancel a notification that was marked for removal while a UIDT job owned it,
     * once [JobService.jobFinished] has detached the notification from the job
     */
    internal fun onUIDTJobFinished(jobContext: UIDTJobService.UIDTJobContext) {
        val notificationId = jobContext.notificationId
        if (notificationId != 0 && removedNotificationIds.contains(notificationId)) {
            scope.launch {
                // jobFinished posts to the main looper before detaching in system_server
                withContext(Dispatchers.Main) {}
                delay(200)
                if (removedNotificationIds.remove(notificationId)) {
                    NotificationManagerCompat.from(jobContext.appContext).cancel(notificationId)
                    NotificationTapStore.remove(jobContext.appContext, notificationId)
                }
            }
        }
    }

    /**
     * Process the [notificationData], i.e. send the notification
     */
    private suspend fun processNotificationData(notificationData: NotificationData) {
        if (notificationData.notificationType != null && notificationData.builder != null) {
            displayNotification(
                notificationData.taskWorker,
                notificationData.notificationType,
                notificationData.builder
            )
        } else {
            // remove the notification
            val notificationId = notificationData.taskWorker.notificationId
            if (notificationId != 0) {
                with(NotificationManagerCompat.from(notificationData.taskWorker.appContext)) {
                    cancel(notificationId)
                }
                NotificationTapStore.remove(
                    notificationData.taskWorker.appContext,
                    notificationId
                )
            }
        }
    }

    /**
     * Return the [GroupNotification] this [taskId] belongs to, or
     * null if not part of a [GroupNotification]
     */
    fun groupNotificationWithTaskId(taskId: String): GroupNotification? {
        for (group in groupNotifications.values) {
            if (group.runningTasks.any { task -> task.taskId == taskId }) {
                return group
            }
        }
        return null
    }

    /**
     * Cancels all notifications and clears pending/group notification state (for testing only)
     */
    internal suspend fun clearAllForTesting(context: Context) {
        mutex.withLock {
            pendingNotifications.clear()
        }
        groupNotifications.clear()
        removedNotificationIds.clear()
        NotificationManagerCompat.from(context).cancelAll()
    }
}

/** Holds data required to construct a notification */
data class NotificationData(
    val taskWorker: TaskJobContext,
    val notificationType: NotificationType?,
    val builder: Builder?
)

internal data class PendingTerminalNotification(
    val notificationId: Int,
    val notificationType: NotificationType,
    val builder: Builder
)

internal interface UIDTNotificationTarget : TaskJobContext {
    var isFinishing: Boolean
    var pendingTerminalNotification: PendingTerminalNotification?
    fun markNotificationForRemovalOnJobEnd(notificationId: Int): Boolean
    fun setFinalNotification(
        notificationId: Int,
        notification: android.app.Notification,
        jobEndNotificationPolicy: Int
    ): Boolean
}

internal data class UIDTFinishResult(
    val enqueueFallback: Boolean,
    val shouldRemoveTapStore: Boolean
)

/**
 * Persisted payload associated with a posted notification tap action
 */
@OptIn(InternalSerializationApi::class)
@Serializable
internal data class StoredNotificationTap(
    val token: String,
    val taskJson: String,
    val notificationConfigJson: String?,
    val notificationTypeOrdinal: Int,
    val notificationId: Int,
    val createdAtMillis: Long
)

/**
 * Stores pending notification tap payloads locally keyed by notification ID and token,
 * backed directly by [TaskStore] `notification_taps`.
 */
internal class NotificationTapStoreEngine(
    private val store: TaskStore,
    private val clock: () -> Long = System::currentTimeMillis
) {
    companion object {
        private const val TOKEN_BYTE_LENGTH = 32
        private const val MAX_ENTRIES_BEFORE_PRUNE = 50
        internal const val PRUNE_GRACE_MILLIS = 60_000L
        private val HEX_CHARS = "0123456789abcdef".toCharArray()
    }

    private val lock = Any()
    private val secureRandom = SecureRandom()
    private val cache = HashMap<Int, StoredNotificationTap>()

    fun register(
        notificationId: Int,
        taskJson: String,
        notificationConfigJson: String?,
        notificationTypeOrdinal: Int,
        activeNotificationIds: (() -> Set<Int>?)? = null
    ): String {
        synchronized(lock) {
            val existing = loadEntryLocked(notificationId)
            if (existing != null &&
                existing.taskJson == taskJson &&
                existing.notificationConfigJson == notificationConfigJson &&
                existing.notificationTypeOrdinal == notificationTypeOrdinal
            ) {
                return existing.token
            }
            val token = generateToken()
            val now = clock()
            val entry = StoredNotificationTap(
                token = token,
                taskJson = taskJson,
                notificationConfigJson = notificationConfigJson,
                notificationTypeOrdinal = notificationTypeOrdinal,
                notificationId = notificationId,
                createdAtMillis = now
            )
            cache[notificationId] = entry
            store.putNotificationTap(
                StoredNotificationTapRow(
                    notificationId = notificationId,
                    token = token,
                    taskJson = taskJson,
                    notificationConfigJson = notificationConfigJson,
                    notificationType = notificationTypeOrdinal,
                    updatedAtMs = now
                )
            )
            if (store.countNotificationTaps() > MAX_ENTRIES_BEFORE_PRUNE && activeNotificationIds != null) {
                pruneLocked(activeNotificationIds())
            }
            return token
        }
    }

    fun resolve(
        notificationId: Int,
        token: String?,
        consumeIfTerminal: Boolean = true
    ): StoredNotificationTap? {
        if (token.isNullOrEmpty()) {
            return null
        }
        synchronized(lock) {
            val entry = loadEntryLocked(notificationId) ?: return null
            val matches = MessageDigest.isEqual(
                entry.token.toByteArray(Charsets.UTF_8),
                token.toByteArray(Charsets.UTF_8)
            )
            if (!matches) {
                return null
            }
            if (consumeIfTerminal && isTerminalType(entry.notificationTypeOrdinal)) {
                removeLocked(notificationId)
            }
            return entry
        }
    }

    fun remove(notificationId: Int) {
        synchronized(lock) {
            removeLocked(notificationId)
        }
    }

    fun prune(activeNotificationIds: Set<Int>?) {
        synchronized(lock) {
            pruneLocked(activeNotificationIds)
        }
    }

    private fun loadEntryLocked(notificationId: Int): StoredNotificationTap? {
        cache[notificationId]?.let { return it }
        val row = store.getNotificationTap(notificationId) ?: return null
        val entry = StoredNotificationTap(
            token = row.token,
            taskJson = row.taskJson,
            notificationConfigJson = row.notificationConfigJson,
            notificationTypeOrdinal = row.notificationType,
            notificationId = row.notificationId,
            createdAtMillis = row.updatedAtMs
        )
        cache[notificationId] = entry
        return entry
    }

    private fun removeLocked(notificationId: Int) {
        cache.remove(notificationId)
        store.deleteNotificationTap(notificationId)
    }

    private fun pruneLocked(activeNotificationIds: Set<Int>?) {
        if (activeNotificationIds == null) {
            return
        }
        val now = clock()
        for (row in store.getAllNotificationTaps()) {
            val id = row.notificationId
            if (id !in activeNotificationIds && (now - row.updatedAtMs) > PRUNE_GRACE_MILLIS) {
                removeLocked(id)
            }
        }
    }

    private fun isTerminalType(notificationTypeOrdinal: Int): Boolean {
        return notificationTypeOrdinal == NotificationType.complete.ordinal ||
            notificationTypeOrdinal == NotificationType.error.ordinal
    }

    private fun generateToken(): String {
        val bytes = ByteArray(TOKEN_BYTE_LENGTH)
        secureRandom.nextBytes(bytes)
        val chars = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            chars[i * 2] = HEX_CHARS[v ushr 4]
            chars[i * 2 + 1] = HEX_CHARS[v and 0x0F]
        }
        return String(chars)
    }
}

internal object NotificationTapStore {
    @Volatile
    private var engine: NotificationTapStoreEngine? = null

    private fun getEngine(context: Context): NotificationTapStoreEngine {
        return engine ?: synchronized(this) {
            engine ?: NotificationTapStoreEngine(
                TaskStoreProvider.getInstance(context)
            ).also { engine = it }
        }
    }

    fun register(
        context: Context,
        notificationId: Int,
        taskJson: String,
        notificationConfigJson: String?,
        notificationTypeOrdinal: Int
    ): String {
        return getEngine(context).register(
            notificationId = notificationId,
            taskJson = taskJson,
            notificationConfigJson = notificationConfigJson,
            notificationTypeOrdinal = notificationTypeOrdinal,
            activeNotificationIds = { getActiveNotificationIds(context) }
        )
    }

    fun resolve(context: Context, notificationId: Int, token: String?): StoredNotificationTap? {
        return getEngine(context).resolve(notificationId, token)
    }

    fun remove(context: Context, notificationId: Int) {
        getEngine(context).remove(notificationId)
    }

    fun prune(context: Context) {
        getEngine(context).prune(getActiveNotificationIds(context))
    }

    private fun getActiveNotificationIds(context: Context): Set<Int>? {
        return try {
            val manager = context.applicationContext
                .getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            manager?.activeNotifications?.map { it.id }?.toSet()
        } catch (_: Exception) {
            null
        }
    }
}
