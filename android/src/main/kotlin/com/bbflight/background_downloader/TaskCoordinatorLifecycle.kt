package com.bbflight.background_downloader

import android.content.Context
import androidx.preference.PreferenceManager
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlin.math.max

/**
 * Handles completion, failure/retry, pause, or cancellation of an executing transfer run.
 */
internal suspend fun TaskCoordinator.onTransferFinished(
    context: Context,
    task: Task,
    generation: Long,
    status: TaskStatus,
    taskException: TaskException? = null,
    responseBody: String? = null,
    responseHeaders: Map<String, String>? = null,
    responseStatusCode: Int? = null,
    mimeType: String? = null,
    charSet: String? = null,
    notificationConfigJsonString: String? = null,
    retryResumeData: ResumeData? = null
): TransferFinishedOutcome {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
    val isChild = task.logicalParentId() != null
    val chunkParentId = task.chunkParentId()

    // 1. Intercept WiFi re-enqueue transitions before modifying retry/terminal state
    if ((status.isFinalState() || status == TaskStatus.paused) && isPendingReEnqueue(task)) {
        var matchedGeneration = false
        var reEnqueueResumeData: ResumeData? = null
        var tempResumeToDelete: ResumeData? = null
        var effectiveNotifConfig = notificationConfigJsonString ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
        coordinatorMutex.withLock {
            store.inTransaction {
                val existing = store.getTask(task.taskId)
                val matching = existing != null &&
                    (generation == 0L || existing.generation == generation)
                if (matching) {
                    matchedGeneration = true
                    tasksToReEnqueue.remove(task)
                    if (effectiveNotifConfig == null) {
                        effectiveNotifConfig = existing.notificationConfigJson
                    }
                    if (status == TaskStatus.paused) {
                        reEnqueueResumeData = decodeResumeData(existing.resumeDataJson)
                    } else {
                        tempResumeToDelete = decodeResumeData(existing.resumeDataJson)
                    }
                    store.deleteTask(task.taskId)
                }
            }
        }
        if (matchedGeneration) {
            ActiveTransferRegistry.unregister(task.taskId, generation)
            if (status != TaskStatus.paused && tempResumeToDelete != null) {
                deleteTempFilesForResumeData(appContext, task, tempResumeToDelete)
            }
            if (status == TaskStatus.paused || status == TaskStatus.canceled || status == TaskStatus.failed) {
                WiFi.reEnqueue(
                    EnqueueItem(
                        context = appContext,
                        task = task,
                        notificationConfigJsonString = effectiveNotifConfig,
                        resumeData = reEnqueueResumeData
                    )
                )
            }
            if (tasksToReEnqueue.isEmpty()) {
                WiFi.reEnqueue(null)
            }
            if ((status == TaskStatus.paused || status == TaskStatus.canceled || status == TaskStatus.failed) &&
                isHoldingQueueActive(appContext) &&
                task.providesStatusUpdates()
            ) {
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
                postStatusUpdate(store, task, enqueuedUpdate, persistIfFinal = false)
            }
            advanceQueue(appContext)
            return TransferFinishedOutcome(
                stale = false,
                willRetry = false,
                finalStatus = status,
                reEnqueued = true
            )
        }
    }

    // Legacy compatibility path for direct callers with generation == 0L outside TaskStore
    val hasTrackedRow = store.getTask(task.taskId) != null
    if (generation == 0L && !hasTrackedRow) {
        ActiveTransferRegistry.unregister(task.taskId, generation)
        emitStatusUpdate(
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
        return TransferFinishedOutcome(stale = false, willRetry = false, finalStatus = status)
    }

    var isStale = false
    var retryDecision: RetryDecision? = null
    var retryAtMs = 0L
    var retryTask: Task = task
    var newGeneration = generation
    var depPlan = DependencyCompletionPlan()
    var effectiveNotifConfig = notificationConfigJsonString ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
    var pauseCanResume = false
    var finalCanResume = false
    var statusUpdateToSend: TaskStatusUpdate? = null
    var tempResumeToDeleteOnSuccess: ResumeData? = null
    var notifyLogicalChild = false
    var notifyChunkParentId: String? = null

    coordinatorMutex.withLock {
        store.inTransaction {
            val now = clock()
            val row = store.getTask(task.taskId)
            if (row == null ||
                row.state != TaskState.running ||
                (generation != 0L && row.generation != generation)
            ) {
                isStale = true
                return@inTransaction
            }
            if (effectiveNotifConfig == null) {
                effectiveNotifConfig = row.notificationConfigJson
            }

            // Child sub-task of LogicalTask: clean up row and notify LogicalTaskManager outside lock
            if (isChild) {
                notifyLogicalChild = true
                if (status.isFinalState()) {
                    store.deleteTask(task.taskId)
                } else if (status == TaskStatus.paused) {
                    store.upsertTask(
                        row.copy(
                            state = TaskState.paused,
                            generation = row.generation + 1L,
                            updatedAtMs = now
                        )
                    )
                }
                return@inTransaction
            }

            // Check retry eligibility on failure (shared by top-level transfers and parallel chunks)
            if (status == TaskStatus.failed && task.retries > 0) {
                val durableBytes = retryResumeData?.requiredStartByte ?: 0L
                val decision = RetryPolicy.evaluateRetry(
                    task = task,
                    durableBytes = durableBytes,
                    highWaterMarkBytes = row.retryHighWaterBytes,
                    totalRetriesUsed = row.retryTotalUsed
                )
                if (decision.willRetry) {
                    retryDecision = decision
                    newGeneration = row.generation + 1L
                    retryTask = task.copyWith(retriesRemaining = decision.nextRetriesRemaining)
                    retryAtMs = now + decision.delaySeconds * 1000L
                    val retryResume = retryResumeData?.copy(task = retryTask)
                    store.upsertTask(
                        row.copy(
                            state = TaskState.retrying,
                            generation = newGeneration,
                            taskJson = bdJson.encodeToString(retryTask),
                            notificationConfigJson = effectiveNotifConfig,
                            resumeDataJson = retryResume?.let { bdJson.encodeToString(it) },
                            canResume = retryResume != null,
                            nextRunAtMs = retryAtMs,
                            retryHighWaterBytes = decision.newHighWaterMarkBytes,
                            retryTotalUsed = decision.newTotalRetriesUsed,
                            platformRef = null,
                            updatedAtMs = now
                        )
                    )
                    return@inTransaction
                }
            }

            // ParallelDownloadTask chunk: keep chunk persistence internal and route status directly to parent runner
            if (chunkParentId != null) {
                notifyChunkParentId = chunkParentId
                if (status == TaskStatus.paused) {
                    val existingResumeJson = row.resumeDataJson
                    if (existingResumeJson != null) {
                        store.upsertTask(
                            row.copy(
                                state = TaskState.failedResumable,
                                generation = row.generation + 1L,
                                resumeDataJson = existingResumeJson,
                                canResume = true,
                                platformRef = null,
                                updatedAtMs = now
                            )
                        )
                    } else {
                        store.deleteTask(task.taskId)
                    }
                } else if (status.isFinalState()) {
                    tempResumeToDeleteOnSuccess = decodeResumeData(row.resumeDataJson)
                    store.deleteTask(task.taskId)
                }
                return@inTransaction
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
            statusUpdateToSend = update

            if (status == TaskStatus.paused) {
                val existingResumeJson = row.resumeDataJson
                val resolvedResumeJson = if (task.isLogicalTask()) {
                    val cr = BDPlugin.getTaskCanResume(task.taskId) ?: task.allowPause
                    pauseCanResume = cr
                    if (cr) existingResumeJson ?: bdJson.encodeToString(ResumeData(task, "", 0L, null)) else null
                } else {
                    pauseCanResume = existingResumeJson != null
                    existingResumeJson
                }
                if (task.group == TaskRunner.chunkGroup) {
                    if (resolvedResumeJson != null) {
                        store.upsertTask(
                            row.copy(
                                state = TaskState.failedResumable,
                                generation = row.generation + 1L,
                                resumeDataJson = resolvedResumeJson,
                                canResume = pauseCanResume,
                                platformRef = null,
                                updatedAtMs = now
                            )
                        )
                    } else {
                        store.deleteTask(task.taskId)
                    }
                } else {
                    store.upsertTask(
                        row.copy(
                            state = TaskState.paused,
                            generation = row.generation + 1L,
                            taskJson = bdJson.encodeToString(task),
                            notificationConfigJson = effectiveNotifConfig,
                            resumeDataJson = resolvedResumeJson,
                            canResume = pauseCanResume,
                            retryHighWaterBytes = 0L,
                            retryTotalUsed = 0,
                            platformRef = null,
                            updatedAtMs = now
                        )
                    )
                }
                return@inTransaction
            }

            if (status.isFinalState()) {
                val existingResume = decodeResumeData(row.resumeDataJson)
                if (status == TaskStatus.failed && existingResume != null) {
                    finalCanResume = true
                    store.upsertTask(
                        row.copy(
                            state = TaskState.failedResumable,
                            generation = row.generation + 1L,
                            taskJson = bdJson.encodeToString(task),
                            notificationConfigJson = effectiveNotifConfig,
                            resumeDataJson = row.resumeDataJson,
                            canResume = true,
                            retryHighWaterBytes = 0L,
                            retryTotalUsed = 0,
                            platformRef = null,
                            updatedAtMs = now
                        )
                    )
                } else {
                    finalCanResume = false
                    tempResumeToDeleteOnSuccess = existingResume
                    store.deleteTask(task.taskId)
                }

                if (task.providesStatusUpdates()) {
                    store.putUndeliveredEvent(
                        TaskStoreConstants.EVENT_TYPE_STATUS,
                        task.taskId,
                        bdJson.encodeToString(update),
                        now
                    )
                }
                depPlan = DependencyEvaluator.processCompletionInStore(
                    taskStore = store,
                    finishedTaskId = task.taskId,
                    status = status,
                    nowMs = now,
                    recordRecentCompletion = true
                )
            }
        }
    }

    // Release physical slot immediately after transaction commits
    ActiveTransferRegistry.unregister(task.taskId, generation)

    if (isStale) {
        advanceQueue(appContext)
        return TransferFinishedOutcome(stale = true, willRetry = false, finalStatus = status)
    }

    if (notifyLogicalChild) {
        if (status == TaskStatus.failed) {
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
        }
        if (status.isFinalState()) {
            QueueService.cleanupTaskId(task.taskId)
        }
        val subUpdate = buildStatusUpdate(
            task = task,
            status = status,
            taskException = taskException,
            responseBody = responseBody,
            responseHeaders = responseHeaders,
            responseStatusCode = responseStatusCode,
            mimeType = mimeType,
            charSet = charSet
        )
        if (status.isFinalState() && task.options?.hasOnFinishCallback() == true) {
            Callbacks.invokeOnTaskFinishedCallback(appContext, subUpdate)
        }
        if (status.isFinalState() || status == TaskStatus.paused) {
            LogicalTaskManager.onSubTaskStatusUpdate(appContext, subUpdate)
        }
        advanceQueue(appContext)
        return TransferFinishedOutcome(stale = false, willRetry = false, finalStatus = status)
    }

    if (notifyChunkParentId != null) {
        if (status == TaskStatus.failed) {
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
        }
        if (status.isFinalState()) {
            if (tempResumeToDeleteOnSuccess != null) {
                deleteTempFilesForResumeData(appContext, task, tempResumeToDeleteOnSuccess)
            }
            QueueService.cleanupTaskId(task.taskId)
        }
        BDPlugin.parallelDownloadTaskWorkers[notifyChunkParentId]?.chunkStatusUpdate(
            task.taskId,
            status,
            taskException,
            responseBody
        )
        advanceQueue(appContext)
        return TransferFinishedOutcome(stale = false, willRetry = false, finalStatus = status)
    }

    val pendingRetry = retryDecision
    if (pendingRetry != null) {
        TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
        QueueService.cleanupTaskId(task.taskId)
        TransferDispatcher.enqueueDelayedWake(
            context = appContext,
            wakeKind = "retry",
            task = retryTask,
            generation = newGeneration,
            delayMillis = pendingRetry.delaySeconds * 1000L
        )
        if (chunkParentId == null) {
            emitStatusOnly(
                task = retryTask,
                status = TaskStatus.waitingToRetry,
                prefs = prefs,
                context = appContext
            )
            emitProgressUpdate(
                task = retryTask,
                progress = -4.0,
                prefs = prefs,
                context = appContext
            )
        }
        advanceQueue(appContext)
        return TransferFinishedOutcome(stale = false, willRetry = true, finalStatus = status)
    }

    if (tempResumeToDeleteOnSuccess != null) {
        deleteTempFilesForResumeData(appContext, task, tempResumeToDeleteOnSuccess)
    }

    if (status == TaskStatus.paused) {
        if (pauseCanResume) {
            BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = true)
        } else {
            BDPlugin.setTaskCanResume(task.taskId, false)
        }
        emitProgressUpdate(task, -5.0, prefs, context = appContext)
        statusUpdateToSend?.let { postStatusUpdate(store, task, it, persistIfFinal = false) }
        advanceQueue(appContext)
        return TransferFinishedOutcome(stale = false, willRetry = false, finalStatus = status)
    }

    // Terminal state handling
    val terminalProgress = when (status) {
        TaskStatus.complete -> 1.0
        TaskStatus.failed -> -1.0
        TaskStatus.canceled -> -2.0
        TaskStatus.notFound -> -3.0
        else -> null
    }
    if (terminalProgress != null) {
        emitProgressUpdate(task, terminalProgress, prefs, context = appContext)
    }
    if (finalCanResume) {
        BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = true)
    } else {
        BDPlugin.setTaskCanResume(task.taskId, false)
    }
    statusUpdateToSend?.let { update ->
        postStatusUpdate(store, task, update, persistIfFinal = true)
    }
    if (status == TaskStatus.failed) {
        TransferDispatcher.cancelWorkManagerByTag(appContext, "gen=${task.taskId}:$generation")
    }
    QueueService.cleanupTaskId(task.taskId)
    val finishUpdate = statusUpdateToSend
    if (status.isFinalState() && task.options?.hasOnFinishCallback() == true && finishUpdate != null) {
        Callbacks.invokeOnTaskFinishedCallback(appContext, finishUpdate)
    }
    processDependencyPlan(appContext, depPlan)
    advanceQueue(appContext)
    return TransferFinishedOutcome(stale = false, willRetry = false, finalStatus = status)
}

