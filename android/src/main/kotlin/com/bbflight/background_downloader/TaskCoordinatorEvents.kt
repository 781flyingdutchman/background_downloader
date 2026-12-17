package com.bbflight.background_downloader

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.encodeToString
import java.io.File

/**
 * External status-update entry point (used by [TaskRunner.processStatusUpdate] and
 * [LogicalTaskManager]). Handles sub-task interception, paused/terminal TaskStore bookkeeping,
 * `onTaskFinishedCallback`, and downstream dependency release for non-WorkManager tasks such as
 * parent `LogicalTask`s.
 */
internal suspend fun TaskCoordinator.emitStatusUpdate(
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
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val update = buildStatusUpdate(
        task = task,
        status = status,
        taskException = taskException,
        responseBody = responseBody,
        responseHeaders = responseHeaders,
        responseStatusCode = responseStatusCode,
        mimeType = mimeType,
        charSet = charSet
    )
    if (task.logicalParentId() != null) {
        if (status.isFinalState()) {
            store.deleteTask(task.taskId)
            QueueService.cleanupTaskId(task.taskId)
            if (task.options?.hasOnFinishCallback() == true) {
                Callbacks.invokeOnTaskFinishedCallback(appContext, update)
            }
        }
        if (status.isFinalState() || status == TaskStatus.paused) {
            LogicalTaskManager.onSubTaskStatusUpdate(appContext, update)
        }
        return
    }
    val chunkParentId = task.chunkParentId()
    if (chunkParentId != null) {
        if (status != TaskStatus.enqueued && status != TaskStatus.waitingToRetry) {
            BDPlugin.parallelDownloadTaskWorkers[chunkParentId]?.chunkStatusUpdate(
                task.taskId,
                status,
                taskException,
                responseBody
            )
        }
        return
    }

    if (status == TaskStatus.paused) {
        val resolvedCanResume = if (task.isLogicalTask()) {
            BDPlugin.getTaskCanResume(task.taskId) ?: task.allowPause
        } else {
            hasResumeData(appContext, task.taskId)
        }
        val resumeObj = if (task.isLogicalTask() && resolvedCanResume) {
            ResumeData(task, "", 0L, null)
        } else {
            getResumeData(appContext, task.taskId)
        }
        if (task.group != TaskRunner.chunkGroup) {
            val now = clock()
            val encodedResume = resumeObj?.let { bdJson.encodeToString(it) }
            coordinatorMutex.withLock {
                store.inTransaction {
                    val existing = store.getTask(task.taskId)
                    store.upsertTask(
                        StoredTaskRow(
                            taskId = task.taskId,
                            group = task.group,
                            host = task.host(),
                            taskType = task.taskType,
                            parentTaskId = task.compositeParentId(),
                            priority = task.priority,
                            creationTime = task.creationTime,
                            state = TaskState.paused,
                            generation = (existing?.generation ?: 0L) + 1L,
                            taskJson = bdJson.encodeToString(task),
                            notificationConfigJson = existing?.notificationConfigJson
                                ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                            resumeDataJson = encodedResume,
                            canResume = resolvedCanResume,
                            compositeStateJson = existing?.compositeStateJson,
                            createdAtMs = existing?.createdAtMs ?: now,
                            updatedAtMs = now
                        )
                    )
                }
            }
        }
        if (resolvedCanResume) {
            BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = true)
        } else {
            BDPlugin.setTaskCanResume(task.taskId, false)
        }
    }

    var depPlan = DependencyCompletionPlan()
    if (status.isFinalState()) {
        val hasFailedResume = status == TaskStatus.failed && hasResumeData(appContext, task.taskId)
        if (status != TaskStatus.failed) {
            deletePausedAndResumeData(appContext, task.taskId)
        } else {
            coordinatorMutex.withLock {
                store.inTransaction {
                    val existing = store.getTask(task.taskId)
                    if (existing != null && existing.state == TaskState.paused) {
                        if (existing.resumeDataJson != null) {
                            store.upsertTask(
                                existing.copy(
                                    state = TaskState.failedResumable,
                                    generation = existing.generation + 1L,
                                    canResume = true,
                                    updatedAtMs = clock()
                                )
                            )
                        } else {
                            store.deleteTask(task.taskId)
                        }
                    }
                }
            }
        }
        if (hasFailedResume) {
            BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = true)
        } else {
            BDPlugin.setTaskCanResume(task.taskId, false)
        }
        coordinatorMutex.withLock {
            store.inTransaction {
                depPlan = DependencyEvaluator.processCompletionInStore(
                    taskStore = store,
                    finishedTaskId = task.taskId,
                    status = status,
                    nowMs = clock(),
                    recordRecentCompletion = true
                )
            }
        }
    }

    emitStatusOnly(
        task = task,
        status = status,
        prefs = prefs,
        taskException = taskException,
        responseBody = responseBody,
        responseHeaders = responseHeaders,
        responseStatusCode = responseStatusCode,
        mimeType = mimeType,
        charSet = charSet,
        context = appContext
    )

    if (status.isFinalState()) {
        QueueService.cleanupTaskId(task.taskId)
        if (task.options?.hasOnFinishCallback() == true) {
            Callbacks.invokeOnTaskFinishedCallback(appContext, update)
        }
        processDependencyPlan(appContext, depPlan)
    }
}

