package com.bbflight.background_downloader

import android.app.job.JobScheduler
import android.content.Context
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.WorkManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import java.util.Date
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

internal data class ActiveSlotInfo(
    val taskId: String,
    val host: String,
    val group: String
)

/**
 * Persistent queue that holds [EnqueueItem] items before they are enqueued as WorkManager / UIDT
 * jobs, enforcing [maxConcurrent], [maxConcurrentByHost], and [maxConcurrentByGroup].
 */
class HoldingQueue internal constructor(
    private val context: Context,
    private val workManager: WorkManager? = null,
    private val store: HoldingQueueStore = NativeStore.getInstance(context),
    private val enqueueExecutor: suspend (EnqueueItem, Boolean) -> Boolean = { item, skipEnqueued ->
        BDPlugin.doEnqueue(
            context = item.context,
            task = item.task,
            notificationConfigJsonString = item.notificationConfigJsonString,
            resumeData = item.resumeData,
            plugin = item.plugin,
            skipEnqueuedStatusUpdate = skipEnqueued
        )
    },
    private val activeTasksProvider: (suspend () -> List<ActiveSlotInfo>)? = null,
    private val cancelActiveExecutor: suspend (Task) -> Unit = { task ->
        val wm = requireNotNull(workManager) { "workManager required when cancelActiveExecutor is omitted" }
        BDPlugin.cancelActiveTaskWithId(context, task.taskId, wm)
    },
    private val statusEmitter: suspend (Task, TaskStatus, ResumeData?, TaskException?, String?) -> Unit =
        { task, status, resumeData, exception, notificationConfigJson ->
            val prefs = PreferenceManager.getDefaultSharedPreferences(context)
            if (resumeData != null) {
                TaskRunner.processResumeData(resumeData, prefs, context)
            }
            TaskRunner.processStatusUpdate(
                task,
                status,
                prefs,
                taskException = exception,
                context = context
            )
            if (notificationConfigJson != null &&
                (status == TaskStatus.canceled || status == TaskStatus.paused)
            ) {
                val notificationType =
                    if (status == TaskStatus.canceled) NotificationType.canceled else NotificationType.paused
                NotificationService.createUpdateNotificationWorker(
                    context,
                    bdJson.encodeToString(task),
                    notificationConfigJson,
                    notificationType.ordinal
                )
            }
        },
    private val registerGroupEnqueue: (EnqueueItem, Boolean) -> Unit = { item, success ->
        NotificationService.registerEnqueue(item, success = success)
    },
    private val watchdogDelayMillis: Long = 10_000L
) {
    constructor(context: Context, workManager: WorkManager) : this(
        context = context.applicationContext,
        workManager = workManager,
        store = NativeStore.getInstance(context.applicationContext)
    )

    @Volatile
    var maxConcurrent: Int = 1 shl 20

    @Volatile
    var maxConcurrentByHost: Int = 1 shl 20

    @Volatile
    var maxConcurrentByGroup: Int = 1 shl 20

    val hostByTaskId = ConcurrentHashMap<String, String>()
    val enqueuedTaskIds: MutableSet<String> = ConcurrentHashMap.newKeySet()

    private val concurrent = AtomicInteger(0)
    private val taskIdsHoldingSlot = HashSet<String>()
    private val inFlightEnqueueMeta = HashMap<String, Pair<String, String>>()
    private val canceledInFlightIds = HashSet<String>()
    private val concurrentByHost = ConcurrentHashMap<String, AtomicInteger>()
    private val concurrentByGroup = ConcurrentHashMap<String, AtomicInteger>()

    private val taskFinishedQueue = Channel<Task>(capacity = Channel.UNLIMITED)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val stateMutex = Mutex()

    private val initialStateJob: Job
    private var watchdogJob: Job? = null
    private var isProcessing = false
    private var needsReprocess = false
    private var isShutdown = false

    init {
        scope.launch {
            for (task in taskFinishedQueue) {
                executeTaskFinished(task)
            }
        }
        initialStateJob = scope.launch {
            calculateState()
            advanceQueue()
        }
    }

    /**
     * Add [EnqueueItem] [item] to the queue (deduplicating by `taskId`) and advance if possible.
     *
     * Returns `true` if a new entry was inserted, or `false` if an existing held entry with the
     * same `taskId` was replaced (or queued directly after shutdown).
     */
    suspend fun add(item: EnqueueItem, beforeAdvance: (suspend () -> Unit)? = null): Boolean {
        val host = item.task.host()
        val storedItem = StoredHoldingQueueItem(
            taskId = item.task.taskId,
            priority = item.task.priority,
            creationTime = item.task.creationTime,
            host = host,
            group = item.task.group,
            taskJson = bdJson.encodeToString(item.task),
            notificationConfigJson = item.notificationConfigJsonString,
            resumeDataJson = item.resumeData?.let { bdJson.encodeToString(it) }
        )
        var fallbackDrain = false
        var inserted = false
        stateMutex.withLock {
            if (isShutdown) {
                fallbackDrain = true
            } else {
                val replaced = store.put(storedItem)
                enqueuedTaskIds.add(item.task.taskId)
                hostByTaskId[item.task.taskId] = host
                if (!replaced) {
                    beforeAdvance?.invoke()
                    registerGroupEnqueue(item, true)
                }
                inserted = !replaced
                scheduleProcessLocked()
            }
        }
        if (fallbackDrain) {
            enqueueExecutor(item, false)
            return false
        }
        return inserted
    }

    /** Updates limits and immediately advances any newly eligible waiting tasks. */
    suspend fun reconfigure(
        maxConcurrent: Int,
        maxConcurrentByHost: Int,
        maxConcurrentByGroup: Int
    ) {
        this.maxConcurrent = maxConcurrent
        this.maxConcurrentByHost = maxConcurrentByHost
        this.maxConcurrentByGroup = maxConcurrentByGroup
        advanceQueue()
    }

    /**
     * Signals to the holdingQueue that a [task] has finished.
     * Processed asynchronously on [taskFinishedQueue] so callers holding [stateMutex] never deadlock.
     */
    suspend fun taskFinished(task: Task) {
        if (!isShutdown) {
            taskFinishedQueue.trySend(task)
        }
    }

    /**
     * Pauses a task if it is currently waiting in the [HoldingQueue].
     *
     * Returns `null` if [taskId] is not held in the queue, `true` if paused cleanly, or `false` if
     * the held task does not allow pausing.
     */
    suspend fun pauseTaskWithId(taskId: String): Boolean? {
        var pausedItem: EnqueueItem? = null
        stateMutex.withLock {
            if (isShutdown) return null
            val stored = store.get(taskId) ?: return null
            val task = runCatching { bdJson.decodeFromString<Task>(stored.taskJson) }.getOrNull()
                ?: run {
                    store.delete(taskId)
                    updateWatchdogLocked()
                    return false
                }
            if (!task.allowPause || !task.isDownloadTask() || task.post != null) {
                return false
            }
            store.delete(taskId)
            enqueuedTaskIds.remove(taskId)
            hostByTaskId.remove(taskId)
            updateWatchdogLocked()
            val resumeData = stored.resumeDataJson?.let {
                runCatching { bdJson.decodeFromString<ResumeData>(it) }.getOrNull()
            } ?: ResumeData(task, "", 0L, null)
            pausedItem = EnqueueItem(
                context = context,
                task = task,
                notificationConfigJsonString = stored.notificationConfigJson,
                resumeData = resumeData
            )
        }
        val item = pausedItem ?: return null
        statusEmitter(
            item.task,
            TaskStatus.paused,
            item.resumeData,
            null,
            item.notificationConfigJsonString
        )
        return true
    }

    /**
     * Removes held items matching [taskIds] (and marks any mid-enqueue items for cancellation).
     * Requires caller to hold [stateMutex].
     */
    suspend fun cancelTasksWithIds(context: Context, taskIds: Iterable<String>): List<String> {
        val idList = taskIds.toList()
        if (idList.isEmpty()) return emptyList()
        val removedStored = store.deleteAll(idList)
        val removedIds = ArrayList<String>(removedStored.size)
        for (stored in removedStored) {
            val task = runCatching { bdJson.decodeFromString<Task>(stored.taskJson) }.getOrNull()
            val resumeData = stored.resumeDataJson?.let {
                runCatching { bdJson.decodeFromString<ResumeData>(it) }.getOrNull()
            }
            if (task != null) {
                BDPlugin.deleteTempFilesForResumeData(context, task, resumeData)
                statusEmitter(task, TaskStatus.canceled, null, null, stored.notificationConfigJson)
                Log.i(BDPlugin.TAG, "Canceled task with id ${task.taskId}")
            }
            enqueuedTaskIds.remove(stored.taskId)
            hostByTaskId.remove(stored.taskId)
            removedIds.add(stored.taskId)
        }
        for (id in idList) {
            if (inFlightEnqueueMeta.containsKey(id) && !removedIds.contains(id)) {
                canceledInFlightIds.add(id)
                enqueuedTaskIds.remove(id)
                removedIds.add(id)
            }
        }
        updateWatchdogLocked()
        return removedIds
    }

    /**
     * Cancels all held items matching [group]. Requires caller to hold [stateMutex].
     */
    suspend fun cancelAllTasks(context: Context, group: String): Int {
        val removedStored = store.deleteByGroup(group)
        for (stored in removedStored) {
            val task = runCatching { bdJson.decodeFromString<Task>(stored.taskJson) }.getOrNull()
            val resumeData = stored.resumeDataJson?.let {
                runCatching { bdJson.decodeFromString<ResumeData>(it) }.getOrNull()
            }
            if (task != null) {
                BDPlugin.deleteTempFilesForResumeData(context, task, resumeData)
                statusEmitter(task, TaskStatus.canceled, null, null, stored.notificationConfigJson)
                Log.i(BDPlugin.TAG, "Canceled task with id ${task.taskId}")
            }
            enqueuedTaskIds.remove(stored.taskId)
            hostByTaskId.remove(stored.taskId)
        }
        var inFlightCount = 0
        for ((id, meta) in inFlightEnqueueMeta) {
            if (meta.second == group && !canceledInFlightIds.contains(id)) {
                canceledInFlightIds.add(id)
                enqueuedTaskIds.remove(id)
                inFlightCount++
            }
        }
        updateWatchdogLocked()
        return removedStored.size + inFlightCount
    }

    /**
     * Return held task matching [taskId], or null. Requires caller to hold [stateMutex].
     */
    fun taskForId(taskId: String): Task? {
        val stored = store.get(taskId) ?: return null
        return runCatching { bdJson.decodeFromString<Task>(stored.taskJson) }.getOrNull()
    }

    /**
     * Return list of held [Task] for [group] (all if null). Requires caller to hold [stateMutex].
     */
    fun allTasks(group: String?): List<Task> =
        store.getByGroup(group).mapNotNull { stored ->
            runCatching { bdJson.decodeFromString<Task>(stored.taskJson) }.getOrNull()
        }

    /**
     * Deactivates this queue, cancels background timers, closes the DB, and flushes any remaining
     * waiting items directly to WorkManager / JobScheduler so none are lost.
     */
    suspend fun shutdownAndDrain() {
        val drainedItems = ArrayList<EnqueueItem>()
        stateMutex.withLock {
            if (isShutdown) return
            isShutdown = true
            watchdogJob?.cancel()
            watchdogJob = null
            needsReprocess = false
            for (stored in store.drainAll()) {
                stored.toEnqueueItem()?.let { drainedItems.add(it) }
            }
            store.close()
        }
        taskFinishedQueue.close()
        for (item in drainedItems) {
            val ok = try {
                enqueueExecutor(item, true)
            } catch (t: Throwable) {
                if (t is CancellationException) throw t
                false
            }
            if (!ok) {
                Log.w(BDPlugin.TAG, "Flush enqueue failed for taskId ${item.task.taskId}")
                statusEmitter(
                    item.task,
                    TaskStatus.failed,
                    null,
                    TaskException(
                        type = ExceptionType.general,
                        description = "Delayed or retried enqueue failed"
                    ),
                    null
                )
                registerGroupEnqueue(item, false)
            }
            enqueuedTaskIds.remove(item.task.taskId)
            hostByTaskId.remove(item.task.taskId)
        }
        scope.cancel()
    }

    /** Test/diagnostic helper returning the number of items persisted in SQLite. */
    internal suspend fun heldCount(): Int = stateMutex.withLock {
        if (isShutdown) 0 else store.count()
    }

    /** Triggers queue processing and updates watchdog state. */
    suspend fun advanceQueue() {
        stateMutex.withLock {
            scheduleProcessLocked()
        }
    }

    private fun scheduleProcessLocked() {
        if (isShutdown) return
        updateWatchdogLocked()
        if (isProcessing) {
            needsReprocess = true
            return
        }
        isProcessing = true
        scope.launch {
            runProcessLoop()
        }
    }

    private fun updateWatchdogLocked() {
        val hasWaiting = !isShutdown && store.count() > 0
        if (hasWaiting) {
            if (watchdogJob == null || watchdogJob?.isActive != true) {
                watchdogJob = scope.launch {
                    delay(watchdogDelayMillis)
                    calculateState()
                    advanceQueue()
                }
            }
        } else {
            watchdogJob?.cancel()
            watchdogJob = null
        }
    }

    private suspend fun runProcessLoop() {
        initialStateJob.join()
        while (true) {
            val itemsToDispatch = ArrayList<EnqueueItem>()
            stateMutex.withLock {
                if (isShutdown) {
                    isProcessing = false
                    needsReprocess = false
                    return
                }
                val invalidIds = ArrayList<String>()
                for (meta in store.peekMetaOrdered()) {
                    if (concurrent.get() >= maxConcurrent) break
                    val hostCount = concurrentByHost[meta.host]?.get() ?: 0
                    val groupCount = concurrentByGroup[meta.group]?.get() ?: 0
                    if (!taskIdsHoldingSlot.contains(meta.taskId) &&
                        hostCount < maxConcurrentByHost &&
                        groupCount < maxConcurrentByGroup
                    ) {
                        val stored = store.get(meta.taskId) ?: continue
                        val item = stored.toEnqueueItem()
                        if (item == null) {
                            invalidIds.add(meta.taskId)
                            continue
                        }
                        store.delete(meta.taskId)
                        concurrent.incrementAndGet()
                        concurrentByHost.getOrPut(meta.host) { AtomicInteger(0) }.incrementAndGet()
                        concurrentByGroup.getOrPut(meta.group) { AtomicInteger(0) }.incrementAndGet()
                        taskIdsHoldingSlot.add(meta.taskId)
                        inFlightEnqueueMeta[meta.taskId] = meta.host to meta.group
                        itemsToDispatch.add(item)
                    }
                }
                if (invalidIds.isNotEmpty()) {
                    store.deleteAll(invalidIds)
                }
                updateWatchdogLocked()
            }

            for (item in itemsToDispatch) {
                scope.launch {
                    executeInFlightEnqueue(item)
                }
            }

            stateMutex.withLock {
                if (!needsReprocess || isShutdown) {
                    isProcessing = false
                    needsReprocess = false
                    return
                }
                needsReprocess = false
            }
        }
    }

    private suspend fun executeInFlightEnqueue(item: EnqueueItem) {
        val taskId = item.task.taskId
        val canceledBeforeEnqueue = stateMutex.withLock {
            if (canceledInFlightIds.remove(taskId)) {
                inFlightEnqueueMeta.remove(taskId)
                true
            } else {
                false
            }
        }
        if (canceledBeforeEnqueue) {
            statusEmitter(
                item.task,
                TaskStatus.canceled,
                null,
                null,
                item.notificationConfigJsonString
            )
            releaseSlot(item.task)
            advanceQueue()
            return
        }

        val ok = try {
            enqueueExecutor(item, false)
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            Log.w(BDPlugin.TAG, "Exception enqueueing taskId $taskId: $t")
            false
        }

        val canceledWhileEnqueuing = stateMutex.withLock {
            inFlightEnqueueMeta.remove(taskId)
            canceledInFlightIds.remove(taskId)
        }
        if (!ok) {
            Log.w(BDPlugin.TAG, "Delayed or retried enqueue failed for taskId $taskId")
            if (canceledWhileEnqueuing) {
                statusEmitter(
                    item.task,
                    TaskStatus.canceled,
                    null,
                    null,
                    item.notificationConfigJsonString
                )
            } else {
                statusEmitter(
                    item.task,
                    TaskStatus.failed,
                    null,
                    TaskException(
                        type = ExceptionType.general,
                        description = "Delayed or retried enqueue failed"
                    ),
                    null
                )
                registerGroupEnqueue(item, false)
            }
            releaseSlot(item.task)
            advanceQueue()
        } else if (canceledWhileEnqueuing) {
            cancelActiveExecutor(item.task)
            releaseSlot(item.task)
            advanceQueue()
        }
    }

    private suspend fun releaseSlot(task: Task) {
        hostByTaskId.remove(task.taskId)
        enqueuedTaskIds.remove(task.taskId)
        val host = task.host()
        val group = task.group
        stateMutex.withLock {
            if (taskIdsHoldingSlot.remove(task.taskId)) {
                concurrent.updateAndGet { maxOf(0, it - 1) }
                concurrentByHost[host]?.updateAndGet { maxOf(0, it - 1) }
                concurrentByGroup[group]?.updateAndGet { maxOf(0, it - 1) }
            }
        }
    }

    private suspend fun executeTaskFinished(task: Task) {
        releaseSlot(task)
        advanceQueue()
    }

    /**
     * Reconciles active concurrency counters from WorkManager + JobScheduler (UIDT) plus any
     * currently in-flight enqueues.
     */
    internal suspend fun calculateState() {
        val osSlots = activeTasksProvider?.invoke() ?: queryOsActiveSlots()
        stateMutex.withLock {
            if (isShutdown) return
            var totalCount = 0
            concurrentByHost.clear()
            concurrentByGroup.clear()
            taskIdsHoldingSlot.clear()

            for (slot in osSlots) {
                if (taskIdsHoldingSlot.add(slot.taskId)) {
                    totalCount++
                    concurrentByHost.getOrPut(slot.host) { AtomicInteger(0) }.incrementAndGet()
                    concurrentByGroup.getOrPut(slot.group) { AtomicInteger(0) }.incrementAndGet()
                }
            }
            for ((taskId, meta) in inFlightEnqueueMeta) {
                if (taskIdsHoldingSlot.add(taskId)) {
                    totalCount++
                    concurrentByHost.getOrPut(meta.first) { AtomicInteger(0) }.incrementAndGet()
                    concurrentByGroup.getOrPut(meta.second) { AtomicInteger(0) }.incrementAndGet()
                }
            }
            concurrent.set(totalCount)
        }
    }

    private suspend fun queryOsActiveSlots(): List<ActiveSlotInfo> {
        val result = ArrayList<ActiveSlotInfo>()
        val tasksMap = NativeStore.getInstance(context).getAllTasks()
        val workInfos = withContext(Dispatchers.IO) {
            requireNotNull(workManager) {
                "workManager required when activeTasksProvider is omitted"
            }.getWorkInfosByTag(BDPlugin.TAG).get()
        }.filter { !it.state.isFinished }

        for (workInfo in workInfos) {
            val taskId = workInfo.tags.firstOrNull { it.startsWith("taskId=") }?.substring(7)
                ?: continue
            val host = hostByTaskId[taskId] ?: tasksMap[taskId]?.host() ?: ""
            val group = workInfo.tags.firstOrNull { it.startsWith("group=") }?.substring(6)
                ?: tasksMap[taskId]?.group ?: ""
            result.add(ActiveSlotInfo(taskId = taskId, host = host, group = group))
        }

        if (Build.VERSION.SDK_INT >= 34) {
            val jobScheduler =
                context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            for (job in jobScheduler.allPendingJobs) {
                if (job.service.className == UIDTJobService::class.java.name) {
                    val taskJson = job.extras.getString(TaskWorker.keyTask) ?: continue
                    try {
                        val task = bdJson.decodeFromString<Task>(taskJson)
                        result.add(
                            ActiveSlotInfo(
                                taskId = task.taskId,
                                host = task.host(),
                                group = task.group
                            )
                        )
                    } catch (e: Exception) {
                        Log.w(BDPlugin.TAG, "Could not decode task from job info: $e")
                    }
                }
            }
        }
        return result
    }

    private fun StoredHoldingQueueItem.toEnqueueItem(): EnqueueItem? {
        val task = runCatching { bdJson.decodeFromString<Task>(taskJson) }.getOrNull() ?: return null
        val resumeData = resumeDataJson?.let {
            runCatching { bdJson.decodeFromString<ResumeData>(it) }.getOrNull()
        }
        return EnqueueItem(
            context = context,
            task = task,
            notificationConfigJsonString = notificationConfigJson,
            resumeData = resumeData
        )
    }
}

