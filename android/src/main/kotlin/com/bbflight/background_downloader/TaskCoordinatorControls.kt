package com.bbflight.background_downloader

import android.app.job.JobScheduler
import android.content.Context
import android.os.Build
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.WorkManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import java.io.File

/**
 * Cancels all tasks in [taskIds] across dependent, scheduled, queued, retrying, running,
 * paused, and LogicalTask states.
 */
internal suspend fun TaskCoordinator.cancel(context: Context, taskIds: Collection<String>): Boolean {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    var allSucceeded = true
    val regularIds = ArrayList<String>()

    for (taskId in taskIds) {
        if (LogicalTaskManager.hasTask(appContext, taskId)) {
            allSucceeded = allSucceeded && LogicalTaskManager.cancel(appContext, taskId)
        } else {
            regularIds.add(taskId)
        }
    }
    if (regularIds.isEmpty()) return allSucceeded

    val canceledRows = ArrayList<StoredTaskRow>()
    val canceledChildRows = ArrayList<StoredTaskRow>()
    var combinedDepPlan = DependencyCompletionPlan()
    val missingIds = ArrayList<String>()

    coordinatorMutex.withLock {
        store.inTransaction {
            val now = clock()
            val deleted = store.deleteTasksByIds(
                regularIds,
                states = TaskStoreConstants.taskForIdStates
            )
            val deletedMap = deleted.associateBy { it.taskId }
            val toCancelDeps = ArrayList<StoredTaskRow>()
            val toLaunchDeps = ArrayList<StoredTaskRow>()
            val toPurgeDeps = ArrayList<StoredTaskRow>()

            for (id in regularIds) {
                val row = deletedMap[id]
                if (row != null) {
                    canceledRows.add(row)
                    val plan = DependencyEvaluator.processCompletionInStore(
                        taskStore = store,
                        finishedTaskId = id,
                        status = TaskStatus.canceled,
                        nowMs = now,
                        recordRecentCompletion = row.parentTaskId == null
                    )
                    toCancelDeps.addAll(plan.toCancel)
                    toLaunchDeps.addAll(plan.toLaunch)
                    toPurgeDeps.addAll(plan.toPurge)
                    if (row.parentTaskId == null && row.taskType == "ParallelDownloadTask") {
                        val children = store.queryTasks(parentTaskId = row.taskId, includeChildren = true)
                        if (children.isNotEmpty()) {
                            val deletedChildren = store.deleteTasksByIds(children.map { it.taskId })
                            canceledChildRows.addAll(deletedChildren)
                        }
                    }
                } else {
                    missingIds.add(id)
                }
            }
            combinedDepPlan = DependencyCompletionPlan(toCancelDeps, toLaunchDeps, toPurgeDeps)
        }
    }

    val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
    for (childRow in canceledChildRows) {
        if (childRow.state == TaskState.running) {
            ActiveTransferRegistry.cancelActiveHooks(childRow.taskId)
            TransferDispatcher.cancelUidtJob(appContext, childRow.taskId, childRow.platformRef)
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${childRow.taskId}")
        } else if (childRow.state == TaskState.scheduled || childRow.state == TaskState.retrying) {
            TransferDispatcher.cancelDelayedWakeWork(appContext, childRow.taskId)
        }
        val childTask = runCatching { bdJson.decodeFromString<Task>(childRow.taskJson) }.getOrNull()
        if (childTask != null) {
            decodeResumeData(childRow.resumeDataJson)?.let {
                deleteTempFilesForResumeData(appContext, childTask, it)
            }
            if (childTask.group == TaskRunner.chunkGroup) {
                runCatching { File(childTask.filePath(appContext)).delete() }
            }
            QueueService.cleanupTaskId(childTask.taskId)
        }
    }
    for (row in canceledRows) {
        val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
        if (row.taskType == "ParallelDownloadTask") {
            BDPlugin.parallelDownloadTaskWorkers[row.taskId]?.cancelAllChunkTasks()
        }
        if (row.state == TaskState.running) {
            ActiveTransferRegistry.cancelActiveHooks(row.taskId)
            TransferDispatcher.cancelUidtJob(appContext, row.taskId, row.platformRef)
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${row.taskId}")
        } else if (row.state == TaskState.scheduled || row.state == TaskState.retrying) {
            TransferDispatcher.cancelDelayedWakeWork(appContext, row.taskId)
        }
        if (task != null) {
            decodeResumeData(row.resumeDataJson)?.let {
                deleteTempFilesForResumeData(appContext, task, it)
            }
            val isReEnqueue = (row.state == TaskState.running || row.state == TaskState.queued) &&
                tasksToReEnqueue.remove(task)
            if (isReEnqueue) {
                WiFi.reEnqueue(
                    EnqueueItem(
                        appContext,
                        task,
                        row.notificationConfigJson ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                        resumeData = null
                    )
                )
                if (tasksToReEnqueue.isEmpty()) {
                    WiFi.reEnqueue(null)
                }
                if (row.parentTaskId == null && isHoldingQueueActive(appContext) && task.providesStatusUpdates()) {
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
            } else if (row.parentTaskId == null) {
                val cancelUpdate = buildStatusUpdate(task = task, status = TaskStatus.canceled)
                emitProgressUpdate(task, -2.0, prefs, context = appContext)
                postStatusUpdate(store, task, cancelUpdate, persistIfFinal = true)
                BDPlugin.setTaskCanResume(task.taskId, false)
                updateNotificationOnExternalCancel(
                    context = appContext,
                    task = task,
                    notificationConfigJsonString = row.notificationConfigJson
                        ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                    wasRunning = row.state == TaskState.running
                )
                QueueService.cleanupTaskId(task.taskId)
                if (task.options?.hasOnFinishCallback() == true) {
                    Callbacks.invokeOnTaskFinishedCallback(appContext, cancelUpdate)
                }
            } else {
                if (task.group == TaskRunner.chunkGroup) {
                    runCatching { File(task.filePath(appContext)).delete() }
                }
                QueueService.cleanupTaskId(task.taskId)
            }
        } else {
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${row.taskId}")
            TransferDispatcher.cancelDelayedWakeWork(appContext, row.taskId)
            NotificationManagerCompat.from(appContext).cancel(row.taskId.hashCode())
        }
    }

    // Legacy / fallback check for any OS job not tracked in TaskStore
    for (missingId in missingIds) {
        val foundLegacy = cancelMissingLegacyTask(appContext, missingId)
        if (!foundLegacy) {
            allSucceeded = false
        }
    }

    processDependencyPlan(appContext, combinedDepPlan)
    if (canceledRows.any { it.state == TaskState.running || it.state == TaskState.queued }) {
        advanceQueue(appContext)
    }
    return allSucceeded
}

internal suspend fun TaskCoordinator.cancelMissingLegacyTask(context: Context, taskId: String): Boolean {
    var found = false
    if (Build.VERSION.SDK_INT >= 34) {
        val jobScheduler =
            context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        jobScheduler.getPendingJob(taskId.hashCode())?.let { jobInfo ->
            val raw = jobInfo.extras.getString(TransferWorker.keyTask)
            val task = raw?.let { runCatching { bdJson.decodeFromString<Task>(it) }.getOrNull() }
            if (task?.taskId == taskId) {
                found = true
                if (task.compositeParentId() == null) {
                    emitStatusUpdate(
                        task = task,
                        status = TaskStatus.canceled,
                        prefs = PreferenceManager.getDefaultSharedPreferences(context),
                        context = context
                    )
                    updateNotificationOnExternalCancel(context, task, null, wasRunning = true)
                }
                jobScheduler.cancel(jobInfo.id)
            }
        }
    }
    val workInfos = withContext(Dispatchers.IO) {
        runCatching { WorkManager.getInstance(context).getWorkInfosByTag("taskId=$taskId").get() }
            .getOrDefault(emptyList())
    }
    if (workInfos.any { !it.state.isFinished }) {
        found = true
        TransferDispatcher.cancelWorkManagerByTag(context, "taskId=$taskId")
    }
    return found
}

internal data class PauseTransactionOutcome(
    val handled: Boolean = false,
    val result: Boolean = false,
    val isRunningPause: Boolean = false,
    val fromState: TaskState? = null,
    val pausedTransitionRow: StoredTaskRow? = null,
    val pausedTransitionTask: Task? = null
)

internal fun isPausableDownloadTask(task: Task): Boolean =
    !task.isLogicalTask() && task.allowPause && task.isDownloadTask() && task.post == null

internal fun TaskCoordinator.pauseInStore(
    store: TaskStore,
    taskId: String,
    now: Long
): PauseTransactionOutcome = store.inTransaction {
    val row = store.getTask(taskId) ?: return@inTransaction PauseTransactionOutcome()
    val fromState = row.state
    when (fromState) {
        TaskState.retrying -> PauseTransactionOutcome(
            handled = true,
            result = false,
            fromState = fromState
        )
        TaskState.dependent, TaskState.scheduled, TaskState.queued -> {
            val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
            if (task == null) {
                store.deleteTask(taskId)
                return@inTransaction PauseTransactionOutcome(
                    handled = true,
                    result = false,
                    fromState = fromState
                )
            }
            if (!isPausableDownloadTask(task)) {
                return@inTransaction PauseTransactionOutcome(
                    handled = true,
                    result = false,
                    fromState = fromState
                )
            }
            val resumeJson = row.resumeDataJson
                ?: bdJson.encodeToString(ResumeData(task, "", 0L, null))
            val newRow = row.copy(
                state = TaskState.paused,
                generation = row.generation + 1L,
                resumeDataJson = resumeJson,
                canResume = true,
                nextRunAtMs = null,
                depRequiresStatus = null,
                depMatchedAny = false,
                platformRef = null,
                updatedAtMs = now
            )
            store.upsertTask(newRow)
            store.removeAllDependenciesForTask(taskId)
            PauseTransactionOutcome(
                handled = true,
                result = true,
                fromState = fromState,
                pausedTransitionRow = newRow,
                pausedTransitionTask = task
            )
        }
        TaskState.running -> {
            val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
            if (task == null || !isPausableDownloadTask(task)) {
                PauseTransactionOutcome(
                    handled = true,
                    result = false,
                    fromState = fromState
                )
            } else {
                ActiveTransferRegistry.markPendingPause(taskId, row.generation)
                PauseTransactionOutcome(
                    handled = true,
                    result = true,
                    isRunningPause = true,
                    fromState = fromState
                )
            }
        }
        TaskState.paused, TaskState.failedResumable -> PauseTransactionOutcome(
            handled = false,
            result = false,
            fromState = fromState
        )
    }
}

/**
 * Pauses a single task following exact state precedence across LogicalTask, dependent,
 * scheduled, retrying (rejected), queued, and running.
 */
internal suspend fun TaskCoordinator.pause(context: Context, taskId: String): Boolean {
    val appContext = context.applicationContext
    if (LogicalTaskManager.hasTask(appContext, taskId)) {
        return LogicalTaskManager.pause(appContext, taskId)
    }
    val store = TaskStoreProvider.getInstance(appContext)

    val outcome = coordinatorMutex.withLock {
        pauseInStore(store, taskId, clock())
    }
    val handled = outcome.handled
    val result = outcome.result
    val pausedTransitionRow = outcome.pausedTransitionRow
    val pausedTransitionTask = outcome.pausedTransitionTask
    val fromState = outcome.fromState
    val isRunningPause = outcome.isRunningPause

    if (isRunningPause) {
        return true
    }

    val task = pausedTransitionTask
    val row = pausedTransitionRow
    if (result && task != null && row != null) {
        if (fromState == TaskState.scheduled) {
            TransferDispatcher.cancelDelayedWakeWork(appContext, taskId)
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        emitProgressUpdate(task, -5.0, prefs, context = appContext)
        val pauseUpdate = buildStatusUpdate(task = task, status = TaskStatus.paused)
        postStatusUpdate(store, task, pauseUpdate, persistIfFinal = false)
        BDPlugin.clearTaskCanResume(taskId, completeWaitersWith = true)
        if (fromState == TaskState.queued) {
            val notifJson = row.notificationConfigJson ?: BDPlugin.notificationConfigJsonStrings[taskId]
            if (notifJson != null) {
                NotificationService.updateNotificationForTask(
                    context = appContext,
                    task = task,
                    notificationConfigJson = notifJson,
                    taskStatus = TaskStatus.paused
                )
            }
        }
        return true
    }

    if (!handled && ActiveTransferRegistry.isActive(taskId)) {
        return ActiveTransferRegistry.requestPause(taskId)
    }
    return result
}

/**
 * Resumes a paused or failed-resumable task by [task].
 */
internal suspend fun TaskCoordinator.resume(
    context: Context,
    task: Task,
    notificationConfigJsonString: String? = null,
    plugin: BDPlugin? = null
): Boolean {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    ActiveTransferRegistry.clearPendingPause(task.taskId)
    if (task.isLogicalTask() || LogicalTaskManager.hasTask(appContext, task.taskId)) {
        return LogicalTaskManager.resume(
            appContext,
            task,
            notificationConfigJsonString,
            plugin = plugin
        )
    }
    val currentRow = store.getTask(task.taskId)
    if (currentRow != null && currentRow.state in TaskStoreConstants.activeStates) {
        return false
    }
    val storedResumeData = getResumeData(appContext, task.taskId) ?: return false
    val updatedResumeData = storedResumeData.copy(task = task)
    return submit(
        context = appContext,
        task = task,
        notificationConfigJsonString = notificationConfigJsonString,
        resumeData = updatedResumeData,
        isResume = true,
        plugin = plugin
    )
}

/**
 * Cancels and removes all tasks belonging to [group], returning the count of top-level
 * active/paused/logical tasks canceled.
 */
internal suspend fun TaskCoordinator.reset(context: Context, group: String): Int {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    var counter = LogicalTaskManager.reset(appContext, group)

    val deletedRows: List<StoredTaskRow>
    val deletedChildRows = ArrayList<StoredTaskRow>()
    var depPlan = DependencyCompletionPlan()

    coordinatorMutex.withLock {
        deletedRows = store.inTransaction {
            val now = clock()
            val removed = store.deleteTasksByGroup(group, includeChildren = true)
            val toCancel = ArrayList<StoredTaskRow>()
            val toLaunch = ArrayList<StoredTaskRow>()
            val toPurge = ArrayList<StoredTaskRow>()
            for (row in removed) {
                if (row.parentTaskId == null && row.taskType == "ParallelDownloadTask") {
                    val children = store.queryTasks(parentTaskId = row.taskId, includeChildren = true)
                    if (children.isNotEmpty()) {
                        deletedChildRows.addAll(store.deleteTasksByIds(children.map { it.taskId }))
                    }
                }
                if (row.parentTaskId == null && row.state != TaskState.failedResumable) {
                    val plan = DependencyEvaluator.processCompletionInStore(
                        taskStore = store,
                        finishedTaskId = row.taskId,
                        status = TaskStatus.canceled,
                        nowMs = now,
                        recordRecentCompletion = true
                    )
                    toCancel.addAll(plan.toCancel)
                    toLaunch.addAll(plan.toLaunch)
                    toPurge.addAll(plan.toPurge)
                }
            }
            depPlan = DependencyCompletionPlan(toCancel, toLaunch, toPurge)
            removed
        }
    }

    val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
    for (childRow in deletedChildRows) {
        if (childRow.state == TaskState.running) {
            ActiveTransferRegistry.cancelActiveHooks(childRow.taskId)
            TransferDispatcher.cancelUidtJob(appContext, childRow.taskId, childRow.platformRef)
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${childRow.taskId}")
        } else if (childRow.state == TaskState.scheduled || childRow.state == TaskState.retrying) {
            TransferDispatcher.cancelDelayedWakeWork(appContext, childRow.taskId)
        }
        val childTask = runCatching { bdJson.decodeFromString<Task>(childRow.taskJson) }.getOrNull()
        if (childTask != null) {
            decodeResumeData(childRow.resumeDataJson)?.let {
                deleteTempFilesForResumeData(appContext, childTask, it)
            }
            if (childTask.group == TaskRunner.chunkGroup) {
                runCatching { File(childTask.filePath(appContext)).delete() }
            }
            QueueService.cleanupTaskId(childTask.taskId)
        }
    }
    for (row in deletedRows) {
        val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
        if (row.taskType == "ParallelDownloadTask") {
            BDPlugin.parallelDownloadTaskWorkers[row.taskId]?.cancelAllChunkTasks()
        }
        if (row.state == TaskState.running) {
            ActiveTransferRegistry.cancelActiveHooks(row.taskId)
            TransferDispatcher.cancelUidtJob(appContext, row.taskId, row.platformRef)
        } else if (row.state == TaskState.scheduled || row.state == TaskState.retrying) {
            TransferDispatcher.cancelDelayedWakeWork(appContext, row.taskId)
        }
        if (task != null) {
            decodeResumeData(row.resumeDataJson)?.let {
                deleteTempFilesForResumeData(appContext, task, it)
            }
            if (row.parentTaskId == null && row.state != TaskState.failedResumable) {
                counter++
                val cancelUpdate = buildStatusUpdate(task = task, status = TaskStatus.canceled)
                emitProgressUpdate(task, -2.0, prefs, context = appContext)
                postStatusUpdate(store, task, cancelUpdate, persistIfFinal = true)
                BDPlugin.setTaskCanResume(task.taskId, false)
                updateNotificationOnExternalCancel(
                    context = appContext,
                    task = task,
                    notificationConfigJsonString = row.notificationConfigJson
                        ?: BDPlugin.notificationConfigJsonStrings[task.taskId],
                    wasRunning = row.state == TaskState.running
                )
                QueueService.cleanupTaskId(task.taskId)
                if (task.options?.hasOnFinishCallback() == true) {
                    Callbacks.invokeOnTaskFinishedCallback(appContext, cancelUpdate)
                }
            } else {
                if (task.group == TaskRunner.chunkGroup) {
                    runCatching { File(task.filePath(appContext)).delete() }
                }
                QueueService.cleanupTaskId(task.taskId)
            }
        }
    }

    // Cancel any remaining OS WorkManager/UIDT works in this group (e.g. logical children or legacy jobs)
    val workManager = WorkManager.getInstance(appContext)
    val groupWorkInfos = withContext(Dispatchers.IO) {
        runCatching { workManager.getWorkInfosByTag("group=$group").get() }.getOrDefault(emptyList())
    }
    val deletedIds = deletedRows.mapTo(HashSet()) { it.taskId }
    for (workInfo in groupWorkInfos) {
        if (workInfo.state.isFinished) continue
        val taskIdTag = workInfo.tags.firstOrNull { it.startsWith("taskId=") }?.removePrefix("taskId=")
        withContext(Dispatchers.IO) {
            runCatching { workManager.cancelWorkById(workInfo.id).result.get() }
        }
        if (taskIdTag != null && taskIdTag !in deletedIds) {
            // Only count legacy top-level OS tasks that weren't already accounted for
            val legacyTask = workInfo.tags.firstOrNull { it.startsWith("taskId=") }
            if (legacyTask != null && deletedRows.none { it.taskId == taskIdTag }) {
                // Logical children are not counted (they remain in ActiveTransferRegistry / LogicalTaskManager)
            }
        }
    }
    if (Build.VERSION.SDK_INT >= 34) {
        val jobScheduler =
            appContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        for (jobInfo in jobScheduler.allPendingJobs) {
            val jobTaskId = jobInfo.extras.getString(TransferWorker.keyTaskId)
            val jobGroupMatches = if (jobTaskId != null) {
                jobTaskId in deletedIds
            } else {
                val raw = jobInfo.extras.getString(TransferWorker.keyTask)
                val t = raw?.let { runCatching { bdJson.decodeFromString<Task>(it) }.getOrNull() }
                t?.group == group
            }
            if (jobGroupMatches) {
                runCatching { jobScheduler.cancel(jobInfo.id) }
            }
        }
    }
    TransferDispatcher.cancelWorkManagerByTag(appContext, "wakeGroup=$group")
    processDependencyPlan(appContext, depPlan)
    advanceQueue(appContext)
    if (counter > 0) {
        QueueService.flushBackgroundPosts()
    }
    return counter
}

internal suspend fun TaskCoordinator.allTasks(
    context: Context,
    group: String?,
    includeWaitingToRetry: Boolean = true
): List<Task> {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val expired: List<StoredTaskRow>
    coordinatorMutex.withLock {
        expired = store.inTransaction {
            DependencyEvaluator.maybePurgeExpiredLocked(store, clock())
        }
    }
    if (expired.isNotEmpty()) {
        emitCanceledForRows(appContext, expired)
    }
    val states = if (includeWaitingToRetry) {
        TaskStoreConstants.activeStates
    } else {
        TaskStoreConstants.activeStatesWithoutRetry
    }
    val rows = store.queryTasks(group = group, states = states, includeChildren = false)
    return rows.mapNotNull { row ->
        runCatching { bdJson.decodeFromString<Task>(row.taskJson) }
            .getOrNull()
            ?.takeIf { it.compositeParentId() == null }
    }
}

internal fun TaskCoordinator.pausedTasks(context: Context, group: String?): List<Task> {
    val store = TaskStoreProvider.getInstance(context.applicationContext)
    return store.queryTasks(
        group = group,
        states = setOf(TaskState.paused),
        includeChildren = false
    ).mapNotNull { row ->
        runCatching { bdJson.decodeFromString<Task>(row.taskJson) }
            .getOrNull()
            ?.takeIf { it.compositeParentId() == null }
    }
}

internal suspend fun TaskCoordinator.taskForId(context: Context, taskId: String): Task? {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val expired: List<StoredTaskRow>
    coordinatorMutex.withLock {
        expired = store.inTransaction {
            DependencyEvaluator.maybePurgeExpiredLocked(store, clock())
        }
    }
    if (expired.isNotEmpty()) {
        emitCanceledForRows(appContext, expired)
    }
    val row = store.getTask(taskId) ?: return null
    if (row.parentTaskId != null || row.state !in TaskStoreConstants.taskForIdStates) {
        return null
    }
    return runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
        ?.takeIf { it.compositeParentId() == null }
}

internal suspend fun TaskCoordinator.isTaskActive(context: Context, taskId: String): Boolean {
    val appContext = context.applicationContext
    if (ActiveTransferRegistry.isActive(taskId)) {
        return true
    }
    val row = TaskStoreProvider.getInstance(appContext).getTask(taskId)
    if (row != null && row.state in TaskStoreConstants.activeStates) {
        return true
    }
    if (Build.VERSION.SDK_INT >= 34) {
        val jobScheduler =
            appContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
        if (row?.platformRef != null) {
            TransferDispatcher.parseUidtJobId(row.platformRef)?.let { id ->
                if (jobScheduler?.getPendingJob(id) != null) return true
            }
        }
        jobScheduler?.getPendingJob(taskId.hashCode())?.let { jobInfo ->
            val raw = jobInfo.extras.getString(TransferWorker.keyTask)
            val t = raw?.let { runCatching { bdJson.decodeFromString<Task>(it) }.getOrNull() }
            if (t?.taskId == taskId) return true
        }
    }
    val workInfos = withContext(Dispatchers.IO) {
        runCatching { WorkManager.getInstance(appContext).getWorkInfosByTag("taskId=$taskId").get() }
            .getOrDefault(emptyList())
    }
    return workInfos.any { !it.state.isFinished }
}

internal fun TaskCoordinator.hasResumeData(context: Context, taskId: String): Boolean {
    val row = TaskStoreProvider.getInstance(context.applicationContext).getTask(taskId) ?: return false
    return row.resumeDataJson != null
}

internal fun TaskCoordinator.getResumeData(context: Context, taskId: String): ResumeData? {
    val row = TaskStoreProvider.getInstance(context.applicationContext).getTask(taskId) ?: return null
    return decodeResumeData(row.resumeDataJson)
}

internal suspend fun TaskCoordinator.putResumeData(
    context: Context,
    resumeData: ResumeData,
    expectedGeneration: Long? = null
) {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    val encoded = bdJson.encodeToString(resumeData)
    coordinatorMutex.withLock {
        store.inTransaction {
            val now = clock()
            val existing = store.getTask(resumeData.task.taskId)
            if (existing != null) {
                if (expectedGeneration != null && expectedGeneration != 0L && existing.generation != expectedGeneration) {
                    return@inTransaction
                }
                store.upsertTask(
                    existing.copy(
                        resumeDataJson = encoded,
                        canResume = true,
                        updatedAtMs = now
                    )
                )
            } else {
                store.upsertTask(
                    StoredTaskRow(
                        taskId = resumeData.task.taskId,
                        group = resumeData.task.group,
                        host = resumeData.task.host(),
                        taskType = resumeData.task.taskType,
                        parentTaskId = resumeData.task.compositeParentId(),
                        priority = resumeData.task.priority,
                        creationTime = resumeData.task.creationTime,
                        state = TaskState.failedResumable,
                        generation = 1L,
                        taskJson = bdJson.encodeToString(resumeData.task),
                        resumeDataJson = encoded,
                        canResume = true,
                        createdAtMs = now,
                        updatedAtMs = now
                    )
                )
            }
        }
    }
}

internal suspend fun TaskCoordinator.deleteResumeData(context: Context, taskId: String): Boolean {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    return coordinatorMutex.withLock {
        store.inTransaction {
            val existing = store.getTask(taskId) ?: return@inTransaction false
            val had = existing.resumeDataJson != null
            if (existing.state == TaskState.failedResumable) {
                store.deleteTask(taskId)
            } else if (had) {
                store.upsertTask(
                    existing.copy(
                        resumeDataJson = null,
                        canResume = false,
                        updatedAtMs = clock()
                    )
                )
            }
            had
        }
    }
}

internal suspend fun TaskCoordinator.clearAllResumeData(context: Context): Int {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    return coordinatorMutex.withLock {
        store.clearAllResumeData()
    }
}

internal suspend fun TaskCoordinator.deletePausedAndResumeData(context: Context, taskId: String) {
    val appContext = context.applicationContext
    val store = TaskStoreProvider.getInstance(appContext)
    coordinatorMutex.withLock {
        store.inTransaction {
            val existing = store.getTask(taskId) ?: return@inTransaction
            if (existing.state == TaskState.paused || existing.state == TaskState.failedResumable) {
                store.deleteTask(taskId)
            } else if (existing.resumeDataJson != null) {
                store.upsertTask(
                    existing.copy(resumeDataJson = null, canResume = false, updatedAtMs = clock())
                )
            }
        }
    }
}

internal fun TaskCoordinator.markForReEnqueue(tasks: Collection<Task>) {
    tasksToReEnqueue.addAll(tasks)
}

internal fun TaskCoordinator.isPendingReEnqueue(task: Task): Boolean = tasksToReEnqueue.contains(task)

internal fun TaskCoordinator.removeFromReEnqueue(task: Task): Boolean = tasksToReEnqueue.remove(task)

internal fun TaskCoordinator.hasPendingReEnqueues(): Boolean = tasksToReEnqueue.isNotEmpty()

internal fun TaskCoordinator.clearReEnqueues(): List<String> = synchronized(tasksToReEnqueue) {
    tasksToReEnqueue.map { it.taskId }.also { tasksToReEnqueue.clear() }
}

internal fun TaskCoordinator.decodeResumeData(raw: String?): ResumeData? {
    if (raw == null) return null
    return runCatching { bdJson.decodeFromString<ResumeData>(raw) }.getOrNull()
}

/**
 * Deletes local temp files referenced by [resumeData], including chunk temp files when [task]
 * is a `ParallelDownloadTask`, restricting deletion to approved app-owned storage locations.
 */
internal fun TaskCoordinator.deleteTempFilesForResumeData(
    context: Context,
    task: Task,
    resumeData: ResumeData?,
    store: TaskStore? = null
) {
    if (resumeData == null) return
    if (task.taskType == "ParallelDownloadTask") {
        val resolvedStore = store ?: runCatching {
            TaskStoreProvider.getInstance(context.applicationContext ?: context)
        }.getOrNull()
        val childRows = resolvedStore?.queryTasks(includeChildren = true, parentTaskId = task.taskId)
            ?: emptyList()
        if (childRows.isNotEmpty() && resolvedStore != null) {
            resolvedStore.deleteTasksByIds(childRows.map { it.taskId })
            for (childRow in childRows) {
                val childResume = decodeResumeData(childRow.resumeDataJson)
                if (childResume != null &&
                    childResume.data.isNotEmpty() &&
                    isAllowedTempFilePath(context, childResume.data)
                ) {
                    runCatching {
                        val file = File(childResume.data)
                        if (file.exists()) file.delete()
                    }
                }
            }
        }
        val chunks = runCatching { bdJson.decodeFromString<List<Chunk>>(resumeData.data) }
            .getOrNull()
        if (chunks != null) {
            for (chunk in chunks) {
                runCatching {
                    val chunkPath = chunk.task.filePath(context)
                    if (isAllowedTempFilePath(context, chunkPath)) {
                        val file = File(chunkPath)
                        if (file.exists()) file.delete()
                    }
                }
            }
        }
    } else if (resumeData.data.isNotEmpty() && isAllowedTempFilePath(context, resumeData.data)) {
        runCatching {
            val file = File(resumeData.data)
            if (file.exists()) file.delete()
        }
    }
}

internal fun isAllowedTempFilePath(
    context: Context,
    path: String
): Boolean {
    val appContext = context.applicationContext ?: context
    val allowedRoots = ArrayList<File>()
    appContext.cacheDir?.let { allowedRoots.add(it) }
    appContext.filesDir?.let { allowedRoots.add(it) }
    appContext.externalCacheDir?.let { allowedRoots.add(it) }
    appContext.getExternalFilesDir(null)?.let { allowedRoots.add(it) }
    runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            appContext.dataDir?.let { allowedRoots.add(File(it, "app_flutter")) }
        }
    }
    runCatching {
        PreferenceManager.getDefaultSharedPreferences(appContext)
            .getString(BDPlugin.keyConfigTempFilePath, null)
            ?.takeIf { it.isNotBlank() }
            ?.let { allowedRoots.add(File(it)) }
    }
    return isPathContainedInRoots(path, allowedRoots)
}

internal fun isPathContainedInRoots(
    path: String,
    allowedRoots: List<File>
): Boolean {
    if (path.isBlank() || path.indexOf('\u0000') >= 0) return false
    val candidate = runCatching { File(path).canonicalFile }.getOrNull() ?: return false
    val candidatePath = candidate.path
    val segments = candidatePath.split(File.separatorChar).filter { it.isNotEmpty() }
    if (segments.any {
            it == "databases" ||
                it == "shared_prefs" ||
                it == "no_backup" ||
                it.startsWith("backgroundDownloader")
        }
    ) {
        return false
    }
    for (root in allowedRoots) {
        val canonicalRoot = runCatching { root.canonicalFile }.getOrNull() ?: continue
        val rootPath = canonicalRoot.path
        if (candidatePath.startsWith("$rootPath${File.separator}")) {
            return true
        }
    }
    return false
}