internal suspend fun TaskCoordinator.emitStatusOnly(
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
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    when (status) {
        TaskStatus.complete -> emitProgressUpdate(task, 1.0, prefs, context = appContext)
        TaskStatus.failed -> emitProgressUpdate(task, -1.0, prefs, context = appContext)
        TaskStatus.canceled -> emitProgressUpdate(task, -2.0, prefs, context = appContext)
        TaskStatus.notFound -> emitProgressUpdate(task, -3.0, prefs, context = appContext)
        TaskStatus.paused -> emitProgressUpdate(task, -5.0, prefs, context = appContext)
        else -> {}
    }
    val update = buildStatusUpdate(
        task = task,
        status = status,
        taskException = taskException,
        responseBody = responseBody,
        responseHeaders = responseHeaders,
        responseStatusCode = responseStatusCode,
        mimeType = mimeType,
        charSet = charSet
    )
    postStatusUpdate(store, task, update, persistIfFinal = status.isFinalState())
}

internal suspend fun TaskCoordinator.emitProgressUpdate(
    task: Task,
    progress: Double,
    prefs: SharedPreferences,
    expectedFileSize: Long = -1,
    downloadSpeed: Double = -1.0,
    timeRemaining: Long = -1000,
    context: Context? = null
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
    val chunkParentId = task.chunkParentId()
    if (chunkParentId != null) {
        if (progress in 0.0..1.0) {
            BDPlugin.parallelDownloadTaskWorkers[chunkParentId]?.chunkProgressUpdate(
                task.taskId,
                progress
            )
        }
        return
    }
    if (task.providesProgressUpdates()) {
        val appContext = context?.applicationContext
        QueueService.postOnBackgroundChannel(
            BackgroundPost(
                task = task,
                method = "progressUpdate",
                arg = mutableListOf(progress, expectedFileSize, downloadSpeed, timeRemaining),
                onFail = {
                    Log.d(TaskRunner.TAG, "Could not post progress update -> storing locally")
                    if (appContext != null) {
                        TaskStoreProvider.getInstance(appContext).putUndeliveredEvent(
                            TaskStoreConstants.EVENT_TYPE_PROGRESS,
                            task.taskId,
                            bdJson.encodeToString(
                                TaskProgressUpdate(task, progress, expectedFileSize)
                            ),
                            clock()
                        )
                    }
                }
            )
        )
    }
}

