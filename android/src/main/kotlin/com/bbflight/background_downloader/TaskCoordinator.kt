package com.bbflight.background_downloader

import android.Manifest
import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.PersistableBundle
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.preference.PreferenceManager
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkInfo
import androidx.work.WorkManager
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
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
import java.io.File
import java.net.MalformedURLException
import java.net.URLDecoder
import java.security.SecureRandom
import java.util.Collections
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToLong

/**
 * Pure retry evaluation decision used for both unit tests and live [TaskCoordinator] scheduling.
 */
internal data class RetryDecision(
    val willRetry: Boolean,
    val nextRetriesRemaining: Int,
    val delaySeconds: Long,
    val newHighWaterMarkBytes: Long,
    val newTotalRetriesUsed: Int
)

/**
 * Pure retry policy supporting both legacy `retries`/`retriesRemaining` exponential backoff
 * (`2..512s`) and configurable [RetryConfig] with progress-reset, max total retries, and jitter.
 */
internal object RetryPolicy {
    private val jitterRandom = SecureRandom()

    fun calculateBackoffSeconds(retries: Int, nextRetriesRemaining: Int): Long {
        val retryIndex = max(0, retries - nextRetriesRemaining - 1)
        return 2L shl min(retryIndex, 8)
    }

    fun evaluateRetry(
        task: Task,
        durableBytes: Long,
        highWaterMarkBytes: Long,
        totalRetriesUsed: Int,
        jitterFactorOverride: Double? = null
    ): RetryDecision {
        val config = task.options?.retryConfig
        if (config == null) {
            if (task.retriesRemaining <= 0) {
                return RetryDecision(
                    willRetry = false,
                    nextRetriesRemaining = task.retriesRemaining,
                    delaySeconds = 0L,
                    newHighWaterMarkBytes = highWaterMarkBytes,
                    newTotalRetriesUsed = totalRetriesUsed
                )
            }
            val nextRemaining = task.retriesRemaining - 1
            return RetryDecision(
                willRetry = true,
                nextRetriesRemaining = nextRemaining,
                delaySeconds = calculateBackoffSeconds(task.retries, nextRemaining),
                newHighWaterMarkBytes = highWaterMarkBytes,
                newTotalRetriesUsed = totalRetriesUsed + 1
            )
        }

        if (task.retries <= 0 || totalRetriesUsed >= config.maxTotalRetries) {
            return RetryDecision(
                willRetry = false,
                nextRetriesRemaining = task.retriesRemaining,
                delaySeconds = 0L,
                newHighWaterMarkBytes = highWaterMarkBytes,
                newTotalRetriesUsed = totalRetriesUsed
            )
        }

        val madeProgress = config.resetRetriesOnProgress &&
            durableBytes > 0L &&
            (durableBytes - highWaterMarkBytes) >= config.minProgressBytes
        val effectiveRemaining = if (madeProgress) task.retries else task.retriesRemaining
        if (effectiveRemaining <= 0) {
            return RetryDecision(
                willRetry = false,
                nextRetriesRemaining = effectiveRemaining,
                delaySeconds = 0L,
                newHighWaterMarkBytes = highWaterMarkBytes,
                newTotalRetriesUsed = totalRetriesUsed
            )
        }

        val nextRemaining = effectiveRemaining - 1
        val consecutiveIndex = max(0, task.retries - nextRemaining - 1)
        val multiplier = 1L shl min(consecutiveIndex, 16)
        val rawDelayMs = if (config.firstRetryDelayMs > 0L && multiplier > Long.MAX_VALUE / config.firstRetryDelayMs) {
            config.maxRetryDelayMs
        } else {
            config.firstRetryDelayMs * multiplier
        }
        val cappedMs = min(rawDelayMs, config.maxRetryDelayMs)
        val jitteredMs = if (config.jitter > 0.0) {
            val factor = jitterFactorOverride ?: (1.0 + ((jitterRandom.nextDouble() * 2.0 - 1.0) * config.jitter))
            (cappedMs * factor).roundToLong()
        } else {
            cappedMs
        }
        val delaySeconds = max(1L, (max(1000L, jitteredMs) / 1000.0).roundToLong())
        return RetryDecision(
            willRetry = true,
            nextRetriesRemaining = nextRemaining,
            delaySeconds = delaySeconds,
            newHighWaterMarkBytes = if (madeProgress) durableBytes else highWaterMarkBytes,
            newTotalRetriesUsed = totalRetriesUsed + 1
        )
    }

    fun willRetryAfterFailure(
        taskStore: TaskStore,
        task: Task,
        durableBytes: Long
    ): Boolean {
        if (task.retries <= 0 || task.logicalParentId() != null) {
            return false
        }
        if (task.options?.retryConfig == null) {
            return task.retriesRemaining > 0
        }
        val row = taskStore.getTask(task.taskId)
        return evaluateRetry(
            task = task,
            durableBytes = durableBytes,
            highWaterMarkBytes = row?.retryHighWaterBytes ?: 0L,
            totalRetriesUsed = row?.retryTotalUsed ?: 0
        ).willRetry
    }
}

/**
 * Decision on whether a task with `startAfterTaskIds` can start immediately, must wait, or must be discarded.
 */
internal sealed class EnqueueDependencyDecision {
    data object StartImmediately : EnqueueDependencyDecision()
    data object Discard : EnqueueDependencyDecision()
    data class Wait(val remainingIds: List<String>, val matchedAny: Boolean) : EnqueueDependencyDecision()
}

