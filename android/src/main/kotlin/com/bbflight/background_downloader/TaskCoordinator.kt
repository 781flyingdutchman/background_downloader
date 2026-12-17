package com.bbflight.background_downloader

import android.app.job.JobScheduler
import android.content.Context
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.WorkInfo
import androidx.work.WorkManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import java.net.MalformedURLException
import java.net.URLDecoder
import java.util.Collections

/**
 * Unified native coordinator owning all Android task state transitions, HoldingQueue slot scheduling,
 * retry scheduling, scheduled start times, task dependencies, resume data, and cancellation.
 *
 * Uses Plan-Commit-Execute: [coordinatorMutex] protects fast SQLite transactions and in-memory
 * config, and is ALWAYS released before dispatching OS work, callbacks, or events.
 */
internal object TaskCoordinator {
    private const val HOLDING_QUEUE_WATCHDOG_MS = 10_000L
    private const val STALE_RUNNING_GRACE_MS = 5_000L
    private const val INFINITE_LIMIT = 1 shl 20

    internal val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    internal val coordinatorMutex = Mutex()

    @Volatile
    internal var clock: () -> Long = System::currentTimeMillis

    @Volatile
    internal var isAdvancing = false

    @Volatile
    internal var needsReAdvance = false

    internal var watchdogJob: Job? = null

    internal data class HoldingQueueConfig(
        val active: Boolean,
        val maxConcurrent: Int,
        val maxConcurrentByHost: Int,
        val maxConcurrentByGroup: Int
    )

    @Volatile
    internal var cachedHqConfig: HoldingQueueConfig? = null

    internal val tasksToReEnqueue = Collections.synchronizedSet(HashSet<Task>())

    fun computeScheduledDelayMillis(
        task: Task,
        nowMs: Long = clock()
    ): Long? {
        val earliest = task.options?.earliestStartTime ?: return null
        if (task.taskType == "ParallelDownloadTask") {
            if (earliest > nowMs) {
                Log.w(
                    BDPlugin.TAG,
                    "earliestStartTime is not supported for ParallelDownloadTask ${task.taskId}; ignoring"
                )
            }
            return null
        }
        val delay = earliest - nowMs
        return if (delay > 0L) delay else null
    }

    internal fun loadHoldingQueueConfig(context: Context): HoldingQueueConfig {
        cachedHqConfig?.let { return it }
        val prefs = PreferenceManager.getDefaultSharedPreferences(context.applicationContext)
        val loaded = HoldingQueueConfig(
            active = prefs.getBoolean(BDPlugin.keyConfigHoldingQueueActive, false),
            maxConcurrent = prefs.getInt(BDPlugin.keyConfigHoldingQueueMaxConcurrent, INFINITE_LIMIT),
            maxConcurrentByHost = prefs.getInt(
                BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost,
                INFINITE_LIMIT
            ),
            maxConcurrentByGroup = prefs.getInt(
                BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup,
                INFINITE_LIMIT
            )
        )
        cachedHqConfig = loaded
        return loaded
    }

    fun isHoldingQueueActive(context: Context): Boolean = loadHoldingQueueConfig(context).active

