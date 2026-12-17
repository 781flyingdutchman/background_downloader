package com.bbflight.background_downloader

/**
 * Pure-Kotlin in-memory implementation of [TaskStore] for fast JVM unit testing without Robolectric.
 */
internal class InMemoryTaskStore : TaskStore {
    private val lock = Any()
    private val tasks = LinkedHashMap<String, StoredTaskRow>()
    private val dependencies = LinkedHashMap<String, LinkedHashSet<String>>()
    private val recentCompletions = LinkedHashMap<String, RecentCompletionRow>()
    private val undeliveredEvents = LinkedHashMap<String, LinkedHashMap<String, String>>()
    private val undeliveredEventTimestamps = LinkedHashMap<String, LinkedHashMap<String, Long>>()
    private val notificationTaps = LinkedHashMap<Int, StoredNotificationTapRow>()
    private val settings = LinkedHashMap<String, String>()
    private val taskRecords = LinkedHashMap<String, StoredTaskRecordRow>()
    private var txDepth = 0

    override fun <T> inTransaction(block: () -> T): T = synchronized(lock) {
        if (txDepth > 0) {
            return block()
        }
        val tasksSnapshot = LinkedHashMap(tasks)
        val depsSnapshot = dependencies.mapValuesTo(LinkedHashMap()) { LinkedHashSet(it.value) }
        val recentSnapshot = LinkedHashMap(recentCompletions)
        val eventsSnapshot = undeliveredEvents.mapValuesTo(LinkedHashMap()) { LinkedHashMap(it.value) }
        val tapsSnapshot = LinkedHashMap(notificationTaps)
        val settingsSnapshot = LinkedHashMap(settings)
        val recordsSnapshot = LinkedHashMap(taskRecords)
        txDepth++
        try {
            block()
        } catch (t: Throwable) {
            tasks.clear(); tasks.putAll(tasksSnapshot)
            dependencies.clear(); dependencies.putAll(depsSnapshot)
            recentCompletions.clear(); recentCompletions.putAll(recentSnapshot)
            undeliveredEvents.clear(); undeliveredEvents.putAll(eventsSnapshot)
            notificationTaps.clear(); notificationTaps.putAll(tapsSnapshot)
            settings.clear(); settings.putAll(settingsSnapshot)
            taskRecords.clear(); taskRecords.putAll(recordsSnapshot)
            throw t
        } finally {
            txDepth--
        }
    }

    override fun upsertTask(row: StoredTaskRow): Unit = synchronized(lock) {
        tasks[row.taskId] = row
    }

    override fun getTask(taskId: String): StoredTaskRow? = synchronized(lock) { tasks[taskId] }

    override fun hasTask(taskId: String): Boolean = synchronized(lock) { tasks.containsKey(taskId) }

    override fun queryTasks(
        group: String?,
        states: Set<TaskState>?,
        includeChildren: Boolean,
        parentTaskId: String?
    ): List<StoredTaskRow> = synchronized(lock) {
        if (states != null && states.isEmpty()) return emptyList()
        tasks.values.filter { row ->
            (group == null || row.group == group) &&
                (states == null || row.state in states) &&
                (if (parentTaskId != null) row.parentTaskId == parentTaskId
                else (includeChildren || row.parentTaskId == null))
        }.sortedWith(compareBy({ it.priority }, { it.creationTime }, { it.taskId }))
    }

    override fun queryQueuedMeta(): List<QueuedTaskMeta> = synchronized(lock) {
        tasks.values
            .filter { it.state == TaskState.queued }
            .sortedWith(compareBy({ it.priority }, { it.creationTime }, { it.taskId }))
            .map {
                QueuedTaskMeta(
                    taskId = it.taskId,
                    priority = it.priority,
                    creationTime = it.creationTime,
                    host = it.host,
                    group = it.group
                )
            }
    }

    override fun countTasks(state: TaskState?): Int = synchronized(lock) {
        if (state == null) tasks.size else tasks.values.count { it.state == state }
    }

    override fun transitionTask(
        taskId: String,
        expectedState: TaskState?,
        expectedGeneration: Long?,
        transform: (StoredTaskRow) -> StoredTaskRow
    ): StoredTaskRow? = inTransaction {
        val existing = tasks[taskId] ?: return@inTransaction null
        if (expectedState != null && existing.state != expectedState) return@inTransaction null
        if (expectedGeneration != null && existing.generation != expectedGeneration) return@inTransaction null
        val updated = transform(existing)
        tasks[taskId] = updated
        updated
    }

    override fun deleteTask(taskId: String): StoredTaskRow? = synchronized(lock) {
        dependencies.remove(taskId)
        tasks.remove(taskId)
    }