internal data class DependencyCompletionPlan(
    val toCancel: List<StoredTaskRow> = emptyList(),
    val toLaunch: List<StoredTaskRow> = emptyList(),
    val toPurge: List<StoredTaskRow> = emptyList()
)

/**
 * Pure dependency evaluation, 10s recent-completion window, 24h expiration purge, and cycle detection.
 */
internal object DependencyEvaluator {
    const val RECENT_COMPLETION_WINDOW_MS = 10_000L
    const val EXPIRATION_WINDOW_MS = 24L * 60L * 60L * 1000L
    const val PURGE_EVERY_N_ACCESSES = 100

    private val accessCounter = AtomicInteger(0)

    internal fun resetAccessCounterForTesting() {
        accessCounter.set(0)
    }

    fun isAnyMatchMode(requiredStatusOrdinal: Int?): Boolean {
        val status = requiredStatusOrdinal?.let { TaskStatus.entries.getOrNull(it) } ?: return false
        return status != TaskStatus.complete
    }

    fun isTaskActive(
        taskStore: TaskStore,
        taskId: String,
        logicalHasTask: (String) -> Boolean
    ): Boolean {
        if (logicalHasTask(taskId)) return true
        val row = taskStore.getTask(taskId) ?: return false
        return when (row.state) {
            TaskState.dependent,
            TaskState.scheduled,
            TaskState.queued,
            TaskState.running,
            TaskState.retrying -> true
            TaskState.paused -> row.taskType == "LogicalTask"
            TaskState.failedResumable -> false
        }
    }

    /**
     * Evaluate [task.options.startAfterTaskIds] against active tasks in [taskStore], recent
     * completions, and potential dependency cycles. Must be called inside [TaskStore.inTransaction]
     * if atomic with the subsequent insert.
     */
    fun evaluateDependencies(
        taskStore: TaskStore,
        task: Task,
        logicalHasTask: (String) -> Boolean,
        nowMs: Long = System.currentTimeMillis()
    ): EnqueueDependencyDecision {
        val rawDeps = task.options?.startAfterTaskIds?.filter { it.isNotEmpty() }?.distinct()
        if (rawDeps.isNullOrEmpty()) {
            return EnqueueDependencyDecision.StartImmediately
        }
        val requiredOrdinal = task.options?.startAfterRequires
        val requiredStatus = if (requiredOrdinal != null) {
            val resolved = TaskStatus.entries.getOrNull(requiredOrdinal)
            if (resolved == null || !resolved.isFinalState()) {
                return EnqueueDependencyDecision.Discard
            }
            resolved
        } else {
            null
        }
        if (taskStore.hasDependencyCycle(task.taskId, rawDeps)) {
            return EnqueueDependencyDecision.Discard
        }
        val anyMatchMode = requiredStatus != null && requiredStatus != TaskStatus.complete
        val remainingIds = ArrayList<String>()
        var matchedAny = false
        for (depId in rawDeps) {
            if (isTaskActive(taskStore, depId, logicalHasTask)) {
                remainingIds.add(depId)
            } else {
                val recent = taskStore.getRecentCompletion(depId, nowMs - RECENT_COMPLETION_WINDOW_MS)
                    ?: return EnqueueDependencyDecision.Discard
                val finishedStatus = TaskStatus.entries.getOrNull(recent.statusOrdinal)
                    ?: return EnqueueDependencyDecision.Discard
                if (requiredStatus != null) {
                    if (anyMatchMode) {
                        if (finishedStatus == requiredStatus) {
                            matchedAny = true
                        }
                    } else if (finishedStatus != requiredStatus) {
                        return EnqueueDependencyDecision.Discard
                    }
                }
            }
        }
        return if (remainingIds.isEmpty()) {
            if (anyMatchMode && !matchedAny) {
                EnqueueDependencyDecision.Discard
            } else {
                EnqueueDependencyDecision.StartImmediately
            }
        } else {
            EnqueueDependencyDecision.Wait(remainingIds, matchedAny)
        }
    }

    /**
     * Records [finishedTaskId]'s final [status], updates all waiting dependent tasks via the indexed
     * `task_dependencies` lookup, and returns rows to cancel/launch/purge. Caller runs this inside
     * [TaskStore.inTransaction].
     */
    fun processCompletionInStore(
        taskStore: TaskStore,
        finishedTaskId: String,
        status: TaskStatus,
        nowMs: Long = System.currentTimeMillis(),
        recordRecentCompletion: Boolean = true
    ): DependencyCompletionPlan {
        if (recordRecentCompletion) {
            taskStore.putRecentCompletion(
                RecentCompletionRow(
                    taskId = finishedTaskId,
                    statusOrdinal = status.ordinal,
                    finishedAtMs = nowMs
                )
            )
            taskStore.pruneRecentCompletions(nowMs - RECENT_COMPLETION_WINDOW_MS)
        }
        val toCancel = ArrayList<StoredTaskRow>()
        val toLaunch = ArrayList<StoredTaskRow>()
        val dependentIds = taskStore.findDependentTaskIds(finishedTaskId)
        for (depTaskId in dependentIds) {
            val row = taskStore.getTask(depTaskId)
            if (row == null || row.state != TaskState.dependent) {
                taskStore.removeAllDependenciesForTask(depTaskId)
                continue
            }
            taskStore.removeDependency(depTaskId, finishedTaskId)
            val remaining = taskStore.getDependencies(depTaskId)
            val requiredStatus = row.depRequiresStatus?.let { TaskStatus.entries.getOrNull(it) }
            val anyMatchMode = requiredStatus != null && requiredStatus != TaskStatus.complete
            if (requiredStatus != null) {
                if (!anyMatchMode) {
                    if (status != requiredStatus) {
                        taskStore.deleteTask(depTaskId)
                        toCancel.add(row)
                        continue
                    }
                } else {
                    val newMatchedAny = row.depMatchedAny || (status == requiredStatus)
                    if (remaining.isEmpty()) {
                        if (newMatchedAny) {
                            toLaunch.add(row.copy(depMatchedAny = true))
                        } else {
                            taskStore.deleteTask(depTaskId)
                            toCancel.add(row)
                        }
                        continue
                    } else if (newMatchedAny != row.depMatchedAny) {
                        taskStore.upsertTask(
                            row.copy(depMatchedAny = newMatchedAny, updatedAtMs = nowMs)
                        )
                        continue
                    }
                }
            }
            if (remaining.isEmpty()) {
                toLaunch.add(row)
            }
        }
        val toPurge = maybePurgeExpiredLocked(taskStore, nowMs)
        return DependencyCompletionPlan(toCancel = toCancel, toLaunch = toLaunch, toPurge = toPurge)
    }