/**
 * Holds data related to enqueueing a task.
 *
 * Used in the context of changing the RequireWiFi setting (where tasks need to be re-enqueued)
 * and in the context of the [HoldingQueue].
 */
class EnqueueItem(
    val context: Context,
    val task: Task,
    val notificationConfigJsonString: String?,
    val resumeData: ResumeData? = null,
    val plugin: BDPlugin? = null,
    private val created: Date = Date()
) : Comparable<EnqueueItem> {

    /** Execute the re-enqueue after an appropriate delay. */
    suspend fun enqueue(afterDelayMillis: Int = 1000) {
        delayUntil(afterDelayMillis)
        if (!BDPlugin.doEnqueue(
                context = context,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                resumeData = resumeData,
                plugin = plugin
            )
        ) {
            Log.w(BDPlugin.TAG, "Delayed or retried enqueue failed for taskId ${task.taskId}")
            TaskWorker.processStatusUpdate(
                task, TaskStatus.failed, PreferenceManager.getDefaultSharedPreferences(context),
                taskException = TaskException(
                    type = ExceptionType.general,
                    description = "Delayed or retried enqueue failed"
                ), context = context
            )
            BDPlugin.ensureHoldingQueue(context)?.taskFinished(task)
            NotificationService.registerEnqueue(this, success = false)
        }
        delay(20)
    }

    /**
     * Re-enqueue after [afterDelayMillis] since creation, through the [HoldingQueue] if active,
     * so the task waits for a slot like any other.
     */
    suspend fun reEnqueue(afterDelayMillis: Int = 1000) {
        val holdingQueue = BDPlugin.ensureHoldingQueue(context)
        if (holdingQueue == null) {
            enqueue(afterDelayMillis)
        } else {
            delayUntil(afterDelayMillis)
            Log.i(BDPlugin.TAG, "Re-enqueueing task with id ${task.taskId} to the HoldingQueue")
            holdingQueue.add(this)
        }
    }

    private suspend fun delayUntil(afterDelayMillis: Int) {
        val timeSinceCreatedMillis = Date().time - created.time
        if (timeSinceCreatedMillis < afterDelayMillis) {
            delay(afterDelayMillis - timeSinceCreatedMillis)
        }
    }

    override fun compareTo(other: EnqueueItem) = compareValuesBy(
        this, other,
        { it.task.priority },
        { it.task.creationTime }
    )
}