internal suspend fun TaskCoordinator.processDependencyPlan(context: Context, plan: DependencyCompletionPlan) {
    if (plan.toPurge.isNotEmpty()) {
        emitCanceledForRows(context, plan.toPurge)
    }
    if (plan.toCancel.isNotEmpty()) {
        emitCanceledForRows(context, plan.toCancel)
    }
    if (plan.toLaunch.isNotEmpty()) {
        val appContext = context.applicationContext
        val store = TaskStoreProvider.getInstance(appContext)
        val hqActive = loadHoldingQueueConfig(appContext).active
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        for (depRow in plan.toLaunch) {
            val task = runCatching { bdJson.decodeFromString<Task>(depRow.taskJson) }.getOrNull()
                ?: continue
            val notifConfig = depRow.notificationConfigJson ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
            val now = clock()
            val delayMs = computeScheduledDelayMillis(task, now)
            if (delayMs != null) {
                val scheduledRow = coordinatorMutex.withLock {
                    store.inTransaction {
                        val current = store.getTask(task.taskId) ?: return@inTransaction null
                        if (current.state != TaskState.dependent || current.generation != depRow.generation) {
                            return@inTransaction null
                        }
                        val nextGen = current.generation + 1L
                        val row = current.copy(
                            state = TaskState.scheduled,
                            generation = nextGen,
                            nextRunAtMs = now + delayMs,
                            depRequiresStatus = null,
                            depMatchedAny = false,
                            updatedAtMs = now
                        )
                        store.upsertTask(row)
                        store.removeAllDependenciesForTask(task.taskId)
                        row
                    }
                } ?: continue
                TransferDispatcher.enqueueDelayedWake(
                    context = appContext,
                    wakeKind = "scheduled",
                    task = task,
                    generation = scheduledRow.generation,
                    delayMillis = delayMs,
                    requireWifiForLogicalTask = BDPlugin.taskRequiresWifi(task)
                )
                continue
            }
            if (task.isLogicalTask()) {
                val wakeRow = coordinatorMutex.withLock {
                    store.inTransaction {
                        val current = store.getTask(task.taskId) ?: return@inTransaction null
                        if (current.state != TaskState.dependent || current.generation != depRow.generation) {
                            return@inTransaction null
                        }
                        val nextGen = current.generation + 1L
                        val row = current.copy(
                            state = TaskState.scheduled,
                            generation = nextGen,
                            nextRunAtMs = now,
                            depRequiresStatus = null,
                            depMatchedAny = false,
                            updatedAtMs = now
                        )
                        store.upsertTask(row)
                        store.removeAllDependenciesForTask(task.taskId)
                        row
                    }
                } ?: continue
                TransferDispatcher.enqueueDelayedWake(
                    context = appContext,
                    wakeKind = "dependent_launch",
                    task = task,
                    generation = wakeRow.generation,
                    delayMillis = 0L,
                    requireWifiForLogicalTask = BDPlugin.taskRequiresWifi(task)
                )
                continue
            }
            if (hqActive) {
                val queued = coordinatorMutex.withLock {
                    store.inTransaction {
                        val current = store.getTask(task.taskId) ?: return@inTransaction false
                        if (current.state != TaskState.dependent || current.generation != depRow.generation) {
                            return@inTransaction false
                        }
                        val nextGen = current.generation + 1L
                        val queuedRow = current.copy(
                            state = TaskState.queued,
                            generation = nextGen,
                            depRequiresStatus = null,
                            depMatchedAny = false,
                            updatedAtMs = now
                        )
                        store.upsertTask(queuedRow)
                        store.removeAllDependenciesForTask(task.taskId)
                        true
                    }.also { if (it) ensureWatchdogLocked(appContext, store) }
                }
                if (!queued) continue
                NotificationService.registerEnqueue(
                    EnqueueItem(appContext, task, notifConfig),
                    success = true
                )
                advanceQueue(appContext)
            } else {
                val runningRow = coordinatorMutex.withLock {
                    store.inTransaction {
                        val current = store.getTask(task.taskId) ?: return@inTransaction null
                        if (current.state != TaskState.dependent || current.generation != depRow.generation) {
                            return@inTransaction null
                        }
                        val nextGen = current.generation + 1L
                        val uidtJobId = if (TransferDispatcher.shouldUseUidtJobScheduler(
                                appContext,
                                task.priority,
                                notifConfig
                            )
                        ) {
                            store.allocateUidtJobId()
                        } else {
                            null
                        }
                        val rRow = current.copy(
                            state = TaskState.running,
                            generation = nextGen,
                            depRequiresStatus = null,
                            depMatchedAny = false,
                            platformRef = uidtJobId?.let { "uidt:$it" },
                            updatedAtMs = now
                        )
                        store.upsertTask(rRow)
                        store.removeAllDependenciesForTask(task.taskId)
                        rRow
                    }
                } ?: continue
                val ok = TransferDispatcher.dispatchTransfer(
                    context = appContext,
                    task = task,
                    generation = runningRow.generation,
                    notificationConfigJsonString = notifConfig,
                    uidtJobId = TransferDispatcher.parseUidtJobId(runningRow.platformRef)
                )
                val stillValid = store.getTask(task.taskId)?.let {
                    it.state == TaskState.running && it.generation == runningRow.generation
                } == true
                if (!stillValid) {
                    if (ok) {
                        TransferDispatcher.cancelUidtJob(appContext, task.taskId, runningRow.platformRef)
                        TransferDispatcher.cancelWorkManagerByTag(appContext, "gen=${task.taskId}:${runningRow.generation}")
                    }
                } else if (!ok) {
                    handleDispatchFailure(appContext, store, runningRow, task)
                } else {
                    NotificationService.registerEnqueue(
                        EnqueueItem(appContext, task, notifConfig),
                        success = true
                    )
                }
            }
        }
    }
}