    fun maybePurgeExpiredLocked(
        taskStore: TaskStore,
        nowMs: Long = System.currentTimeMillis(),
        force: Boolean = false
    ): List<StoredTaskRow> {
        if (!force && (accessCounter.incrementAndGet() % PURGE_EVERY_N_ACCESSES != 0)) {
            return emptyList()
        }
        val dependentRows = taskStore.queryTasks(
            states = setOf(TaskState.dependent),
            includeChildren = true
        )
        val expired = dependentRows.filter { nowMs - it.createdAtMs >= EXPIRATION_WINDOW_MS }
        if (expired.isEmpty()) return emptyList()
        return taskStore.deleteTasksByIds(
            expired.map { it.taskId },
            states = setOf(TaskState.dependent)
        )
    }
}

/**
 * Pure FIFO-per-priority holding-queue scheduler respecting global, per-host, and per-group caps.
 */
internal object SlotScheduler {
    fun selectToDispatch(
        queued: List<QueuedTaskMeta>,
        activeSlots: Map<String, Pair<String, String>>,
        maxConcurrent: Int,
        maxConcurrentByHost: Int,
        maxConcurrentByGroup: Int
    ): List<QueuedTaskMeta> {
        var total = activeSlots.size
        if (total >= maxConcurrent || queued.isEmpty()) return emptyList()

        val byHost = HashMap<String, Int>()
        val byGroup = HashMap<String, Int>()
        for ((host, group) in activeSlots.values) {
            byHost[host] = (byHost[host] ?: 0) + 1
            byGroup[group] = (byGroup[group] ?: 0) + 1
        }

        val selected = ArrayList<QueuedTaskMeta>()
        for (item in queued) {
            if (total >= maxConcurrent) break
            if (activeSlots.containsKey(item.taskId)) continue
            val hostCount = byHost[item.host] ?: 0
            val groupCount = byGroup[item.group] ?: 0
            if (hostCount < maxConcurrentByHost && groupCount < maxConcurrentByGroup) {
                selected.add(item)
                total++
                byHost[item.host] = hostCount + 1
                byGroup[item.group] = groupCount + 1
            }
        }
        return selected
    }
}

/**
 * Thread-safe registry of physically active transfers, keyed by `(taskId, generation)` so
 * pauses, cancellations, and slot-holding checks cannot cross-contaminate different runs.
 */
internal object ActiveTransferRegistry {
    data class RunKey(val taskId: String, val generation: Long)

    class ActiveTransferEntry(
        val taskId: String,
        val generation: Long,
        val host: String,
        val group: String,
        val isUidt: Boolean,
        @Volatile var pauseRequested: Boolean = false,
        @Volatile var cancelHook: (() -> Unit)? = null
    )

    private val entries = ConcurrentHashMap<RunKey, ActiveTransferEntry>()
    private val pendingPauseGenerations = ConcurrentHashMap<String, Long>()

    fun register(
        taskId: String,
        generation: Long,
        host: String,
        group: String,
        isUidt: Boolean
    ): ActiveTransferEntry {
        val pendingGen = pendingPauseGenerations[taskId]
        val shouldPause = if (generation == 0L) {
            pendingGen != null && pendingPauseGenerations.remove(taskId, pendingGen)
        } else {
            pendingGen == generation && pendingPauseGenerations.remove(taskId, generation)
        }
        val entry = ActiveTransferEntry(
            taskId = taskId,
            generation = generation,
            host = host,
            group = group,
            isUidt = isUidt,
            pauseRequested = shouldPause
        )
        entries[RunKey(taskId, generation)] = entry
        return entry
    }

    fun unregister(taskId: String, generation: Long) {
        entries.remove(RunKey(taskId, generation))
        if (generation == 0L) {
            pendingPauseGenerations.remove(taskId)
        } else {
            pendingPauseGenerations.remove(taskId, generation)
        }
    }

    fun markPendingPause(taskId: String, generation: Long) {
        pendingPauseGenerations[taskId] = generation
        requestPause(taskId, generation)
    }

    fun clearPendingPause(taskId: String) {
        pendingPauseGenerations.remove(taskId)
        for (entry in entries.values) {
            if (entry.taskId == taskId) {
                entry.pauseRequested = false
            }
        }
    }