    override fun deleteTasksByIds(
        taskIds: Collection<String>,
        states: Set<TaskState>?
    ): List<StoredTaskRow> = inTransaction {
        if (taskIds.isEmpty() || (states != null && states.isEmpty())) return@inTransaction emptyList()
        val removed = ArrayList<StoredTaskRow>()
        for (id in taskIds.distinct()) {
            val row = tasks[id] ?: continue
            if (states == null || row.state in states) {
                tasks.remove(id)
                dependencies.remove(id)
                removed.add(row)
            }
        }
        removed
    }

    override fun deleteTasksByGroup(
        group: String,
        states: Set<TaskState>?,
        includeChildren: Boolean
    ): List<StoredTaskRow> = inTransaction {
        if (states != null && states.isEmpty()) return@inTransaction emptyList()
        val matching = tasks.values.filter { row ->
            row.group == group &&
                (states == null || row.state in states) &&
                (includeChildren || row.parentTaskId == null)
        }.sortedWith(compareBy({ it.priority }, { it.creationTime }, { it.taskId }))
        for (row in matching) {
            tasks.remove(row.taskId)
            dependencies.remove(row.taskId)
        }
        matching
    }

    override fun clearAllResumeData(): Int = inTransaction {
        val now = System.currentTimeMillis()
        var affected = 0
        val toRemove = tasks.values.filter { it.state == TaskState.failedResumable }.map { it.taskId }
        for (id in toRemove) {
            tasks.remove(id)
            dependencies.remove(id)
            affected++
        }
        for ((id, row) in tasks.entries.toList()) {
            if (row.resumeDataJson != null) {
                tasks[id] = row.copy(resumeDataJson = null, canResume = false, updatedAtMs = now)
                affected++
            }
        }
        affected
    }

    override fun allocateUidtJobId(): Int = inTransaction {
        val current = settings[TaskStoreConstants.SETTING_NEXT_UIDT_JOB_ID]?.toIntOrNull() ?: 100_000
        val allocated = if (current < 100_000 || current >= Int.MAX_VALUE - 1) 100_000 else current
        val next = if (allocated >= Int.MAX_VALUE - 1) 100_000 else allocated + 1
        settings[TaskStoreConstants.SETTING_NEXT_UIDT_JOB_ID] = next.toString()
        allocated
    }

    override fun setDependencies(taskId: String, dependsOnIds: Collection<String>): Unit =
        inTransaction {
            val set = LinkedHashSet<String>()
            for (depId in dependsOnIds) {
                if (depId.isNotEmpty()) set.add(depId)
            }
            if (set.isEmpty()) {
                dependencies.remove(taskId)
            } else {
                dependencies[taskId] = set
            }
        }

    override fun getDependencies(taskId: String): List<String> = synchronized(lock) {
        dependencies[taskId]?.toList() ?: emptyList()
    }

    override fun removeDependency(taskId: String, dependsOnId: String): Unit = synchronized(lock) {
        dependencies[taskId]?.remove(dependsOnId)
        if (dependencies[taskId]?.isEmpty() == true) {
            dependencies.remove(taskId)
        }
    }

    override fun removeAllDependenciesForTask(taskId: String) {
        synchronized(lock) {
            dependencies.remove(taskId)
        }
    }

    override fun findDependentTaskIds(dependsOnId: String): List<String> = synchronized(lock) {
        dependencies.entries.filter { dependsOnId in it.value }.map { it.key }
    }

    override fun hasDependencyCycle(taskId: String, dependsOnIds: Collection<String>): Boolean =
        synchronized(lock) {
            val visited = HashSet<String>()
            val stack = ArrayDeque(dependsOnIds)
            while (stack.isNotEmpty()) {
                val current = stack.removeLast()
                if (current == taskId) return@synchronized true
                if (!visited.add(current)) continue
                dependencies[current]?.let { stack.addAll(it) }
            }
            false
        }

    override fun putRecentCompletion(row: RecentCompletionRow): Unit = synchronized(lock) {
        recentCompletions[row.taskId] = row
    }

    override fun getRecentCompletion(taskId: String, minFinishedAtMs: Long): RecentCompletionRow? =
        synchronized(lock) {
            recentCompletions[taskId]?.takeIf { it.finishedAtMs >= minFinishedAtMs }
        }

    override fun pruneRecentCompletions(beforeMs: Long): Int = synchronized(lock) {
        val toRemove = recentCompletions.values.filter { it.finishedAtMs < beforeMs }.map { it.taskId }
        toRemove.forEach { recentCompletions.remove(it) }
        toRemove.size
    }

    override fun clearRecentCompletions(): Unit = synchronized(lock) {
        recentCompletions.clear()
    }