internal suspend fun TaskCoordinator.emitCanceledForRows(context: Context, rows: List<StoredTaskRow>) {
    if (rows.isEmpty()) return
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
    for (row in rows) {
        val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull() ?: continue
        val cancelUpdate = buildStatusUpdate(task = task, status = TaskStatus.canceled)
        var cascadePlan = DependencyCompletionPlan()
        coordinatorMutex.withLock {
            store.inTransaction {
                cascadePlan = DependencyEvaluator.processCompletionInStore(
                    taskStore = store,
                    finishedTaskId = task.taskId,
                    status = TaskStatus.canceled,
                    nowMs = clock(),
                    recordRecentCompletion = task.compositeParentId() == null
                )
            }
        }
        emitProgressUpdate(task, -2.0, prefs, context = appContext)
        postStatusUpdate(store, task, cancelUpdate, persistIfFinal = true)
        updateNotificationOnExternalCancel(
            context = appContext,
            task = task,
            notificationConfigJsonString = row.notificationConfigJson
                ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
            wasRunning = false
        )
        QueueService.cleanupTaskId(task.taskId)
        if (task.options?.hasOnFinishCallback() == true) {
            Callbacks.invokeOnTaskFinishedCallback(appContext, cancelUpdate)
        }
        processDependencyPlan(appContext, cascadePlan)
    }
}

internal suspend fun TaskCoordinator.emitFailureAfterExternalEnqueueError(
    context: Context,
    store: TaskStore,
    task: Task,
    notifConfig: String?
) {
    val prefs = PreferenceManager.getDefaultSharedPreferences(context)
    val update = TaskStatusUpdate(
        task = task,
        taskStatus = TaskStatus.failed,
        exception = TaskException(
            ExceptionType.general,
            description = "Could not start task after wakeup"
        ),
        responseBody = null,
        responseStatusCode = null,
        responseHeaders = null,
        mimeType = null,
        charSet = null
    )
    emitProgressUpdate(task, -1.0, prefs, context = context)
    postStatusUpdate(store, task, update, persistIfFinal = true)
    if (notifConfig != null) {
        NotificationService.updateNotificationForTask(
            context = context,
            task = task,
            notificationConfigJson = notifConfig,
            taskStatus = TaskStatus.failed
        )
    }
    QueueService.cleanupTaskId(task.taskId)
    if (task.options?.hasOnFinishCallback() == true) {
        Callbacks.invokeOnTaskFinishedCallback(context, update)
    }
    var depPlan = DependencyCompletionPlan()
    coordinatorMutex.withLock {
        store.inTransaction {
            depPlan = DependencyEvaluator.processCompletionInStore(
                taskStore = store,
                finishedTaskId = task.taskId,
                status = TaskStatus.failed,
                nowMs = clock(),
                recordRecentCompletion = task.compositeParentId() == null
            )
        }
    }
    processDependencyPlan(context, depPlan)
}