    fun requestPause(taskId: String, generation: Long? = null): Boolean {
        var matched = false
        for (entry in entries.values) {
            if (entry.taskId == taskId && (generation == null || generation == 0L || entry.generation == generation)) {
                entry.pauseRequested = true
                matched = true
            }
        }
        return matched
    }

    fun isPauseRequested(taskId: String, generation: Long): Boolean {
        val direct = entries[RunKey(taskId, generation)]?.pauseRequested
        if (direct == true) return true
        if (generation == 0L) {
            return entries.values.any { it.taskId == taskId && it.pauseRequested }
        }
        return false
    }

    fun setCancelHook(taskId: String, generation: Long, hook: (() -> Unit)?) {
        entries[RunKey(taskId, generation)]?.cancelHook = hook
    }

    fun cancelActiveHooks(taskId: String) {
        for (entry in entries.values) {
            if (entry.taskId == taskId) {
                runCatching { entry.cancelHook?.invoke() }
            }
        }
    }

    fun isActive(taskId: String): Boolean = entries.values.any { it.taskId == taskId }

    fun isUidtActive(taskId: String): Boolean = entries.values.any { it.taskId == taskId && it.isUidt }

    fun activeSlotsSnapshot(): Map<String, Pair<String, String>> {
        val snapshot = HashMap<String, Pair<String, String>>()
        for (entry in entries.values) {
            snapshot[entry.taskId] = entry.host to entry.group
        }
        return snapshot
    }

    fun clear() {
        entries.clear()
        pendingPauseGenerations.clear()
    }
}

/**
 * Lightweight enqueue payload preserved for `NotificationService.registerEnqueue`, [WiFi], and
 * download timeout resume.
 */
data class EnqueueItem(
    val context: Context,
    val task: Task,
    val notificationConfigJsonString: String? = null,
    val resumeData: ResumeData? = null,
    val created: Long = System.currentTimeMillis(),
    val plugin: BDPlugin? = null
) {
    suspend fun reEnqueue(afterDelayMillis: Long = 1000) {
        val elapsedMillis = System.currentTimeMillis() - created
        if (elapsedMillis < afterDelayMillis) {
            delay(afterDelayMillis - elapsedMillis)
        }
        TaskCoordinator.submit(
            context = context,
            task = task,
            notificationConfigJsonString = notificationConfigJsonString,
            resumeData = resumeData,
            isResume = resumeData != null,
            plugin = plugin
        )
    }
}

internal data class TransferFinishedOutcome(
    val stale: Boolean = false,
    val willRetry: Boolean = false,
    val finalStatus: TaskStatus,
    val reEnqueued: Boolean = false
)

/**
 * Dispatches OS transfer jobs (`WorkManager` / `UIDTJobService`) and delayed wakeup jobs
 * (`DelayedWakeWorker`) with compact `(taskId, generation)` payloads.
 */
internal object TransferDispatcher {

    fun shouldUseUidtJobScheduler(
        taskPriority: Int,
        hasRunningNotification: Boolean,
        sdkInt: Int,
        hasRunUserInitiatedJobsPermission: Boolean,
        canRunUserInitiatedJobs: Boolean
    ): Boolean =
        taskPriority == 0 &&
            hasRunningNotification &&
            sdkInt >= 34 &&
            hasRunUserInitiatedJobsPermission &&
            canRunUserInitiatedJobs