    override fun putUndeliveredEvent(
        eventType: String,
        taskId: String,
        payload: String,
        updatedAtMs: Long
    ): Unit = synchronized(lock) {
        undeliveredEvents.getOrPut(eventType) { LinkedHashMap() }[taskId] = payload
        undeliveredEventTimestamps.getOrPut(eventType) { LinkedHashMap() }[taskId] = updatedAtMs
    }

    override fun popAllUndeliveredEvents(eventType: String): Map<String, String> = synchronized(lock) {
        undeliveredEventTimestamps.remove(eventType)
        undeliveredEvents.remove(eventType) ?: emptyMap()
    }

    override fun deleteUndeliveredEvent(
        eventType: String,
        taskId: String,
        maxUpdatedAtMs: Long?
    ): Boolean =
        synchronized(lock) {
            if (maxUpdatedAtMs != null) {
                val ts = undeliveredEventTimestamps[eventType]?.get(taskId)
                if (ts != null && ts > maxUpdatedAtMs) {
                    return@synchronized false
                }
            }
            undeliveredEventTimestamps[eventType]?.remove(taskId)
            undeliveredEvents[eventType]?.remove(taskId) != null
        }

    override fun putNotificationTap(row: StoredNotificationTapRow): Unit = synchronized(lock) {
        notificationTaps[row.notificationId] = row
    }

    override fun getNotificationTap(notificationId: Int): StoredNotificationTapRow? =
        synchronized(lock) { notificationTaps[notificationId] }

    override fun getAllNotificationTaps(): List<StoredNotificationTapRow> = synchronized(lock) {
        notificationTaps.values.toList()
    }

    override fun countNotificationTaps(): Int = synchronized(lock) {
        notificationTaps.size
    }

    override fun deleteNotificationTap(notificationId: Int): Boolean = synchronized(lock) {
        notificationTaps.remove(notificationId) != null
    }

    override fun putSetting(key: String, value: String, updatedAtMs: Long): Unit =
        synchronized(lock) { settings[key] = value }

    override fun getSetting(key: String): String? = synchronized(lock) { settings[key] }

    override fun deleteSetting(key: String): Boolean = synchronized(lock) {
        settings.remove(key) != null
    }

    override fun upsertTaskRecord(row: StoredTaskRecordRow): Unit = synchronized(lock) {
        taskRecords[row.taskId] = row
    }

    override fun getTaskRecord(taskId: String): StoredTaskRecordRow? = synchronized(lock) {
        taskRecords[taskId]
    }

    override fun queryTaskRecords(group: String?, statusOrdinal: Int?): List<StoredTaskRecordRow> =
        synchronized(lock) {
            taskRecords.values.filter { row ->
                (group == null || row.group == group) &&
                    (statusOrdinal == null || row.statusOrdinal == statusOrdinal)
            }.sortedWith(compareByDescending<StoredTaskRecordRow> { it.creationTime }.thenBy { it.taskId })
        }

    override fun deleteTaskRecord(taskId: String): Boolean = synchronized(lock) {
        taskRecords.remove(taskId) != null
    }

    override fun deleteTaskRecordsByIds(taskIds: Collection<String>): Int = inTransaction {
        var count = 0
        for (id in taskIds.distinct()) {
            if (taskRecords.remove(id) != null) count++
        }
        count
    }

    override fun deleteAllTaskRecords(group: String?): Int = synchronized(lock) {
        if (group == null) {
            val size = taskRecords.size
            taskRecords.clear()
            size
        } else {
            val toRemove = taskRecords.values.filter { it.group == group }.map { it.taskId }
            toRemove.forEach { taskRecords.remove(it) }
            toRemove.size
        }
    }

    override fun pruneTaskRecords(maxAgeBeforeMs: Long?, maxCount: Int?): Int = inTransaction {
        if (maxAgeBeforeMs == null && maxCount == null) return@inTransaction 0
        var deleted = 0
        if (maxAgeBeforeMs != null) {
            val expired = taskRecords.values.filter { it.creationTime < maxAgeBeforeMs }.map { it.taskId }
            expired.forEach { taskRecords.remove(it) }
            deleted += expired.size
        }
        if (maxCount != null) {
            if (maxCount <= 0) {
                deleted += taskRecords.size
                taskRecords.clear()
            } else if (taskRecords.size > maxCount) {
                val ordered = taskRecords.values.sortedWith(
                    compareByDescending<StoredTaskRecordRow> { it.creationTime }.thenBy { it.taskId }
                )
                val overflow = ordered.drop(maxCount)
                overflow.forEach { taskRecords.remove(it.taskId) }
                deleted += overflow.size
            }
        }
        deleted
    }
}
