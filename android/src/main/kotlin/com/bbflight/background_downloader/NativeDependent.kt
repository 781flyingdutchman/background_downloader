package com.bbflight.background_downloader

import android.app.job.JobScheduler
import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class DependentItem(
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val remainingDependencyIds: MutableList<String> = mutableListOf(),
    val startAfterRequires: Int? = null,
    val createdAtMillis: Long = 0L,
    var matchedAny: Boolean = false
)

@OptIn(InternalSerializationApi::class)
@Serializable
internal data class RecentCompletion(
    val taskId: String,
    val statusOrdinal: Int,
    val finishedAtMillis: Long
)

internal sealed class EnqueueDependencyDecision {
    data object StartImmediately : EnqueueDependencyDecision()
    data class Wait(
        val remainingIds: List<String>,
        val matchedAny: Boolean = false
    ) : EnqueueDependencyDecision()
    data object Discard : EnqueueDependencyDecision()
}

internal fun KeyValueStore.putDependentItem(item: DependentItem) {
    put(NativeStoreNamespaces.DEPENDENT_TASKS, item.task.taskId, bdJson.encodeToString(item))
}

internal fun KeyValueStore.getDependentItem(taskId: String): DependentItem? {
    val raw = get(NativeStoreNamespaces.DEPENDENT_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<DependentItem>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable dependent item $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.popDependentItem(taskId: String): DependentItem? {
    val raw = pop(NativeStoreNamespaces.DEPENDENT_TASKS, taskId) ?: return null
    return runCatching { bdJson.decodeFromString<DependentItem>(raw) }
        .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable popped dependent item $taskId: $it") }
        .getOrNull()
}

internal fun KeyValueStore.hasDependentItem(taskId: String): Boolean =
    contains(NativeStoreNamespaces.DEPENDENT_TASKS, taskId)

internal fun KeyValueStore.getAllDependentItems(): List<DependentItem> {
    val result = ArrayList<DependentItem>()
    for ((taskId, raw) in getAll(NativeStoreNamespaces.DEPENDENT_TASKS)) {
        runCatching { bdJson.decodeFromString<DependentItem>(raw) }
            .onSuccess { result.add(it) }
            .onFailure { Log.w(BDPlugin.TAG, "Skipping undecodable dependent item $taskId: $it") }
    }
    return result
}

/**
 * Manages task dependency waiting (`startAfterTaskIds` & `startAfterRequires`),
 * 10-second recent-completion matching, 24-hour modulo-100 expiration purging,
 * and completion-triggered handoff on Android.
 */
internal object NativeDependent {
    const val RECENT_COMPLETION_WINDOW_MS = 10_000L
    const val EXPIRATION_WINDOW_MS = 24L * 60L * 60L * 1000L
    const val PURGE_EVERY_N_ACCESSES = 100

    private val depMutex = Mutex()
    private var accessCount = 0

    private fun isAnyMatchMode(status: TaskStatus?): Boolean =
        status != null && status != TaskStatus.complete

    private fun isAnyMatchModeOrdinal(ordinal: Int?): Boolean =
        ordinal != null && ordinal != TaskStatus.complete.ordinal

    internal fun resetAccessCountForTesting() {
        accessCount = 0
    }

    internal fun currentAccessCountForTesting(): Int = accessCount

    /**
     * Increments the store access counter and purges any [DependentItem] older than
     * [EXPIRATION_WINDOW_MS] when `accessCount % PURGE_EVERY_N_ACCESSES == 0`.
     */
    internal fun maybePurgeExpired(
        store: KeyValueStore,
        nowMillis: Long = System.currentTimeMillis()
    ): List<DependentItem> {
        accessCount += 1
        if (accessCount % PURGE_EVERY_N_ACCESSES != 0) {
            return emptyList()
        }
        return popExpired(store, nowMillis)
    }

    internal fun popExpired(
        store: KeyValueStore,
        nowMillis: Long = System.currentTimeMillis()
    ): List<DependentItem> {
        val expired = ArrayList<DependentItem>()
        for (item in store.getAllDependentItems()) {
            if (nowMillis - item.createdAtMillis >= EXPIRATION_WINDOW_MS) {
                store.delete(NativeStoreNamespaces.DEPENDENT_TASKS, item.task.taskId)
                expired.add(item)
            }
        }
        return expired
    }

    internal fun recordRecentCompletion(
        store: KeyValueStore,
        taskId: String,
        status: TaskStatus,
        nowMillis: Long = System.currentTimeMillis()
    ) {
        val entry = RecentCompletion(taskId, status.ordinal, nowMillis)
        store.put(NativeStoreNamespaces.RECENT_COMPLETIONS, taskId, bdJson.encodeToString(entry))
        for ((key, raw) in store.getAll(NativeStoreNamespaces.RECENT_COMPLETIONS)) {
            val decoded = runCatching { bdJson.decodeFromString<RecentCompletion>(raw) }.getOrNull()
            if (decoded == null || nowMillis - decoded.finishedAtMillis > RECENT_COMPLETION_WINDOW_MS) {
                store.delete(NativeStoreNamespaces.RECENT_COMPLETIONS, key)
            }
        }
    }

    internal fun recentCompletionStatus(
        store: KeyValueStore,
        taskId: String,
        nowMillis: Long = System.currentTimeMillis()
    ): TaskStatus? {
        val raw = store.get(NativeStoreNamespaces.RECENT_COMPLETIONS, taskId) ?: return null
        val entry = runCatching { bdJson.decodeFromString<RecentCompletion>(raw) }.getOrNull()
        if (entry == null || nowMillis - entry.finishedAtMillis > RECENT_COMPLETION_WINDOW_MS) {
            store.delete(NativeStoreNamespaces.RECENT_COMPLETIONS, taskId)
            return null
        }
        return TaskStatus.entries.getOrNull(entry.statusOrdinal)
    }

    internal fun hasCycle(
        store: KeyValueStore,
        taskId: String,
        dependencyIds: List<String>
    ): Boolean {
        val visited = HashSet<String>()
        val stack = ArrayDeque(dependencyIds)
        while (stack.isNotEmpty()) {
            val current = stack.removeLast()
            if (current == taskId) {
                return true
            }
            if (!visited.add(current)) continue
            val item = store.getDependentItem(current)
            if (item != null) {
                stack.addAll(item.remainingDependencyIds)
            }
        }
        return false
    }

    /**
     * Pure/testable dependency evaluation using [isActive] callback instead of Android framework.
     */
    internal suspend fun evaluateDependenciesWithStore(
        store: KeyValueStore,
        task: Task,
        nowMillis: Long = System.currentTimeMillis(),
        onPurged: suspend (List<DependentItem>) -> Unit = {},
        isActive: suspend (String) -> Boolean
    ): EnqueueDependencyDecision {
        val purged = maybePurgeExpired(store, nowMillis)
        if (purged.isNotEmpty()) {
            onPurged(purged)
        }
        val rawDeps = task.options?.startAfterTaskIds
        if (rawDeps.isNullOrEmpty()) {
            return EnqueueDependencyDecision.StartImmediately
        }
        val deps = rawDeps.filter { it.isNotEmpty() }.distinct()
        if (deps.isEmpty()) {
            return EnqueueDependencyDecision.StartImmediately
        }
        val reqOrdinal = task.options?.startAfterRequires
        val requiredStatus = if (reqOrdinal != null) {
            val status = TaskStatus.entries.getOrNull(reqOrdinal)
            if (status == null || !status.isFinalState()) {
                Log.i(BDPlugin.TAG, "Invalid startAfterRequires $reqOrdinal for taskId ${task.taskId}")
                return EnqueueDependencyDecision.Discard
            }
            status
        } else {
            null
        }
        if (hasCycle(store, task.taskId, deps)) {
            Log.i(BDPlugin.TAG, "Dependency cycle detected for taskId ${task.taskId}")
            return EnqueueDependencyDecision.Discard
        }
        val anyMatchMode = isAnyMatchMode(requiredStatus)
        var matchedAny = false
        val remaining = ArrayList<String>()
        for (depId in deps) {
            if (isActive(depId)) {
                remaining.add(depId)
                continue
            }
            val recentStatus = recentCompletionStatus(store, depId, nowMillis)
            if (recentStatus != null) {
                if (anyMatchMode) {
                    if (recentStatus == requiredStatus) {
                        matchedAny = true
                    }
                } else if (requiredStatus != null && recentStatus != requiredStatus) {
                    Log.i(
                        BDPlugin.TAG,
                        "Prerequisite $depId finished with $recentStatus (required $requiredStatus); discarding ${task.taskId}"
                    )
                    return EnqueueDependencyDecision.Discard
                }
                continue
            }
            Log.i(
                BDPlugin.TAG,
                "Prerequisite $depId for ${task.taskId} is neither active nor recently finished; discarding"
            )
            return EnqueueDependencyDecision.Discard
        }
        return if (remaining.isEmpty()) {
            if (anyMatchMode && !matchedAny) {
                EnqueueDependencyDecision.Discard
            } else {
                EnqueueDependencyDecision.StartImmediately
            }
        } else {
            EnqueueDependencyDecision.Wait(remaining, matchedAny)
        }
    }

    /**
     * Pure/testable completion processor updating [store] and returning `(toCancel, toLaunch, toPurge)`.
     */
    internal fun processCompletionInStore(
        store: KeyValueStore,
        taskId: String,
        status: TaskStatus,
        nowMillis: Long = System.currentTimeMillis()
    ): Triple<List<DependentItem>, List<DependentItem>, List<DependentItem>> {
        if (!status.isFinalState()) {
            return Triple(emptyList(), emptyList(), emptyList())
        }
        recordRecentCompletion(store, taskId, status, nowMillis)
        val purged = maybePurgeExpired(store, nowMillis)
        val toCancel = ArrayList<DependentItem>()
        val toLaunch = ArrayList<DependentItem>()
        for (item in store.getAllDependentItems()) {
            if (!item.remainingDependencyIds.contains(taskId)) continue
            val reqOrdinal = item.startAfterRequires
            if (isAnyMatchModeOrdinal(reqOrdinal)) {
                if (reqOrdinal == status.ordinal) {
                    item.matchedAny = true
                }
                item.remainingDependencyIds.removeAll { it == taskId }
                if (item.remainingDependencyIds.isEmpty()) {
                    store.delete(NativeStoreNamespaces.DEPENDENT_TASKS, item.task.taskId)
                    if (item.matchedAny) {
                        toLaunch.add(item)
                    } else {
                        toCancel.add(item)
                    }
                } else {
                    store.putDependentItem(item)
                }
                continue
            }
            if (reqOrdinal != null && reqOrdinal != status.ordinal) {
                store.delete(NativeStoreNamespaces.DEPENDENT_TASKS, item.task.taskId)
                toCancel.add(item)
                continue
            }
            item.remainingDependencyIds.removeAll { it == taskId }
            if (item.remainingDependencyIds.isEmpty()) {
                store.delete(NativeStoreNamespaces.DEPENDENT_TASKS, item.task.taskId)
                toLaunch.add(item)
            } else {
                store.putDependentItem(item)
            }
        }
        return Triple(toCancel, toLaunch, purged)
    }

    private suspend fun isTaskActive(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext
        if (LogicalTaskManager.hasTask(appContext, taskId)) return true
        if (hasTask(appContext, taskId)) return true
        if (NativeScheduled.hasTask(appContext, taskId)) return true
        if (NativeRetry.hasTask(appContext, taskId)) return true
        if (BDPlugin.ensureHoldingQueue(appContext)?.taskForId(taskId) != null) return true
        val workInfos = try {
            WorkManager.getInstance(appContext).getWorkInfosByTag("taskId=$taskId").get()
        } catch (_: Throwable) {
            emptyList()
        }
        if (workInfos.any { !it.state.isFinished }) return true
        if (Build.VERSION.SDK_INT >= 34) {
            val jobScheduler =
                appContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            val pendingJob = jobScheduler.getPendingJob(taskId.hashCode())
            if (pendingJob != null) {
                val taskJson = pendingJob.extras.getString(TaskWorker.keyTask)
                if (taskJson != null) {
                    val decoded = runCatching { bdJson.decodeFromString<Task>(taskJson) }.getOrNull()
                    if (decoded?.taskId == taskId) return true
                }
            }
        }
        return false
    }

    suspend fun evaluateDependencies(context: Context, task: Task): EnqueueDependencyDecision {
        val appContext = context.applicationContext
        val purged = mutableListOf<DependentItem>()
        val decision = depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            evaluateDependenciesWithStore(
                store = store,
                task = task,
                onPurged = { purged.addAll(it) }
            ) { depId ->
                isTaskActive(appContext, depId)
            }
        }
        for (item in purged) {
            emitCanceledForItem(appContext, item)
        }
        return decision
    }

    suspend fun enqueueDependent(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?,
        remainingIds: List<String>,
        initialMatchedAny: Boolean = false,
        plugin: BDPlugin? = null
    ): Boolean {
        val appContext = context.applicationContext
        if (task.isLogicalTask()) {
            val protocol = task.protocol
            if (protocol.isNullOrEmpty() || !LogicalTaskManager.hasHandler(appContext, protocol)) {
                Log.w(
                    BDPlugin.TAG,
                    "Cannot enqueue dependent LogicalTask ${task.taskId}: missing or unregistered protocol $protocol"
                )
                return false
            }
        }
        val nowMillis = System.currentTimeMillis()
        var launchImmediately: DependentItem? = null
        var discardMismatch = false

        depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val reqOrdinal = task.options?.startAfterRequires
            val anyMatchMode = isAnyMatchModeOrdinal(reqOrdinal)
            var matchedAny = initialMatchedAny
            val stillRemaining = ArrayList<String>()
            for (depId in remainingIds) {
                val recent = recentCompletionStatus(store, depId, nowMillis)
                if (recent != null) {
                    if (anyMatchMode) {
                        if (recent.ordinal == reqOrdinal) {
                            matchedAny = true
                        }
                    } else if (reqOrdinal != null && reqOrdinal != recent.ordinal) {
                        discardMismatch = true
                        break
                    }
                } else {
                    stillRemaining.add(depId)
                }
            }
            if (!discardMismatch && stillRemaining.isEmpty() && anyMatchMode && !matchedAny) {
                discardMismatch = true
            }
            if (!discardMismatch) {
                val item = DependentItem(
                    task = task,
                    notificationConfigJsonString = notificationConfigJsonString,
                    remainingDependencyIds = stillRemaining,
                    startAfterRequires = reqOrdinal,
                    createdAtMillis = nowMillis,
                    matchedAny = matchedAny
                )
                if (stillRemaining.isEmpty()) {
                    launchImmediately = item
                } else {
                    store.putDependentItem(item)
                }
            }
        }

        if (discardMismatch) {
            return false
        }
        launchImmediately?.let { readyItem ->
            return launchDependentItem(
                appContext,
                readyItem,
                plugin = plugin,
                skipEnqueuedStatusUpdate = false
            )
        }

        BDPlugin.backgroundChannel(plugin)?.let { bgChannel ->
            BDPlugin.bgChannelByTaskId[task.taskId] = bgChannel
        }
        if (notificationConfigJsonString != null) {
            BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        TaskRunner.processStatusUpdate(task, TaskStatus.enqueued, prefs, context = appContext)
        NotificationService.registerEnqueue(
            EnqueueItem(
                context = appContext,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString
            ),
            success = true
        )
        return true
    }

    suspend fun onTaskFinalStatus(
        context: Context,
        taskId: String,
        status: TaskStatus
    ) {
        if (!status.isFinalState()) return
        val appContext = context.applicationContext
        val (toCancel, toLaunch, toPurge) = depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            processCompletionInStore(store, taskId, status)
        }
        for (purged in toPurge) {
            emitCanceledForItem(appContext, purged)
        }
        for (item in toCancel) {
            emitCanceledForItem(appContext, item)
        }
        for (item in toLaunch) {
            launchDependentItem(appContext, item, skipEnqueuedStatusUpdate = true)
        }
    }

    suspend fun cancelDependent(
        context: Context,
        taskId: String,
        emitCanceled: Boolean
    ): Boolean {
        val appContext = context.applicationContext
        val popped = depMutex.withLock {
            NativeStore.getInstance(appContext).popDependentItem(taskId)
        } ?: return false
        if (emitCanceled) {
            emitCanceledForItem(appContext, popped)
        }
        return true
    }

    suspend fun pauseDependent(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext
        val popped = depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val existing = store.getDependentItem(taskId) ?: return false
            if (existing.task.isLogicalTask() ||
                !existing.task.allowPause ||
                !existing.task.isDownloadTask() ||
                existing.task.post != null
            ) {
                return false
            }
            store.popDependentItem(taskId) ?: return false
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        TaskRunner.processResumeData(ResumeData(popped.task, "", 0L, null), prefs, appContext)
        TaskRunner.processStatusUpdate(popped.task, TaskStatus.paused, prefs, context = appContext)
        Log.i(BDPlugin.TAG, "Paused dependent task with id $taskId")
        return true
    }

    suspend fun resetGroup(context: Context, group: String): Int {
        val appContext = context.applicationContext
        val removed = depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val matching = store.getAllDependentItems().filter { it.task.group == group }
            for (item in matching) {
                store.delete(NativeStoreNamespaces.DEPENDENT_TASKS, item.task.taskId)
            }
            matching
        }
        for (item in removed) {
            emitCanceledForItem(appContext, item)
        }
        return removed.size
    }

    suspend fun allTasks(context: Context, group: String?): List<Task> {
        val appContext = context.applicationContext
        val (items, purged) = depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val p = maybePurgeExpired(store)
            store.getAllDependentItems() to p
        }
        for (item in purged) {
            emitCanceledForItem(appContext, item)
        }
        return items.asSequence().map { it.task }.filter { group == null || it.group == group }.toList()
    }

    suspend fun taskForId(context: Context, taskId: String): Task? {
        val appContext = context.applicationContext
        val (item, purged) = depMutex.withLock {
            val store = NativeStore.getInstance(appContext)
            val p = maybePurgeExpired(store)
            store.getDependentItem(taskId) to p
        }
        for (p in purged) {
            emitCanceledForItem(appContext, p)
        }
        return item?.task
    }

    fun hasTask(context: Context, taskId: String): Boolean =
        NativeStore.getInstance(context.applicationContext).hasDependentItem(taskId)

    private suspend fun launchDependentItem(
        appContext: Context,
        item: DependentItem,
        plugin: BDPlugin? = null,
        skipEnqueuedStatusUpdate: Boolean = true
    ): Boolean {
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        if (NativeScheduled.computeDelayMillis(item.task) != null) {
            val ok = NativeScheduled.schedule(
                context = appContext,
                task = item.task,
                notificationConfigJsonString = item.notificationConfigJsonString,
                prefs = prefs,
                plugin = plugin,
                skipEnqueuedStatusUpdate = skipEnqueuedStatusUpdate
            )
            if (!ok && skipEnqueuedStatusUpdate) {
                handleLaunchFailure(appContext, item, prefs)
            }
            return ok
        }
        if (item.task.isLogicalTask()) {
            if (!skipEnqueuedStatusUpdate) {
                return LogicalTaskManager.enqueue(
                    context = appContext,
                    task = item.task,
                    notificationConfigJsonString = item.notificationConfigJsonString,
                    plugin = plugin,
                    skipEnqueuedStatusUpdate = false
                )
            }
            val dataBuilder = androidx.work.Data.Builder()
                .putString(TaskWorker.keyTask, bdJson.encodeToString(item.task))
            if (item.notificationConfigJsonString != null) {
                dataBuilder.putString(
                    TaskWorker.keyNotificationConfig,
                    item.notificationConfigJsonString
                )
            }
            val request = OneTimeWorkRequestBuilder<DependentTaskLaunchWorker>()
                .setInputData(dataBuilder.build())
                .addTag("bd_dependent_launch_${item.task.taskId}")
                .build()
            WorkManager.getInstance(appContext).enqueueUniqueWork(
                "bd_dependent_launch_${item.task.taskId}",
                ExistingWorkPolicy.REPLACE,
                request
            )
            return true
        }
        if (skipEnqueuedStatusUpdate) {
            val hq = BDPlugin.ensureHoldingQueue(appContext)
            if (hq != null) {
                hq.add(
                    EnqueueItem(
                        context = appContext,
                        task = item.task,
                        notificationConfigJsonString = item.notificationConfigJsonString,
                        resumeData = null
                    ),
                    beforeAdvance = null
                )
                return true
            }
        } else {
            val hq = BDPlugin.ensureHoldingQueue(appContext)
            if (hq != null) {
                hq.add(
                    EnqueueItem(
                        context = appContext,
                        task = item.task,
                        notificationConfigJsonString = item.notificationConfigJsonString,
                        resumeData = null,
                        plugin = plugin
                    ),
                    beforeAdvance = {
                        TaskRunner.processStatusUpdate(
                            item.task,
                            TaskStatus.enqueued,
                            prefs,
                            context = appContext
                        )
                    }
                )
                return true
            }
        }
        val ok = BDPlugin.doEnqueue(
            context = appContext,
            task = item.task,
            notificationConfigJsonString = item.notificationConfigJsonString,
            resumeData = null,
            plugin = plugin,
            skipEnqueuedStatusUpdate = skipEnqueuedStatusUpdate
        )
        if (!ok && skipEnqueuedStatusUpdate) {
            handleLaunchFailure(appContext, item, prefs)
        }
        return ok
    }

    internal suspend fun handleLaunchFailure(
        appContext: Context,
        item: DependentItem,
        prefs: SharedPreferences
    ) {
        Log.w(BDPlugin.TAG, "Could not start dependent taskId ${item.task.taskId}")
        val exception = TaskException(
            ExceptionType.general,
            description = "Could not start dependent taskId ${item.task.taskId}"
        )
        val failedUpdate = TaskStatusUpdate(
            task = item.task,
            taskStatus = TaskStatus.failed,
            exception = exception,
            responseBody = null,
            responseStatusCode = null,
            responseHeaders = null,
            mimeType = null,
            charSet = null
        )
        TaskRunner.processStatusUpdate(
            item.task,
            TaskStatus.failed,
            prefs,
            taskException = exception,
            notificationConfigJsonString = item.notificationConfigJsonString,
            context = appContext
        )
        if (item.notificationConfigJsonString != null) {
            NotificationService.createUpdateNotificationWorker(
                appContext,
                bdJson.encodeToString(item.task),
                item.notificationConfigJsonString,
                TaskStatus.failed.ordinal
            )
        }
        if (item.task.options?.hasOnFinishCallback() == true) {
            Callbacks.invokeOnTaskFinishedCallback(appContext, failedUpdate)
        }
    }

    private suspend fun emitCanceledForItem(appContext: Context, item: DependentItem) {
        val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
        TaskRunner.processStatusUpdate(
            item.task,
            TaskStatus.canceled,
            prefs,
            context = appContext
        )
        val notificationConfigJson = item.notificationConfigJsonString
            ?: BDPlugin.notificationConfigJsonStrings[item.task.taskId]
        val notificationGroup = NotificationService.groupNotificationWithTaskId(item.task.taskId)
        if (notificationConfigJson != null) {
            NotificationService.createUpdateNotificationWorker(
                appContext,
                bdJson.encodeToString(item.task),
                notificationConfigJson,
                TaskStatus.canceled.ordinal
            )
        } else if (notificationGroup != null) {
            NotificationService.createUpdateNotificationWorker(
                appContext,
                bdJson.encodeToString(item.task),
                bdJson.encodeToString(notificationGroup.notificationConfig),
                TaskStatus.canceled.ordinal
            )
        } else {
            NotificationManagerCompat.from(appContext).cancel(item.task.taskId.hashCode())
        }
        Log.i(BDPlugin.TAG, "Canceled dependent task with id ${item.task.taskId}")
    }
}

/**
 * WorkManager worker that launches a released dependent [LogicalTask] in its own worker budget.
 */
class DependentTaskLaunchWorker(appContext: Context, workerParams: WorkerParameters) :
    CoroutineWorker(appContext, workerParams) {

    override suspend fun doWork(): Result {
        val taskJson = inputData.getString(TaskWorker.keyTask) ?: return Result.success()
        val notificationConfigJson = inputData.getString(TaskWorker.keyNotificationConfig)
        val task = runCatching { bdJson.decodeFromString<Task>(taskJson) }.getOrNull()
            ?: return Result.success()
        val ok = LogicalTaskManager.enqueue(
            context = applicationContext,
            task = task,
            notificationConfigJsonString = notificationConfigJson,
            skipEnqueuedStatusUpdate = true
        )
        if (!ok) {
            val prefs = PreferenceManager.getDefaultSharedPreferences(applicationContext)
            NativeDependent.handleLaunchFailure(
                applicationContext,
                DependentItem(task = task, notificationConfigJsonString = notificationConfigJson),
                prefs
            )
        }
        return Result.success()
    }
}