    suspend fun configureHoldingQueue(
        context: Context,
        active: Boolean,
        maxConcurrent: Int = INFINITE_LIMIT,
        maxConcurrentByHost: Int = INFINITE_LIMIT,
        maxConcurrentByGroup: Int = INFINITE_LIMIT
    ) {
        val appContext = context.applicationContext
        val store = TaskStoreProvider.getInstance(appContext)
        val drainedRows: List<Pair<StoredTaskRow, Task>>
        coordinatorMutex.withLock {
            val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
            if (active) {
                prefs.edit().apply {
                    putBoolean(BDPlugin.keyConfigHoldingQueueActive, true)
                    putInt(BDPlugin.keyConfigHoldingQueueMaxConcurrent, maxConcurrent)
                    putInt(BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost, maxConcurrentByHost)
                    putInt(BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup, maxConcurrentByGroup)
                    apply()
                }
                cachedHqConfig = HoldingQueueConfig(
                    active = true,
                    maxConcurrent = maxConcurrent,
                    maxConcurrentByHost = maxConcurrentByHost,
                    maxConcurrentByGroup = maxConcurrentByGroup
                )
                drainedRows = emptyList()
            } else {
                prefs.edit().apply {
                    putBoolean(BDPlugin.keyConfigHoldingQueueActive, false)
                    remove(BDPlugin.keyConfigHoldingQueueMaxConcurrent)
                    remove(BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
                    remove(BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
                    apply()
                }
                cachedHqConfig = HoldingQueueConfig(
                    active = false,
                    maxConcurrent = INFINITE_LIMIT,
                    maxConcurrentByHost = INFINITE_LIMIT,
                    maxConcurrentByGroup = INFINITE_LIMIT
                )
                watchdogJob?.cancel()
                watchdogJob = null
                drainedRows = store.inTransaction {
                    val now = clock()
                    val queued = store.queryTasks(states = setOf(TaskState.queued), includeChildren = true)
                    val promoted = ArrayList<Pair<StoredTaskRow, Task>>(queued.size)
                    for (row in queued) {
                        val decoded = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
                        if (decoded == null) {
                            store.deleteTask(row.taskId)
                            continue
                        }
                        val nextGen = row.generation + 1L
                        val uidtJobId = if (TransferDispatcher.shouldUseUidtJobScheduler(
                                appContext,
                                decoded.priority,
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
                            platformRef = uidtJobId?.let { "uidt:$it" },
                            updatedAtMs = now
                        )
                        store.upsertTask(runningRow)
                        promoted.add(runningRow to decoded)
                    }
                    promoted
                }
            }
        }
        if (active) {
            coordinatorMutex.withLock { ensureWatchdogLocked(appContext, store) }
            advanceQueue(appContext)
        } else {
            for ((row, task) in drainedRows) {
                dispatchPromotedRow(
                    context = appContext,
                    store = store,
                    row = row,
                    task = task,
                    skipEnqueuedStatusUpdate = true
                )
            }
        }
    }

    internal fun ensureWatchdogLocked(context: Context, store: TaskStore) {
        if (store.countTasks(TaskState.queued) == 0) {
            watchdogJob?.cancel()
            watchdogJob = null
            return
        }
        if (watchdogJob?.isActive == true) return
        val appContext = context.applicationContext
        watchdogJob = scope.launch {
            while (true) {
                delay(HOLDING_QUEUE_WATCHDOG_MS)
                val queuedCount = store.countTasks(TaskState.queued)
                if (queuedCount == 0 || !loadHoldingQueueConfig(appContext).active) {
                    coordinatorMutex.withLock { watchdogJob = null }
                    break
                }
                reconcileRunningWithOs(appContext, startup = false)
                advanceQueue(appContext)
            }
        }
    }

    /**
     * Reconciles `running` rows in [TaskStore] against live [ActiveTransferRegistry] and OS schedulers.
     * When [startup] is true (cold attach with empty [ActiveTransferRegistry]), orphaned `running`
     * rows with no pending OS work are cleaned up (matching legacy `clearTasks()` behavior while
     * preserving `failedResumable` resume data if present).
     */
    suspend fun reconcileRunningWithOs(context: Context, startup: Boolean = false) {
        val appContext = context.applicationContext
        val store = TaskStoreProvider.getInstance(appContext)
        val workManager = WorkManager.getInstance(appContext)
        val unfinishedWmTaskIds = withContext(Dispatchers.IO) {
            runCatching {
                workManager.getWorkInfosByTag(BDPlugin.TAG).get()
                    .asSequence()
                    .filter { !it.state.isFinished }
                    .mapNotNull { info ->
                        info.tags.firstOrNull { it.startsWith("taskId=") }?.removePrefix("taskId=")
                    }
                    .toSet()
            }.getOrDefault(emptySet())
        }
        val pendingUidtTaskIds = HashSet<String>()
        val pendingUidtJobIds = HashSet<Int>()
        if (Build.VERSION.SDK_INT >= 34) {
            val jobScheduler =
                appContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            for (jobInfo in jobScheduler.allPendingJobs) {
                pendingUidtJobIds.add(jobInfo.id)
                jobInfo.extras.getString(TransferWorker.keyTaskId)?.let { pendingUidtTaskIds.add(it) }
                jobInfo.extras.getString(TransferWorker.keyTask)?.let { raw ->
                    runCatching { bdJson.decodeFromString<Task>(raw).taskId }.getOrNull()
                        ?.let { pendingUidtTaskIds.add(it) }
                }
            }
        }
        val activeIds = ActiveTransferRegistry.activeTaskIds()
        val now = clock()
        var releasedAny = false
        coordinatorMutex.withLock {
            store.inTransaction {
                val runningRows = store.queryTasks(states = setOf(TaskState.running), includeChildren = true)
                for (row in runningRows) {
                    if (row.taskType == "LogicalTask") continue
                    if (row.taskId in activeIds || ActiveTransferRegistry.isActive(row.taskId)) continue
                    val hasWm = row.taskId in unfinishedWmTaskIds
                    val uidtId = TransferDispatcher.parseUidtJobId(row.platformRef)
                    val hasUidt = (uidtId != null && uidtId in pendingUidtJobIds) ||
                        (row.taskId in pendingUidtTaskIds)
                    if (!hasWm && !hasUidt) {
                        if (startup || (now - row.updatedAtMs) >= STALE_RUNNING_GRACE_MS) {
                            if (row.resumeDataJson != null) {
                                store.upsertTask(
                                    row.copy(
                                        state = TaskState.failedResumable,
                                        generation = row.generation + 1L,
                                        canResume = true,
                                        platformRef = null,
                                        updatedAtMs = now
                                    )
                                )
                            } else {
                                store.deleteTask(row.taskId)
                            }
                            releasedAny = true
                        }
                    }
                }
            }
        }
        if (releasedAny && isHoldingQueueActive(appContext)) {
            advanceQueue(appContext)
        }
    }

    /**
     * Unified entry point for enqueueing, resuming, re-enqueueing (Wi-Fi / timeout), and submitting
     * parallel chunks or logical child tasks.
     */
    suspend fun submit(
        context: Context,
        task: Task,
        notificationConfigJsonString: String? = null,
        resumeData: ResumeData? = null,
        isResume: Boolean = false,
        bypassHoldingQueue: Boolean = false,
        bypassGates: Boolean = false,
        skipEnqueuedStatusUpdate: Boolean = false,
        preserveRetryState: Boolean = false,
        initialDelayMillis: Long = 0L,
        plugin: BDPlugin? = null
    ): Boolean {
        val appContext = context.applicationContext
        val isLogical = task.isLogicalTask()
        val isChunk = task.group == TaskRunner.chunkGroup
        val isChild = task.logicalParentId() != null
        val effectiveParentId = task.compositeParentId()

        QueueService.markTaskActive(task.taskId)
        BDPlugin.backgroundChannel(plugin)?.let {
            BDPlugin.bgChannelByTaskId[task.taskId] = it
        }
        val effectiveNotificationConfigJson =
            notificationConfigJsonString ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
        if (effectiveNotificationConfigJson != null) {
            BDPlugin.notificationConfigJsonStrings[task.taskId] = effectiveNotificationConfigJson
        }
        if (isChild && notificationConfigJsonString != null) {
            BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
        }

        // Non-logical tasks must validate URLs first (before touching dependencies or queues)
        if (!isLogical) {
            try {
                if (!isValidHttpUrl(task.url) || !task.urls.all { isValidHttpUrl(it) }) {
                    Log.i(BDPlugin.TAG, "Invalid or unsupported URL scheme for taskId ${task.taskId}")
                    return false
                }
                URLDecoder.decode(task.url, "UTF-8")
                for (chunkUrl in task.urls) {
                    URLDecoder.decode(chunkUrl, "UTF-8")
                }
            } catch (_: MalformedURLException) {
                Log.i(BDPlugin.TAG, "MalformedURLException for taskId ${task.taskId}")
                return false
            } catch (_: IllegalArgumentException) {
                Log.i(BDPlugin.TAG, "Could not url-decode url for taskId ${task.taskId}")
                return false
            }
        }

        val store = TaskStoreProvider.getInstance(appContext)
        ActiveTransferRegistry.clearPendingPause(task.taskId)
        TransferDispatcher.cancelDelayedWakeWork(appContext, task.taskId)

        val hqConfig = loadHoldingQueueConfig(appContext)
        val useHoldingQueue = hqConfig.active && !bypassHoldingQueue && !(isLogical && !isChild)

        var delegateLogical = false
        var scheduledDelayMs: Long? = null
        var scheduledRow: StoredTaskRow? = null
        var queuedReplaced = false
        var directRow: StoredTaskRow? = null
        var previousRowForRollback: StoredTaskRow? = null
        var expiredToEmit: List<StoredTaskRow> = emptyList()
        var emitEnqueuedForDependentOrScheduled = false

        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        BDPlugin.requireWifi = RequireWiFi.entries[prefs.getInt(BDPlugin.keyRequireWiFi, 0)]

        val decisionSucceeded = coordinatorMutex.withLock {
            store.inTransaction {
                val now = clock()
                expiredToEmit = DependencyEvaluator.maybePurgeExpiredLocked(store, now)
                val existing = store.getTask(task.taskId)
                val nextGen = (existing?.generation ?: 0L) + 1L
                val carryRetryHighWater = if (preserveRetryState && existing != null) existing.retryHighWaterBytes else 0L
                val carryRetryTotalUsed = if (preserveRetryState && existing != null) existing.retryTotalUsed else 0

                if (!isResume && !bypassGates && !isChild && !isChunk) {
                    // Check LogicalTask handler if needed before storing dependent/scheduled
                    when (val depDecision = DependencyEvaluator.evaluateDependencies(
                        store,
                        task,
                        logicalHasTask = { false },
                        nowMs = now
                    )) {
                        EnqueueDependencyDecision.Discard -> return@inTransaction false
                        is EnqueueDependencyDecision.Wait -> {
                            if (isLogical) {
                                val protocol = task.protocol
                                if (protocol.isNullOrEmpty() || !LogicalTaskManager.hasHandler(appContext, protocol)) {
                                    Log.w(
                                        BDPlugin.TAG,
                                        "Cannot enqueue dependent LogicalTask ${task.taskId}: no registered handler for protocol $protocol"
                                    )
                                    return@inTransaction false
                                }
                            }
                            val depRow = StoredTaskRow(
                                taskId = task.taskId,
                                group = task.group,
                                host = task.host(),
                                taskType = task.taskType,
                                parentTaskId = effectiveParentId,
                                priority = task.priority,
                                creationTime = task.creationTime,
                                state = TaskState.dependent,
                                generation = nextGen,
                                taskJson = bdJson.encodeToString(task),
                                notificationConfigJson = effectiveNotificationConfigJson,
                                resumeDataJson = null,
                                canResume = false,
                                retryHighWaterBytes = carryRetryHighWater,
                                retryTotalUsed = carryRetryTotalUsed,
                                depRequiresStatus = task.options?.startAfterRequires,
                                depMatchedAny = depDecision.matchedAny,
                                createdAtMs = now,
                                updatedAtMs = now
                            )
                            store.upsertTask(depRow)
                            store.setDependencies(task.taskId, depDecision.remainingIds)
                            emitEnqueuedForDependentOrScheduled = true
                            return@inTransaction true
                        }
                        EnqueueDependencyDecision.StartImmediately -> {}
                    }

                    val delayMs = computeScheduledDelayMillis(task, now)
                    if (delayMs != null) {
                        if (isLogical) {
                            val protocol = task.protocol
                            if (protocol.isNullOrEmpty() || !LogicalTaskManager.hasHandler(appContext, protocol)) {
                                Log.w(
                                    BDPlugin.TAG,
                                    "Cannot schedule LogicalTask ${task.taskId}: no registered handler for protocol $protocol"
                                )
                                return@inTransaction false
                            }
                        }
                        val row = StoredTaskRow(
                            taskId = task.taskId,
                            group = task.group,
                            host = task.host(),
                            taskType = task.taskType,
                            parentTaskId = effectiveParentId,
                            priority = task.priority,
                            creationTime = task.creationTime,
                            state = TaskState.scheduled,
                            generation = nextGen,
                            taskJson = bdJson.encodeToString(task),
                            notificationConfigJson = effectiveNotificationConfigJson,
                            nextRunAtMs = now + delayMs,
                            retryHighWaterBytes = carryRetryHighWater,
                            retryTotalUsed = carryRetryTotalUsed,
                            createdAtMs = now,
                            updatedAtMs = now
                        )
                        store.upsertTask(row)
                        store.removeAllDependenciesForTask(task.taskId)
                        scheduledDelayMs = delayMs
                        scheduledRow = row
                        emitEnqueuedForDependentOrScheduled = true
                        return@inTransaction true
                    }
                }

                if (!isResume && isLogical) {
                    if (existing != null) {
                        store.deleteTask(task.taskId)
                    }
                    delegateLogical = true
                    return@inTransaction true
                }

                val resumeJson = resumeData?.let { bdJson.encodeToString(it) }
                if (useHoldingQueue) {
                    queuedReplaced = existing?.state == TaskState.queued
                    val row = StoredTaskRow(
                        taskId = task.taskId,
                        group = task.group,
                        host = task.host(),
                        taskType = task.taskType,
                        parentTaskId = effectiveParentId,
                        priority = task.priority,
                        creationTime = task.creationTime,
                        state = TaskState.queued,
                        generation = nextGen,
                        taskJson = bdJson.encodeToString(task),
                        notificationConfigJson = effectiveNotificationConfigJson,
                        resumeDataJson = resumeJson,
                        canResume = false,
                        retryHighWaterBytes = carryRetryHighWater,
                        retryTotalUsed = carryRetryTotalUsed,
                        createdAtMs = now,
                        updatedAtMs = now
                    )
                    store.upsertTask(row)
                    store.removeAllDependenciesForTask(task.taskId)
                    return@inTransaction true
                }

                // Direct OS dispatch
                previousRowForRollback = existing
                val uidtJobId = if (!isLogical && TransferDispatcher.shouldUseUidtJobScheduler(
                        appContext,
                        task.priority,
                        effectiveNotificationConfigJson
                    )
                ) {
                    store.allocateUidtJobId()
                } else {
                    null
                }
                val row = StoredTaskRow(
                    taskId = task.taskId,
                    group = task.group,
                    host = task.host(),
                    taskType = task.taskType,
                    parentTaskId = effectiveParentId,
                    priority = task.priority,
                    creationTime = task.creationTime,
                    state = TaskState.running,
                    generation = nextGen,
                    taskJson = bdJson.encodeToString(task),
                    notificationConfigJson = effectiveNotificationConfigJson,
                    resumeDataJson = resumeJson,
                    canResume = false,
                    retryHighWaterBytes = carryRetryHighWater,
                    retryTotalUsed = carryRetryTotalUsed,
                    platformRef = uidtJobId?.let { "uidt:$it" },
                    createdAtMs = existing?.createdAtMs ?: now,
                    updatedAtMs = now
                )
                store.upsertTask(row)
                store.removeAllDependenciesForTask(task.taskId)
                directRow = row
                true
            }
        }

        if (expiredToEmit.isNotEmpty()) {
            emitCanceledForRows(appContext, expiredToEmit)
        }

        if (!decisionSucceeded) {
            return false
        }

        if (emitEnqueuedForDependentOrScheduled) {
            val sRow = scheduledRow
            val delayMs = scheduledDelayMs
            if (sRow != null && delayMs != null) {
                TransferDispatcher.enqueueDelayedWake(
                    context = appContext,
                    wakeKind = "scheduled",
                    task = task,
                    generation = sRow.generation,
                    delayMillis = delayMs,
                    requireWifiForLogicalTask = BDPlugin.taskRequiresWifi(task)
                )
            }
            if (!skipEnqueuedStatusUpdate) {
                emitStatusOnly(
                    task = task,
                    status = TaskStatus.enqueued,
                    prefs = prefs,
                    context = appContext
                )
                NotificationService.registerEnqueue(
                    EnqueueItem(appContext, task, effectiveNotificationConfigJson),
                    success = true
                )
            }
            return true
        }

        if (delegateLogical) {
            return LogicalTaskManager.enqueue(
                appContext,
                task,
                effectiveNotificationConfigJson,
                plugin = plugin,
                skipEnqueuedStatusUpdate = skipEnqueuedStatusUpdate
            )
        }

        if (useHoldingQueue) {
            BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = false)
            if (!queuedReplaced && !skipEnqueuedStatusUpdate) {
                emitStatusOnly(
                    task = task,
                    status = TaskStatus.enqueued,
                    prefs = prefs,
                    context = appContext
                )
                NotificationService.registerEnqueue(
                    EnqueueItem(appContext, task, effectiveNotificationConfigJson),
                    success = true
                )
            }
            coordinatorMutex.withLock { ensureWatchdogLocked(appContext, store) }
            advanceQueue(appContext)
            return true
        }

        val runRow = directRow ?: return false
        BDPlugin.clearTaskCanResume(task.taskId, completeWaitersWith = false)
        val uidtJobId = TransferDispatcher.parseUidtJobId(runRow.platformRef)
        val dispatched = TransferDispatcher.dispatchTransfer(
            context = appContext,
            task = task,
            generation = runRow.generation,
            notificationConfigJsonString = effectiveNotificationConfigJson,
            uidtJobId = uidtJobId,
            initialDelayMillis = initialDelayMillis
        )
        if (!dispatched) {
            coordinatorMutex.withLock {
                store.inTransaction {
                    val current = store.getTask(task.taskId)
                    if (current != null && current.generation == runRow.generation) {
                        val prev = previousRowForRollback
                        if (prev != null && (prev.state == TaskState.paused || prev.state == TaskState.failedResumable)) {
                            store.upsertTask(prev)
                        } else {
                            store.deleteTask(task.taskId)
                        }
                    }
                }
            }
            return false
        }
        // Check if canceled/replaced while dispatch was running
        val stillValid = store.getTask(task.taskId)?.let {
            it.state == TaskState.running && it.generation == runRow.generation
        } == true
        if (!stillValid) {
            TransferDispatcher.cancelUidtJob(appContext, task.taskId, runRow.platformRef)
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
            return true
        }
        if (!skipEnqueuedStatusUpdate) {
            emitStatusOnly(
                task = task,
                status = TaskStatus.enqueued,
                prefs = prefs,
                context = appContext
            )
        }
        NotificationService.registerEnqueue(
            EnqueueItem(appContext, task, effectiveNotificationConfigJson),
            success = true
        )
        return true
    }

    /**
     * Advances held tasks from `queued` -> `running` within HoldingQueue concurrency limits.
     */
    suspend fun advanceQueue(context: Context) {
        val appContext = context.applicationContext
        val store = TaskStoreProvider.getInstance(appContext)
        coordinatorMutex.withLock {
            if (isAdvancing) {
                needsReAdvance = true
                return
            }
            isAdvancing = true
        }
        try {
            while (true) {
                var promoted: List<Pair<StoredTaskRow, Task>> = emptyList()
                coordinatorMutex.withLock {
                    needsReAdvance = false
                    val hqConfig = loadHoldingQueueConfig(appContext)
                    if (!hqConfig.active) {
                        return@withLock
                    }
                    promoted = store.inTransaction {
                        val now = clock()
                        val activeSlots = HashMap<String, Pair<String, String>>(
                            ActiveTransferRegistry.activeSlotsSnapshot()
                        )
                        val runningRows = store.queryTasks(
                            states = setOf(TaskState.running),
                            includeChildren = true
                        )
                        for (r in runningRows) {
                            if (r.taskType == "LogicalTask" || r.group == TaskRunner.chunkGroup) continue
                            activeSlots[r.taskId] = r.host to r.group
                        }
                        val queuedMeta = store.queryQueuedMeta()
                        val toDispatch = SlotScheduler.selectToDispatch(
                            queued = queuedMeta,
                            activeSlots = activeSlots,
                            maxConcurrent = hqConfig.maxConcurrent,
                            maxConcurrentByHost = hqConfig.maxConcurrentByHost,
                            maxConcurrentByGroup = hqConfig.maxConcurrentByGroup
                        )
                        val result = ArrayList<Pair<StoredTaskRow, Task>>(toDispatch.size)
                        for (meta in toDispatch) {
                            val row = store.getTask(meta.taskId) ?: continue
                            if (row.state != TaskState.queued) continue
                            val decoded = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }.getOrNull()
                            if (decoded == null) {
                                store.deleteTask(row.taskId)
                                continue
                            }
                            val nextGen = row.generation + 1L
                            val uidtJobId = if (TransferDispatcher.shouldUseUidtJobScheduler(
                                    appContext,
                                    decoded.priority,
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
                                platformRef = uidtJobId?.let { "uidt:$it" },
                                updatedAtMs = now
                            )
                            store.upsertTask(runningRow)
                            result.add(runningRow to decoded)
                        }
                        result
                    }
                    ensureWatchdogLocked(appContext, store)
                }

                for ((row, task) in promoted) {
                    dispatchPromotedRow(
                        context = appContext,
                        store = store,
                        row = row,
                        task = task,
                        skipEnqueuedStatusUpdate = true
                    )
                }

                val shouldContinue = coordinatorMutex.withLock {
                    if (needsReAdvance) {
                        needsReAdvance = false
                        true
                    } else {
                        isAdvancing = false
                        false
                    }
                }
                if (!shouldContinue) break
            }
        } finally {
            withContext(NonCancellable) {
                coordinatorMutex.withLock {
                    isAdvancing = false
                }
            }
        }
    }

    internal suspend fun dispatchPromotedRow(
        context: Context,
        store: TaskStore,
        row: StoredTaskRow,
        task: Task,
        skipEnqueuedStatusUpdate: Boolean
    ) {
        val preCheck = store.getTask(task.taskId)
        if (preCheck == null || preCheck.state != TaskState.running || preCheck.generation != row.generation) {
            return
        }
        val uidtJobId = TransferDispatcher.parseUidtJobId(row.platformRef)
        val ok = TransferDispatcher.dispatchTransfer(
            context = context,
            task = task,
            generation = row.generation,
            notificationConfigJsonString = row.notificationConfigJson,
            uidtJobId = uidtJobId
        )
        val postCheck = store.getTask(task.taskId)
        if (postCheck == null || postCheck.state != TaskState.running || postCheck.generation != row.generation) {
            if (ok) {
                TransferDispatcher.cancelUidtJob(context, task.taskId, row.platformRef)
                TransferDispatcher.cancelWorkManagerByTag(context, "gen=${task.taskId}:${row.generation}")
            }
            return
        }
        if (!ok) {
            handleDispatchFailure(context, store, row, task)
        } else if (!skipEnqueuedStatusUpdate) {
            emitStatusOnly(
                task = task,
                status = TaskStatus.enqueued,
                prefs = PreferenceManager.getDefaultSharedPreferences(context),
                context = context
            )
        }
    }

    internal suspend fun handleDispatchFailure(
        context: Context,
        store: TaskStore,
        expectedRow: StoredTaskRow,
        task: Task
    ) {
        var depPlan = DependencyCompletionPlan()
        var removedRow: StoredTaskRow? = null
        var removedChildren: List<StoredTaskRow> = emptyList()
        coordinatorMutex.withLock {
            store.inTransaction {
                val now = clock()
                val current = store.getTask(task.taskId) ?: return@inTransaction
                if (current.generation != expectedRow.generation) return@inTransaction
                store.deleteTask(task.taskId)
                removedRow = current
                if (task.taskType == "ParallelDownloadTask") {
                    val children = store.queryTasks(includeChildren = true, parentTaskId = task.taskId)
                    if (children.isNotEmpty()) {
                        removedChildren = children
                        store.deleteTasksByIds(children.map { it.taskId })
                    }
                }
                depPlan = DependencyEvaluator.processCompletionInStore(
                    taskStore = store,
                    finishedTaskId = task.taskId,
                    status = TaskStatus.failed,
                    nowMs = now,
                    recordRecentCompletion = task.compositeParentId() == null
                )
            }
        }
        val deleted = removedRow ?: return
        decodeResumeData(deleted.resumeDataJson)?.let {
            deleteTempFilesForResumeData(context, task, it, store)
        }
        for (childRow in removedChildren) {
            val childTask = runCatching { bdJson.decodeFromString<Task>(childRow.taskJson) }.getOrNull() ?: continue
            decodeResumeData(childRow.resumeDataJson)?.let {
                deleteTempFilesForResumeData(context, childTask, it, store)
            }
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(context)
        val failUpdate = TaskStatusUpdate(
            task = task,
            taskStatus = TaskStatus.failed,
            exception = TaskException(
                ExceptionType.general,
                description = "Could not enqueue task after retry/schedule/dependency"
            ),
            responseBody = null,
            responseStatusCode = null,
            responseHeaders = null,
            mimeType = null,
            charSet = null
        )
        emitStatusOnly(
            task = task,
            status = TaskStatus.failed,
            prefs = prefs,
            taskException = failUpdate.exception,
            context = context
        )
        val notifConfig = deleted.notificationConfigJson ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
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
            Callbacks.invokeOnTaskFinishedCallback(context, failUpdate)
        }
        processDependencyPlan(context, depPlan)
        advanceQueue(context)
    }

    internal suspend fun cleanupLeakedRunningRow(
        context: Context,
        taskId: String?,
        expectedGeneration: Long
    ) {
        if (taskId == null || expectedGeneration == 0L) return
        val appContext = context.applicationContext ?: context
        val store = TaskStoreProvider.getInstance(appContext)
        var deleted = false
        coordinatorMutex.withLock {
            store.inTransaction {
                val cur = store.getTask(taskId)
                if (cur != null && cur.state == TaskState.running && cur.generation == expectedGeneration) {
                    store.deleteTask(taskId)
                    deleted = true
                }
            }
        }
        if (deleted) {
            advanceQueue(appContext)
        }
    }
}
