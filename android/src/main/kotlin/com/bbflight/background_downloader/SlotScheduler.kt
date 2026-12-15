package com.bbflight.background_downloader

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
