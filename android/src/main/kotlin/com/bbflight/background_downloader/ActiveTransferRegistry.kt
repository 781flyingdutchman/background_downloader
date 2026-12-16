package com.bbflight.background_downloader

import java.util.concurrent.ConcurrentHashMap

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
        return entries.compute(RunKey(taskId, generation)) { _, existing ->
            if (existing != null) {
                existing.pauseRequested = existing.pauseRequested || shouldPause
                existing
            } else {
                ActiveTransferEntry(
                    taskId = taskId,
                    generation = generation,
                    host = host,
                    group = group,
                    isUidt = isUidt,
                    pauseRequested = shouldPause
                )
            }
        }!!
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

    fun activeTaskIds(): Set<String> = entries.values.mapTo(HashSet()) { it.taskId }

    fun activeSlotsSnapshot(): Map<String, Pair<String, String>> {
        val snapshot = HashMap<String, Pair<String, String>>()
        for (entry in entries.values) {
            if (entry.group == TaskRunner.chunkGroup) continue
            snapshot[entry.taskId] = entry.host to entry.group
        }
        return snapshot
    }

    fun clear() {
        entries.clear()
        pendingPauseGenerations.clear()
    }
}