    fun shouldUseUidtJobScheduler(
        context: Context,
        taskPriority: Int,
        notificationConfigJsonString: String?
    ): Boolean {
        if (taskPriority != 0 || notificationConfigJsonString == null) {
            return false
        }
        val notificationConfig = runCatching {
            bdJson.decodeFromString<NotificationConfig>(notificationConfigJsonString)
        }.getOrNull() ?: return false
        if (notificationConfig.running == null || Build.VERSION.SDK_INT < 34) {
            return false
        }
        val hasPerm = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.RUN_USER_INITIATED_JOBS
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasPerm) {
            Log.w(
                BDPlugin.TAG,
                "Priority 0 task with running notification cannot use UIDT: RUN_USER_INITIATED_JOBS permission missing. Falling back to WorkManager."
            )
            return false
        }
        val jobScheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        val canRunUidt = try {
            jobScheduler.canRunUserInitiatedJobs()
        } catch (e: Exception) {
            Log.w(BDPlugin.TAG, "Could not check canRunUserInitiatedJobs: $e")
            true
        }
        if (!canRunUidt) {
            Log.w(
                BDPlugin.TAG,
                "Priority 0 task with running notification cannot use UIDT: OS denied canRunUserInitiatedJobs(). Falling back to WorkManager."
            )
            return false
        }
        return shouldUseUidtJobScheduler(
            taskPriority = taskPriority,
            hasRunningNotification = true,
            sdkInt = Build.VERSION.SDK_INT,
            hasRunUserInitiatedJobsPermission = true,
            canRunUserInitiatedJobs = true
        )
    }

    fun wifiNetworkRequest(): NetworkRequest = NetworkRequest.Builder()
        .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
        .build()

    fun parseUidtJobId(platformRef: String?): Int? {
        if (platformRef == null || !platformRef.startsWith("uidt:")) return null
        return platformRef.removePrefix("uidt:").toIntOrNull()
    }

    fun wakeWorkName(taskId: String): String = "bd_wake_$taskId"

    suspend fun cancelDelayedWakeWork(context: Context, taskId: String) {
        val workManager = WorkManager.getInstance(context)
        val uniqueNames = listOf(
            wakeWorkName(taskId),
            "bd_retry_$taskId",
            "bd_scheduled_$taskId",
            "bd_dependent_launch_$taskId"
        )
        withContext(Dispatchers.IO) {
            for (name in uniqueNames) {
                runCatching { workManager.cancelUniqueWork(name).result.get() }
            }
        }
    }

    suspend fun cancelWorkManagerByTag(context: Context, tag: String) {
        val workManager = WorkManager.getInstance(context)
        withContext(Dispatchers.IO) {
            runCatching { workManager.cancelAllWorkByTag(tag).result.get() }
                .onFailure {
                    Log.w(BDPlugin.TAG, "Could not cancel WorkManager tag $tag: ${it.message}")
                }
        }
    }

    suspend fun cancelUidtJob(context: Context, taskId: String, platformRef: String?) {
        if (Build.VERSION.SDK_INT < 34) return
        val jobScheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        val explicitId = parseUidtJobId(platformRef)
        if (explicitId != null) {
            runCatching { jobScheduler.cancel(explicitId) }
        }
        // Fallback for legacy pre-v2 UIDT jobs keyed by taskId.hashCode()
        val legacyJob = runCatching { jobScheduler.getPendingJob(taskId.hashCode()) }.getOrNull()
        if (legacyJob != null) {
            val legacyTaskId = legacyJob.extras.getString(TransferWorker.keyTaskId)
                ?: legacyJob.extras.getString(TransferWorker.keyTask)?.let { raw ->
                    runCatching { bdJson.decodeFromString<Task>(raw).taskId }.getOrNull()
                }
            if (legacyTaskId == taskId) {
                runCatching { jobScheduler.cancel(legacyJob.id) }
            }
        }
    }

    fun enqueueDelayedWake(
        context: Context,
        wakeKind: String,
        task: Task,
        generation: Long,
        delayMillis: Long,
        requireWifiForLogicalTask: Boolean = false
    ) {
        val builder = OneTimeWorkRequestBuilder<DelayedWakeWorker>()
            .setInitialDelay(max(0L, delayMillis), TimeUnit.MILLISECONDS)
            .setInputData(
                Data.Builder()
                    .putString(TransferWorker.keyTaskId, task.taskId)
                    .putLong(TransferWorker.keyGeneration, generation)
                    .putString(DelayedWakeWorker.keyWakeKind, wakeKind)
                    .build()
            )
            .addTag(DelayedWakeWorker.TAG_WAKE)
            .addTag("wakeTaskId=${task.taskId}")
            .addTag("wakeGroup=${task.group}")
        if (task.isLogicalTask() && requireWifiForLogicalTask) {
            val constraintsBuilder = Constraints.Builder()
            if (Build.VERSION.SDK_INT >= 28) {
                constraintsBuilder.setRequiredNetworkRequest(
                    wifiNetworkRequest(),
                    NetworkType.UNMETERED
                )
            } else {
                constraintsBuilder.setRequiredNetworkType(NetworkType.UNMETERED)
            }
            builder.setConstraints(constraintsBuilder.build())
        }
        WorkManager.getInstance(context).enqueueUniqueWork(
            wakeWorkName(task.taskId),
            ExistingWorkPolicy.REPLACE,
            builder.build()
        )
    }

    suspend fun dispatchTransfer(
        context: Context,
        task: Task,
        generation: Long,
        notificationConfigJsonString: String?,
        uidtJobId: Int?,
        initialDelayMillis: Long = 0L
    ): Boolean {
        val expedited = task.priority < 5 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
        var actualDelayMillis = initialDelayMillis
        if (actualDelayMillis > 0 && expedited) {
            delay(actualDelayMillis)
            actualDelayMillis = 0L
        }

        val requiresWifi = BDPlugin.taskRequiresWifi(task)
        if (uidtJobId != null && Build.VERSION.SDK_INT >= 34) {
            val jobScheduler =
                context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            val extras = PersistableBundle().apply {
                putString(TransferWorker.keyTaskId, task.taskId)
                putLong(TransferWorker.keyGeneration, generation)
            }
            val builder = JobInfo.Builder(
                uidtJobId,
                ComponentName(context, UIDTJobService::class.java)
            ).setExtras(extras)
                .setRequiresCharging(false)
            if (requiresWifi) {
                builder.setRequiredNetwork(wifiNetworkRequest())
            } else {
                builder.setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            }
            builder.setUserInitiated(true)
            builder.setEstimatedNetworkBytes(10 * 1024 * 1024L, JobInfo.NETWORK_BYTES_UNKNOWN.toLong())
            try {
                val result = jobScheduler.schedule(builder.build())
                if (result == JobScheduler.RESULT_SUCCESS) {
                    Log.i(BDPlugin.TAG, "Scheduled UIDT job $uidtJobId for taskId ${task.taskId} gen $generation")
                    return true
                }
                Log.w(BDPlugin.TAG, "UIDT JobScheduler returned $result for ${task.taskId}, falling back to WorkManager")
            } catch (e: Exception) {
                Log.w(BDPlugin.TAG, "UIDT JobScheduler threw for ${task.taskId}, falling back to WorkManager: $e")
            }
        }

        val data = Data.Builder()
            .putString(TransferWorker.keyTaskId, task.taskId)
            .putLong(TransferWorker.keyGeneration, generation)
            .build()
        val constraintsBuilder = Constraints.Builder()
        if (requiresWifi) {
            if (Build.VERSION.SDK_INT >= 28) {
                constraintsBuilder.setRequiredNetworkRequest(
                    wifiNetworkRequest(),
                    NetworkType.UNMETERED
                )
            } else {
                constraintsBuilder.setRequiredNetworkType(NetworkType.UNMETERED)
            }
        } else {
            constraintsBuilder.setRequiredNetworkType(NetworkType.CONNECTED)
        }
        val constraints = constraintsBuilder.build()

        fun buildRequest(allowExpedited: Boolean): OneTimeWorkRequest {
            val builder = OneTimeWorkRequestBuilder<TransferWorker>()
                .setInputData(data)
                .setConstraints(constraints)
                .addTag(BDPlugin.TAG)
                .addTag("taskId=${task.taskId}")
                .addTag("group=${task.group}")
            if (actualDelayMillis != 0L) {
                builder.setInitialDelay(actualDelayMillis, TimeUnit.MILLISECONDS)
            }
            if (allowExpedited) {
                builder.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            }
            return builder.build()
        }

        val workManager = WorkManager.getInstance(context)
        val operation = try {
            workManager.enqueue(buildRequest(allowExpedited = expedited))
        } catch (e: IllegalStateException) {
            Log.w(BDPlugin.TAG, "Exception scheduling WorkManager job for ${task.taskId}: ${e.message}")
            if (!expedited) return false
            try {
                workManager.enqueue(buildRequest(allowExpedited = false))
            } catch (e2: Exception) {
                Log.e(BDPlugin.TAG, "Fallback WorkManager schedule failed for ${task.taskId}: ${e2.message}")
                return false
            }
        }
        return try {
            withContext(Dispatchers.IO) {
                operation.result.get()
            }
            if (actualDelayMillis != 0L) {
                delay(min(100L, actualDelayMillis))
            }
            true
        } catch (e: Exception) {
            Log.w(BDPlugin.TAG, "Unable to enqueue taskId ${task.taskId} in WorkManager: $e")
            false
        }
    }
}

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
    private val coordinatorMutex = Mutex()

    @Volatile
    internal var clock: () -> Long = System::currentTimeMillis

    @Volatile
    private var isAdvancing = false

    @Volatile
    private var needsReAdvance = false

    private var watchdogJob: Job? = null

    private data class HoldingQueueConfig(
        val active: Boolean,
        val maxConcurrent: Int,
        val maxConcurrentByHost: Int,
        val maxConcurrentByGroup: Int
    )

    @Volatile
    private var cachedHqConfig: HoldingQueueConfig? = null

    private val tasksToReEnqueue = Collections.synchronizedSet(HashSet<Task>())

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

    private fun loadHoldingQueueConfig(context: Context): HoldingQueueConfig {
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
            ensureWatchdogLocked(appContext, store)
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

    private fun ensureWatchdogLocked(context: Context, store: TaskStore) {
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
        val activeIds = ActiveTransferRegistry.activeSlotsSnapshot().keys
        val now = clock()
        var releasedAny = false
        coordinatorMutex.withLock {
            store.inTransaction {
                val runningRows = store.queryTasks(states = setOf(TaskState.running), includeChildren = true)
                for (row in runningRows) {
                    if (row.taskType == "LogicalTask") continue
                    if (row.taskId in activeIds) continue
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

                val again = coordinatorMutex.withLock {
                    if (needsReAdvance || promoted.isNotEmpty()) {
                        // Loop again if new completions or failures freed slots
                        val shouldLoop = needsReAdvance
                        needsReAdvance = false
                        shouldLoop
                    } else {
                        false
                    }
                }
                if (!again) break
            }
        } finally {
            coordinatorMutex.withLock {
                isAdvancing = false
            }
        }
    }

    private suspend fun dispatchPromotedRow(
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
                TransferDispatcher.cancelWorkManagerByTag(context, "taskId=${task.taskId}")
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

    private suspend fun handleDispatchFailure(
        context: Context,
        store: TaskStore,
        expectedRow: StoredTaskRow,
        task: Task
    ) {
        var depPlan = DependencyCompletionPlan()
        var removedRow: StoredTaskRow? = null
        coordinatorMutex.withLock {
            store.inTransaction {
                val now = clock()
                val current = store.getTask(task.taskId) ?: return@inTransaction
                if (current.generation != expectedRow.generation) return@inTransaction
                store.deleteTask(task.taskId)
                removedRow = current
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
            deleteTempFilesForResumeData(context, task, it)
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
            NotificationService.registerEnqueue(
                EnqueueItem(context, task, notifConfig),
                success = false
            )
            NotificationService.createUpdateNotificationWorker(
                context = context,
                taskJson = bdJson.encodeToString(task),
                notificationConfigJson = notifConfig,
                taskStatusOrdinal = TaskStatus.failed.ordinal
            )
        }
        QueueService.cleanupTaskId(task.taskId)
        if (task.options?.hasOnFinishCallback() == true) {
            Callbacks.invokeOnTaskFinishedCallback(context, failUpdate)
        }
        processDependencyPlan(context, depPlan)
        advanceQueue(context)
    }

    /**
     * Handles completion, failure/retry, pause, or cancellation of an executing transfer run.
     */
    suspend fun onTransferFinished(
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
        if ((status.isFinalState() || status == TaskStatus.paused) && tasksToReEnqueue.remove(task)) {
            var reEnqueueResumeData: ResumeData? = null
            var tempResumeToDelete: ResumeData? = null
            var effectiveNotifConfig = notificationConfigJsonString ?: BDPlugin.notificationConfigJsonStrings[task.taskId]
            coordinatorMutex.withLock {
                store.inTransaction {
                    val existing = store.getTask(task.taskId)
                    val matching = existing != null &&
                        (generation == 0L || existing.generation == generation)
                    if (matching && existing != null) {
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
            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
        }
        QueueService.cleanupTaskId(task.taskId)
        if (status.isFinalState() && task.options?.hasOnFinishCallback() == true && statusUpdateToSend != null) {
            Callbacks.invokeOnTaskFinishedCallback(appContext, statusUpdateToSend!!)
        }
        processDependencyPlan(appContext, depPlan)
        advanceQueue(appContext)
        return TransferFinishedOutcome(stale = false, willRetry = false, finalStatus = status)
    }

    /**
     * Wakes up a scheduled or retrying task when [DelayedWakeWorker] fires.
     * No-op if the task was already canceled/paused/replaced (detected via [generation]).
     */
    suspend fun onDelayedWake(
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
                    TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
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
    suspend fun onLegacyDelayedWake(
        context: Context,
        taskId: String,
        wakeKind: String
    ): Boolean = onDelayedWake(context, taskId, generation = 0L, wakeKind = wakeKind)

    /**
     * Cancels all tasks in [taskIds] across dependent, scheduled, queued, retrying, running,
     * paused, and LogicalTask states.
     */
    suspend fun cancel(context: Context, taskIds: Collection<String>): Boolean {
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

    private suspend fun cancelMissingLegacyTask(context: Context, taskId: String): Boolean {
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

    /**
     * Pauses a single task following exact state precedence across LogicalTask, dependent,
     * scheduled, retrying (rejected), queued, and running.
     */
    suspend fun pause(context: Context, taskId: String): Boolean {
        val appContext = context.applicationContext
        if (LogicalTaskManager.hasTask(appContext, taskId)) {
            return LogicalTaskManager.pause(appContext, taskId)
        }
        val store = TaskStoreProvider.getInstance(appContext)

        var handled = false
        var result = false
        var pausedTransitionRow: StoredTaskRow? = null
        var pausedTransitionTask: Task? = null
        var fromState: TaskState? = null
        var isRunningPause = false

        coordinatorMutex.withLock {
            store.inTransaction {
                val now = clock()
                val row = store.getTask(taskId) ?: return@inTransaction
                fromState = row.state
                when (row.state) {
                    TaskState.retrying -> {
                        handled = true
                        result = false
                    }
                    TaskState.dependent, TaskState.scheduled, TaskState.queued -> {
                        handled = true
                        val task = runCatching { bdJson.decodeFromString<Task>(row.taskJson) }
                            .getOrNull()
                        if (task == null) {
                            store.deleteTask(taskId)
                            result = false
                            return@inTransaction
                        }
                        if (task.isLogicalTask() || !task.allowPause || !task.isDownloadTask() || task.post != null) {
                            result = false
                            return@inTransaction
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
                        pausedTransitionRow = newRow
                        pausedTransitionTask = task
                        result = true
                    }
                    TaskState.running -> {
                        handled = true
                        ActiveTransferRegistry.markPendingPause(taskId, row.generation)
                        isRunningPause = true
                        result = true
                    }
                    TaskState.paused, TaskState.failedResumable -> {
                        handled = false
                    }
                }
            }
        }

        if (isRunningPause) {
            return true
        }

        if (result && pausedTransitionTask != null && pausedTransitionRow != null) {
            val task = pausedTransitionTask!!
            val row = pausedTransitionRow!!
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
                    NotificationService.createUpdateNotificationWorker(
                        context = appContext,
                        taskJson = row.taskJson,
                        notificationConfigJson = notifJson,
                        taskStatusOrdinal = TaskStatus.paused.ordinal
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
    suspend fun resume(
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
    suspend fun reset(context: Context, group: String): Int {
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
        return counter
    }

    suspend fun allTasks(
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

    fun pausedTasks(context: Context, group: String?): List<Task> {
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

    suspend fun taskForId(context: Context, taskId: String): Task? {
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

    suspend fun isTaskActive(context: Context, taskId: String): Boolean {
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

    fun hasResumeData(context: Context, taskId: String): Boolean {
        val row = TaskStoreProvider.getInstance(context.applicationContext).getTask(taskId) ?: return false
        return row.resumeDataJson != null
    }

    fun getResumeData(context: Context, taskId: String): ResumeData? {
        val row = TaskStoreProvider.getInstance(context.applicationContext).getTask(taskId) ?: return null
        return decodeResumeData(row.resumeDataJson)
    }

    suspend fun putResumeData(context: Context, resumeData: ResumeData) {
        val appContext = context.applicationContext
        val store = TaskStoreProvider.getInstance(appContext)
        val encoded = bdJson.encodeToString(resumeData)
        coordinatorMutex.withLock {
            store.inTransaction {
                val now = clock()
                val existing = store.getTask(resumeData.task.taskId)
                if (existing != null) {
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

    suspend fun deleteResumeData(context: Context, taskId: String): Boolean {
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

    suspend fun clearAllResumeData(context: Context): Int {
        val appContext = context.applicationContext
        val store = TaskStoreProvider.getInstance(appContext)
        return coordinatorMutex.withLock {
            store.clearAllResumeData()
        }
    }

    suspend fun deletePausedAndResumeData(context: Context, taskId: String) {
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

    fun markForReEnqueue(tasks: Collection<Task>) {
        tasksToReEnqueue.addAll(tasks)
    }

    fun isPendingReEnqueue(task: Task): Boolean = tasksToReEnqueue.contains(task)

    fun removeFromReEnqueue(task: Task): Boolean = tasksToReEnqueue.remove(task)

    fun hasPendingReEnqueues(): Boolean = tasksToReEnqueue.isNotEmpty()

    fun clearReEnqueues(): List<String> = synchronized(tasksToReEnqueue) {
        tasksToReEnqueue.map { it.taskId }.also { tasksToReEnqueue.clear() }
    }

    /**
     * External status-update entry point (used by [TaskRunner.processStatusUpdate] and
     * [LogicalTaskManager]). Handles sub-task interception, paused/terminal TaskStore bookkeeping,
     * `onTaskFinishedCallback`, and downstream dependency release for non-WorkManager tasks such as
     * parent `LogicalTask`s.
     */
    suspend fun emitStatusUpdate(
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

    private suspend fun emitStatusOnly(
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

    suspend fun emitProgressUpdate(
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

    internal suspend fun processDependencyPlan(context: Context, plan: DependencyCompletionPlan) {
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
                            val nextGen = depRow.generation + 1L
                            val row = depRow.copy(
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
                    }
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
                            val nextGen = depRow.generation + 1L
                            val row = depRow.copy(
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
                    }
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
                    coordinatorMutex.withLock {
                        store.inTransaction {
                            val nextGen = depRow.generation + 1L
                            val queuedRow = depRow.copy(
                                state = TaskState.queued,
                                generation = nextGen,
                                depRequiresStatus = null,
                                depMatchedAny = false,
                                updatedAtMs = now
                            )
                            store.upsertTask(queuedRow)
                            store.removeAllDependenciesForTask(task.taskId)
                        }
                        ensureWatchdogLocked(appContext, store)
                    }
                    NotificationService.registerEnqueue(
                        EnqueueItem(appContext, task, notifConfig),
                        success = true
                    )
                    advanceQueue(appContext)
                } else {
                    val runningRow = coordinatorMutex.withLock {
                        store.inTransaction {
                            val nextGen = depRow.generation + 1L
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
                            val rRow = depRow.copy(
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
                    }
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
                            TransferDispatcher.cancelWorkManagerByTag(appContext, "taskId=${task.taskId}")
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

    private suspend fun emitCanceledForRows(context: Context, rows: List<StoredTaskRow>) {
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

    private suspend fun emitFailureAfterExternalEnqueueError(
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
            NotificationService.createUpdateNotificationWorker(
                context = context,
                taskJson = bdJson.encodeToString(task),
                notificationConfigJson = notifConfig,
                taskStatusOrdinal = TaskStatus.failed.ordinal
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

    private fun updateNotificationOnExternalCancel(
        context: Context,
        task: Task,
        notificationConfigJsonString: String?,
        wasRunning: Boolean
    ) {
        val groupNotification = NotificationService.groupNotificationWithTaskId(task.taskId)
        if (groupNotification != null) {
            NotificationService.createUpdateNotificationWorker(
                context = context,
                taskJson = bdJson.encodeToString(task),
                notificationConfigJson = bdJson.encodeToString(groupNotification.notificationConfig),
                taskStatusOrdinal = TaskStatus.canceled.ordinal
            )
            return
        }
        if (notificationConfigJsonString != null && !wasRunning) {
            NotificationService.createUpdateNotificationWorker(
                context = context,
                taskJson = bdJson.encodeToString(task),
                notificationConfigJson = notificationConfigJsonString,
                taskStatusOrdinal = TaskStatus.canceled.ordinal
            )
            return
        }
        NotificationManagerCompat.from(context).cancel(task.taskId.hashCode())
    }

    private suspend fun postStatusUpdate(
        store: TaskStore,
        task: Task,
        update: TaskStatusUpdate,
        persistIfFinal: Boolean
    ) {
        if (!task.providesStatusUpdates()) return
        val statusUpdateJson = bdJson.encodeToString(update)
        if (persistIfFinal) {
            store.putUndeliveredEvent(
                TaskStoreConstants.EVENT_TYPE_STATUS,
                task.taskId,
                statusUpdateJson,
                clock()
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
                        clock()
                    )
                },
                onSuccess = if (persistIfFinal) {
                    {
                        store.deleteUndeliveredEvent(
                            TaskStoreConstants.EVENT_TYPE_STATUS,
                            task.taskId
                        )
                    }
                } else {
                    null
                }
            )
        )
    }

    private fun buildStatusUpdate(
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

    private fun decodeResumeData(raw: String?): ResumeData? {
        if (raw == null) return null
        return runCatching { bdJson.decodeFromString<ResumeData>(raw) }.getOrNull()
    }

    /**
     * Deletes local temp files referenced by [resumeData], including chunk temp files when [task]
     * is a `ParallelDownloadTask`.
     */
    fun deleteTempFilesForResumeData(
        context: Context,
        task: Task,
        resumeData: ResumeData?
    ) {
        if (resumeData == null) return
        if (task.taskType == "ParallelDownloadTask") {
            val chunks = runCatching { bdJson.decodeFromString<List<Chunk>>(resumeData.data) }
                .getOrNull()
            if (chunks != null) {
                for (chunk in chunks) {
                    runCatching {
                        val file = File(chunk.task.filePath(context))
                        if (file.exists()) file.delete()
                    }
                }
            }
        } else if (resumeData.data.isNotEmpty()) {
            runCatching {
                val file = File(resumeData.data)
                if (file.exists()) file.delete()
            }
        }
    }
}
