package com.bbflight.background_downloader

import java.util.concurrent.atomic.AtomicInteger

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
        val requiredOrdinal = task.options.startAfterRequires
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