internal suspend fun TaskCoordinator.updateNotificationOnExternalCancel(
    context: Context,
    task: Task,
    notificationConfigJsonString: String?,
    wasRunning: Boolean
) {
    val groupNotification = NotificationService.groupNotificationWithTaskId(task.taskId)
    if (groupNotification != null) {
        NotificationService.updateNotificationForTask(
            context = context,
            task = task,
            notificationConfigJson = bdJson.encodeToString(groupNotification.notificationConfig),
            taskStatus = TaskStatus.canceled
        )
        return
    }
    if (notificationConfigJsonString != null && !wasRunning) {
        NotificationService.updateNotificationForTask(
            context = context,
            task = task,
            notificationConfigJson = notificationConfigJsonString,
            taskStatus = TaskStatus.canceled
        )
        return
    }
    NotificationManagerCompat.from(context).cancel(task.taskId.hashCode())
}

internal suspend fun TaskCoordinator.postStatusUpdate(
    store: TaskStore,
    task: Task,
    update: TaskStatusUpdate,
    persistIfFinal: Boolean
) {
    if (!task.providesStatusUpdates()) return
    val statusUpdateJson = bdJson.encodeToString(update)
    val eventTs = clock()
    if (persistIfFinal) {
        store.putUndeliveredEvent(
            TaskStoreConstants.EVENT_TYPE_STATUS,
            task.taskId,
            statusUpdateJson,
            eventTs
        )
    }
    QueueService.postOnBackgroundChannel(
        BackgroundPost(
            task = task,
            method = "statusUpdate",
            arg = update.argList,
            onFail = {
                Log.d(TaskRunner.TAG, "Could not post status update -> storing locally")
                store.putUndeliveredEvent(
                    TaskStoreConstants.EVENT_TYPE_STATUS,
                    task.taskId,
                    statusUpdateJson,
                    eventTs
                )
            },
            onSuccess = if (persistIfFinal) {
                {
                    store.deleteUndeliveredEvent(
                        TaskStoreConstants.EVENT_TYPE_STATUS,
                        task.taskId,
                        maxUpdatedAtMs = eventTs
                    )
                }
            } else {
                null
            }
        )
    )
}

internal fun TaskCoordinator.buildStatusUpdate(
    task: Task,
    status: TaskStatus,
    taskException: TaskException? = null,
    responseBody: String? = null,
    responseHeaders: Map<String, String>? = null,
    responseStatusCode: Int? = null,
    mimeType: String? = null,
    charSet: String? = null
): TaskStatusUpdate = if (status.isFinalState()) {
    TaskStatusUpdate(
        task = task,
        taskStatus = status,
        exception = if (status == TaskStatus.failed) {
            taskException ?: TaskException(ExceptionType.general)
        } else {
            null
        },
        responseBody = responseBody,
        responseStatusCode = if (status == TaskStatus.complete || status == TaskStatus.notFound) {
            responseStatusCode
        } else {
            null
        },
        responseHeaders = responseHeaders?.filterNotNull()?.mapKeys { it.key.lowercase() },
        mimeType = mimeType,
        charSet = charSet
    )
} else {
    TaskStatusUpdate(
        task = task,
        taskStatus = status,
        exception = null,
        responseBody = null,
        responseStatusCode = null,
        responseHeaders = null,
        mimeType = null,
        charSet = null
    )
}