/**
 * Wakes up a scheduled or retrying task when [DelayedWakeWorker] fires.
 * No-op if the task was already canceled/paused/replaced (detected via [generation]).
 */
internal suspend fun TaskCoordinator.onDelayedWake(
    context: Context,
    taskId: String,
    generation: Long,
    wakeKind: String
): Boolean {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val expectedState = if (wakeKind == "retry") TaskState.retrying else TaskState.scheduled
    val hqActive = loadHoldingQueueConfig(appContext).active

    var targetRow: StoredTaskRow? = null
    var targetTask: Task? = null
    var delegateLogical = false
    coordinatorMutex.withLock {
        store.inTransaction {
            val now = clock()
            val row = store.getTask(taskId) ?: return@inTransaction
            if (row.state != expectedState || (generation != 0L && row.generation != generation)) {
                return@inTransaction
            }
            val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
            if (task == null) {
                store.deleteTask(taskId)
                return@inTransaction
            }
            targetTask = task
            if (task.isLogicalTask()) {
                store.deleteTask(taskId)
                targetRow = row
                delegateLogical = true
                return@inTransaction
            }
            val nextGen = row.generation + 1L
            val resumeJson = row.resumeDataJson
            if (hqActive) {
                val queuedRow = row.copy(
                    state = TaskState.queued,
                    generation = nextGen,
                    resumeDataJson = resumeJson,
                    nextRunAtMs = null,
                    platformRef = null,
                    updatedAtMs = now
                )
                store.upsertTask(queuedRow)
                targetRow = queuedRow
            } else {
                val uidtJobId = if (TransferDispatcher.shouldUseUidtJobScheduler(
                        appContext,
                        task.priority,
                        row.notificationConfigJson
                    )
                ) {
                    store.allocateUidtJobId()
                } else {
                    null
                }
                val runningRow = row.copy(
                    state = TaskState.running,
                    generation = nextGen,
                    resumeDataJson = resumeJson,
                    nextRunAtMs = null,
                    platformRef = uidtJobId?.let { "uidt:$it" },
                    updatedAtMs = now
                )
                store.upsertTask(runningRow)
                targetRow = runningRow
            }
        }
    }

    val row = targetRow ?: return true
    val task = targetTask ?: return true
    QueueService.markTaskActive(task.taskId)
    row.notificationConfigJson?.let {
        BDPlugin.notificationConfigJsonStrings[task.taskId] = it
    }

    if (delegateLogical) {
        val ok = LogicalTaskManager.enqueue(
            appContext,
            task,
            row.notificationConfigJson,
            skipEnqueuedStatusUpdate = true
        )
        if (!ok) {
            emitFailureAfterExternalEnqueueError(appContext, store, task, row.notificationConfigJson)
        }
        return true
    }

    val isRetryWake = wakeKind == "retry"
    if (hqActive) {
        if (isRetryWake) {
            emitStatusOnly(
                task = task,
                status = TaskStatus.enqueued,
                prefs = PreferenceManager.getDefaultSharedPreferences(appContext),
                context = appContext
            )
        }
        NotificationService.registerEnqueue(
            EnqueueItem(appContext, task, row.notificationConfigJson, decodeResumeData(row.resumeDataJson)),
            success = true
        )
        coordinatorMutex.withLock { ensureWatchdogLocked(appContext, store) }
        advanceQueue(appContext)
    } else {
        val uidtJobId = TransferDispatcher.parseUidtJobId(row.platformRef)
        val ok = TransferDispatcher.dispatchTransfer(
            context = appContext,
            task = task,
            generation = row.generation,
            notificationConfigJsonString = row.notificationConfigJson,
            uidtJobId = uidtJobId
        )
        val stillValid = store.getTask(task.taskId)?.let {
            it.state == TaskState.running && it.generation == row.generation
        } == true
        if (!stillValid) {
            if (ok) {
                TransferDispatcher.cancelUidtJob(appContext, task.taskId, row.platformRef)
                TransferDispatcher.cancelWorkManagerByTag(appContext, "gen=${task.taskId}:${row.generation}")
            }
            return true
        }
        if (!ok) {
            handleDispatchFailure(appContext, store, row, task)
        } else {
            if (isRetryWake) {
                emitStatusOnly(
                    task = task,
                    status = TaskStatus.enqueued,
                    prefs = PreferenceManager.getDefaultSharedPreferences(appContext),
                    context = appContext
                )
            }
            NotificationService.registerEnqueue(
                EnqueueItem(appContext, task, row.notificationConfigJson, decodeResumeData(row.resumeDataJson)),
                success = true
            )
        }
    }
    return true
}

/**
 * Fallback for pre-upgrade WorkManager delayed workers (`RetryWorker`, `ScheduledTaskWorker`,
 * `DependentTaskLaunchWorker`) whose v1 rows were migrated into [TaskStore] with `generation = 1`.
 */
internal suspend fun TaskCoordinator.onLegacyDelayedWake(
    context: Context,
    taskId: String,
    wakeKind: String
): Boolean = onDelayedWake(context, taskId, generation = 0L, wakeKind = wakeKind)
