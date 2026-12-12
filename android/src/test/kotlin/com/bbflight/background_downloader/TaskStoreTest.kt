package com.bbflight.background_downloader

import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TaskStoreTest {

    private class FakeKeyValueStore : KeyValueStore {
        private val namespaces = HashMap<String, LinkedHashMap<String, String>>()

        override fun put(namespace: String, key: String, payload: String) {
            namespaces.getOrPut(namespace) { LinkedHashMap() }[key] = payload
        }

        override fun get(namespace: String, key: String): String? =
            namespaces[namespace]?.get(key)

        override fun contains(namespace: String, key: String): Boolean =
            namespaces[namespace]?.containsKey(key) == true

        override fun getAll(namespace: String): Map<String, String> =
            namespaces[namespace]?.toMap() ?: emptyMap()

        override fun keys(namespace: String): Set<String> =
            namespaces[namespace]?.keys?.toSet() ?: emptySet()

        override fun count(namespace: String): Int =
            namespaces[namespace]?.size ?: 0

        override fun delete(namespace: String, key: String): Boolean =
            namespaces[namespace]?.remove(key) != null

        override fun clear(namespace: String) {
            namespaces.remove(namespace)
        }

        override fun popAll(namespace: String): Map<String, String> {
            val all = getAll(namespace)
            clear(namespace)
            return all
        }

        override fun putAndDelete(
            putNamespace: String,
            putKey: String,
            putPayload: String,
            deleteNamespace: String,
            deleteKey: String
        ) {
            put(putNamespace, putKey, putPayload)
            delete(deleteNamespace, deleteKey)
        }
    }

    private class SimpleHoldingQueueStore : HoldingQueueStore {
        private val items = LinkedHashMap<String, StoredHoldingQueueItem>()
        private val comparator = compareBy<StoredHoldingQueueItem>(
            { it.priority },
            { it.creationTime },
            { it.taskId }
        )

        override fun put(item: StoredHoldingQueueItem): Boolean {
            val existed = items.containsKey(item.taskId)
            items[item.taskId] = item
            return existed
        }

        override fun contains(taskId: String): Boolean = items.containsKey(taskId)

        override fun peekMetaOrdered(): List<HoldingQueueItemMeta> =
            items.values.sortedWith(comparator).map {
                HoldingQueueItemMeta(it.taskId, it.priority, it.creationTime, it.host, it.group)
            }

        override fun get(taskId: String): StoredHoldingQueueItem? = items[taskId]

        override fun getByGroup(group: String?): List<StoredHoldingQueueItem> =
            items.values.filter { group == null || it.group == group }.sortedWith(comparator)

        override fun delete(taskId: String): Boolean = items.remove(taskId) != null

        override fun deleteAll(taskIds: Collection<String>): List<StoredHoldingQueueItem> =
            taskIds.mapNotNull { items.remove(it) }

        override fun deleteByGroup(group: String): List<StoredHoldingQueueItem> {
            val matching = items.values.filter { it.group == group }.sortedWith(comparator)
            matching.forEach { items.remove(it.taskId) }
            return matching
        }

        override fun drainAll(): List<StoredHoldingQueueItem> {
            val all = items.values.sortedWith(comparator)
            items.clear()
            return all
        }

        override fun count(): Int = items.size

        override fun close() = Unit
    }

    private fun makeTask(
        id: String,
        group: String = "default",
        priority: Int = 5,
        creationTime: Long = 1000L,
        parentTaskId: String? = null,
        taskType: String = "DownloadTask",
        protocol: String? = null,
        allowPause: Boolean = false
    ): Task = Task(
        taskId = id,
        url = "https://example.com/$id",
        filename = "$id.bin",
        headers = mapOf("X-Test" to "1"),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = group,
        updates = Updates.statusAndProgress,
        allowPause = allowPause,
        priority = priority,
        creationTime = creationTime,
        options = if (parentTaskId != null) {
            TaskOptions(subTaskOptions = SubTaskOptions(parentTaskId = parentTaskId, progressWeight = 0.5))
        } else {
            null
        },
        taskType = taskType,
        protocol = protocol
    )

    private fun makeRow(
        taskId: String,
        group: String = "default",
        state: TaskState = TaskState.queued,
        priority: Int = 5,
        creationTime: Long = 1000L,
        parentTaskId: String? = null,
        generation: Long = 1L
    ): StoredTaskRow = StoredTaskRow(
        taskId = taskId,
        group = group,
        host = "example.com",
        taskType = "DownloadTask",
        parentTaskId = parentTaskId,
        priority = priority,
        creationTime = creationTime,
        state = state,
        generation = generation,
        taskJson = bdJson.encodeToString(
            makeTask(taskId, group = group, priority = priority, creationTime = creationTime, parentTaskId = parentTaskId)
        ),
        createdAtMs = creationTime,
        updatedAtMs = creationTime
    )

    @Test
    fun taskCrudOrderingFilteringAndChildren() {
        val store = InMemoryTaskStore()
        store.upsertTask(makeRow("b", group = "g1", state = TaskState.queued, priority = 5, creationTime = 200))
        store.upsertTask(makeRow("a", group = "g1", state = TaskState.queued, priority = 1, creationTime = 300))
        store.upsertTask(makeRow("c", group = "g2", state = TaskState.running, priority = 0, creationTime = 100))
        store.upsertTask(makeRow("child1", group = "g1", state = TaskState.running, priority = 0, creationTime = 50, parentTaskId = "a"))

        assertTrue(store.hasTask("a"))
        assertFalse(store.hasTask("missing"))
        assertEquals(4, store.countTasks())
        assertEquals(2, store.countTasks(TaskState.queued))

        // Queued meta ordered by priority ASC, creationTime ASC, taskId ASC
        assertEquals(listOf("a", "b"), store.queryQueuedMeta().map { it.taskId })

        // Top-level excludes child1 by default
        assertEquals(listOf("c", "a", "b"), store.queryTasks().map { it.taskId })
        assertEquals(listOf("child1", "c", "a", "b"), store.queryTasks(includeChildren = true).map { it.taskId })
        assertEquals(listOf("child1"), store.queryTasks(parentTaskId = "a").map { it.taskId })
        assertEquals(listOf("a", "b"), store.queryTasks(group = "g1", states = setOf(TaskState.queued)).map { it.taskId })

        // Delete by group excluding children leaves child1 untouched
        val deletedG1 = store.deleteTasksByGroup("g1", includeChildren = false)
        assertEquals(setOf("a", "b"), deletedG1.map { it.taskId }.toSet())
        assertTrue(store.hasTask("child1"))

        val deletedIds = store.deleteTasksByIds(listOf("child1", "c", "missing"))
        assertEquals(2, deletedIds.size)
        assertEquals(0, store.countTasks())
    }

    @Test
    fun transitionTaskEnforcesStateAndGeneration() {
        val store = InMemoryTaskStore()
        store.upsertTask(makeRow("t1", state = TaskState.queued, generation = 1L))

        // Wrong expected state fails
        assertNull(
            store.transitionTask("t1", expectedState = TaskState.running, expectedGeneration = 1L) {
                it.copy(state = TaskState.paused)
            }
        )
        // Wrong expected generation fails
        assertNull(
            store.transitionTask("t1", expectedState = TaskState.queued, expectedGeneration = 2L) {
                it.copy(state = TaskState.running)
            }
        )
        // Matching state and generation succeeds
        val transitioned = store.transitionTask("t1", expectedState = TaskState.queued, expectedGeneration = 1L) {
            it.copy(state = TaskState.running, generation = it.generation + 1)
        }
        assertNotNull(transitioned)
        assertEquals(TaskState.running, transitioned?.state)
        assertEquals(2L, transitioned?.generation)
        assertEquals(TaskState.running, store.getTask("t1")?.state)
    }

    @Test
    fun transactionRollsBackAcrossAllTablesOnException() {
        val store = InMemoryTaskStore()
        store.upsertTask(makeRow("existing", state = TaskState.queued))
        store.putSetting("k", "before", 100L)

        var threw = false
        try {
            store.inTransaction {
                store.upsertTask(makeRow("new-task", state = TaskState.running))
                store.deleteTask("existing")
                store.setDependencies("new-task", listOf("dep1"))
                store.putSetting("k", "after", 200L)
                store.upsertTaskRecord(
                    StoredTaskRecordRow("rec1", "default", 2, 1.0, 100L, 100L, "{}", 200L)
                )
                throw IllegalStateException("boom")
            }
        } catch (_: IllegalStateException) {
            threw = true
        }

        assertTrue(threw)
        assertTrue(store.hasTask("existing"))
        assertFalse(store.hasTask("new-task"))
        assertTrue(store.getDependencies("new-task").isEmpty())
        assertEquals("before", store.getSetting("k"))
        assertNull(store.getTaskRecord("rec1"))
    }

    @Test
    fun dependenciesFanOutAndCycleDetection() {
        val store = InMemoryTaskStore()
        store.setDependencies("b", listOf("a", "", "a"))
        store.setDependencies("c", listOf("b"))

        assertEquals(listOf("a"), store.getDependencies("b"))
        assertEquals(listOf("b"), store.findDependentTaskIds("a"))
        assertEquals(listOf("c"), store.findDependentTaskIds("b"))

        assertTrue(store.hasDependencyCycle("a", listOf("c")))
        assertTrue(store.hasDependencyCycle("b", listOf("b")))
        assertFalse(store.hasDependencyCycle("d", listOf("c")))

        store.removeDependency("b", "a")
        assertTrue(store.getDependencies("b").isEmpty())
        store.removeAllDependenciesForTask("c")
        assertTrue(store.findDependentTaskIds("b").isEmpty())
    }

    @Test
    fun recentCompletionsEventsTapsSettingsAndTaskRecords() {
        val store = InMemoryTaskStore()

        // Recent completions
        store.putRecentCompletion(RecentCompletionRow("old", TaskStatus.complete.ordinal, 1000L))
        store.putRecentCompletion(RecentCompletionRow("fresh", TaskStatus.failed.ordinal, 5000L))
        assertNull(store.getRecentCompletion("old", minFinishedAtMs = 2000L))
        assertNotNull(store.getRecentCompletion("fresh", minFinishedAtMs = 2000L))
        assertEquals(1, store.pruneRecentCompletions(beforeMs = 2000L))
        store.clearRecentCompletions()
        assertNull(store.getRecentCompletion("fresh", minFinishedAtMs = 0L))

        // Undelivered events
        store.putUndeliveredEvent(TaskStoreConstants.EVENT_TYPE_STATUS, "t1", "{\"s\":1}", 100L)
        store.putUndeliveredEvent(TaskStoreConstants.EVENT_TYPE_STATUS, "t2", "{\"s\":2}", 200L)
        store.putUndeliveredEvent(TaskStoreConstants.EVENT_TYPE_PROGRESS, "t1", "{\"p\":0.5}", 150L)
        assertTrue(store.deleteUndeliveredEvent(TaskStoreConstants.EVENT_TYPE_STATUS, "t2"))
        assertEquals(mapOf("t1" to "{\"s\":1}"), store.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_STATUS))
        assertTrue(store.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_STATUS).isEmpty())
        assertEquals(mapOf("t1" to "{\"p\":0.5}"), store.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_PROGRESS))

        // Notification taps & settings
        store.putNotificationTap(StoredNotificationTapRow(42, "tok42", "{}", "{\"a\":1}", 1, 300L))
        assertEquals("tok42", store.getNotificationTap(42)?.token)
        assertEquals(1, store.getAllNotificationTaps().size)
        assertTrue(store.deleteNotificationTap(42))
        assertNull(store.getNotificationTap(42))

        store.putSetting("wifi", "1", 10L)
        assertEquals("1", store.getSetting("wifi"))
        assertTrue(store.deleteSetting("wifi"))
        assertNull(store.getSetting("wifi"))

        // Task records CRUD & prune
        store.upsertTaskRecord(StoredTaskRecordRow("r1", "g1", TaskStatus.complete.ordinal, 1.0, 10, 1000, "{1}", 10))
        store.upsertTaskRecord(StoredTaskRecordRow("r2", "g1", TaskStatus.running.ordinal, 0.5, 20, 2000, "{2}", 20))
        store.upsertTaskRecord(StoredTaskRecordRow("r3", "g2", TaskStatus.complete.ordinal, 1.0, 30, 3000, "{3}", 30))
        assertEquals(listOf("r3", "r2", "r1"), store.queryTaskRecords().map { it.taskId })
        assertEquals(listOf("r2", "r1"), store.queryTaskRecords(group = "g1").map { it.taskId })
        assertEquals(listOf("r3", "r1"), store.queryTaskRecords(statusOrdinal = TaskStatus.complete.ordinal).map { it.taskId })
        // Prune age < 1500 removes r1; maxCount = 1 keeps newest (r3) and removes r2
        assertEquals(2, store.pruneTaskRecords(maxAgeBeforeMs = 1500, maxCount = 1))
        assertEquals(listOf("r3"), store.queryTaskRecords().map { it.taskId })
        assertEquals(1, store.deleteTaskRecordsByIds(listOf("r3", "missing")))
        assertTrue(store.queryTaskRecords().isEmpty())
    }

    @Test
    fun migratorImportsAllV1NamespacesIsolatesCorruptRowsAndIsIdempotent() {
        val kv = FakeKeyValueStore()
        val hq = SimpleHoldingQueueStore()
        val taskStore = InMemoryTaskStore()

        // 1. LogicalTask (also present in paused_tasks -> logical_tasks must win)
        val logicalTask = makeTask("log-1", group = "hls", taskType = "LogicalTask", protocol = "hls")
        val logicalRecord = LogicalTaskRecord(
            task = logicalTask,
            workingDirectoryRelativePath = "background_downloader/logical_tasks/log-1/work",
            notificationConfigJsonString = """{"running":{"title":"L","body":"B"}}""",
            state = JsonObject(mapOf("phase" to JsonPrimitive(2))),
            status = TaskStatus.paused
        )
        kv.put(NativeStoreNamespaces.LOGICAL_TASKS, "log-1", bdJson.encodeToString(logicalRecord))
        kv.put(NativeStoreNamespaces.PAUSED_TASKS, "log-1", bdJson.encodeToString(logicalTask))
        kv.put(NativeStoreNamespaces.LOGICAL_TASKS, "corrupt-logical", "{bad json")

        // 2. DependentTask
        val depTask = makeTask("dep-1", group = "chain")
        val depItem = DependentItem(
            task = depTask,
            notificationConfigJsonString = null,
            remainingDependencyIds = mutableListOf("pre-1", "pre-2"),
            startAfterRequires = TaskStatus.complete.ordinal,
            createdAtMillis = 1234L,
            matchedAny = false
        )
        kv.put(NativeStoreNamespaces.DEPENDENT_TASKS, "dep-1", bdJson.encodeToString(depItem))
        kv.put(NativeStoreNamespaces.DEPENDENT_TASKS, "corrupt-dep", "not-json")

        // 3. ScheduledTask
        val schedTask = makeTask("sched-1", group = "sched")
        val schedItem = ScheduledItem(
            task = schedTask,
            notificationConfigJsonString = null,
            scheduledAtMillis = 2000L,
            earliestStartTimeMillis = 9000L
        )
        kv.put(NativeStoreNamespaces.SCHEDULED_TASKS, "sched-1", bdJson.encodeToString(schedItem))

        // 4. RetryTask + RetryProgressState
        val retryTask = makeTask("retry-1", group = "net").copyWith(retries = 5, retriesRemaining = 3)
        val retryResume = ResumeData(retryTask, "/tmp/retry-1.part", 4096L, "etag1")
        val retryItem = RetryItem(
            task = retryTask,
            notificationConfigJsonString = """{"error":{"title":"E","body":"B"}}""",
            resumeData = retryResume,
            scheduledAtMillis = 3000L,
            retryAtMillis = 7000L
        )
        kv.put(NativeStoreNamespaces.RETRY_TASKS, "retry-1", bdJson.encodeToString(retryItem))
        kv.put(
            NativeStoreNamespaces.RETRY_STATE,
            "retry-1",
            bdJson.encodeToString(RetryProgressState(highWaterMarkBytes = 4096L, totalRetriesUsed = 2))
        )
        kv.put(NativeStoreNamespaces.RETRY_STATE, "corrupt-rs", "{oops")

        // 5. HoldingQueue item
        val hqTask = makeTask("hq-1", group = "batch", priority = 2, creationTime = 500L)
        hq.put(
            StoredHoldingQueueItem(
                taskId = "hq-1",
                priority = 2,
                creationTime = 500L,
                host = "example.com",
                group = "batch",
                taskJson = bdJson.encodeToString(hqTask),
                notificationConfigJson = null,
                resumeDataJson = null
            )
        )

        // 6. PausedTask + ResumeData
        val pausedTask = makeTask("paused-1", group = "dl").copyWith(allowPause = true)
        val pausedResume = ResumeData(pausedTask, "/tmp/paused-1.part", 1024L, "etag2")
        kv.put(NativeStoreNamespaces.PAUSED_TASKS, "paused-1", bdJson.encodeToString(pausedTask))
        kv.put(NativeStoreNamespaces.RESUME_DATA, "paused-1", bdJson.encodeToString(pausedResume))
        kv.put(NativeStoreNamespaces.RESUME_DATA, "corrupt-resume", "{bad")

        // 7. Active running task
        val activeTask = makeTask("run-1", group = "dl")
        kv.put(NativeStoreNamespaces.TASKS, "run-1", bdJson.encodeToString(activeTask))
        kv.put(NativeStoreNamespaces.TASKS, "corrupt-task", "corrupt")

        // 8. Recent completions, status/progress updates, notification taps
        kv.put(
            NativeStoreNamespaces.RECENT_COMPLETIONS,
            "pre-0",
            bdJson.encodeToString(RecentCompletion("pre-0", TaskStatus.complete.ordinal, 8888L))
        )
        kv.put(NativeStoreNamespaces.STATUS_UPDATES, "u1", """{"status":2}""")
        kv.put(NativeStoreNamespaces.PROGRESS_UPDATES, "u1", """{"progress":0.75}""")
        kv.put(
            NativeStoreNamespaces.NOTIFICATION_TAPS,
            "tap_77",
            bdJson.encodeToString(StoredNotificationTap("tok77", "{}", null, 0, 77, 4444L))
        )
        kv.put(NativeStoreNamespaces.NOTIFICATION_TAPS, "tap_bad", "{broken")

        val migrated = TaskStoreMigrator.migrateV1ToV2(kv, hq, taskStore, nowMs = 10_000L)
        assertTrue(migrated)
        assertEquals("1", taskStore.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2))

        // Logical wins over paused_tasks and keeps composite state
        val mLog = taskStore.getTask("log-1")
        assertNotNull(mLog)
        assertEquals(TaskState.paused, mLog?.state)
        assertNotNull(mLog?.compositeStateJson)
        assertTrue(mLog?.compositeStateJson?.contains("phase") == true)

        // Dependent + dependency edges
        val mDep = taskStore.getTask("dep-1")
        assertEquals(TaskState.dependent, mDep?.state)
        assertEquals(TaskStatus.complete.ordinal, mDep?.depRequiresStatus)
        assertEquals(listOf("pre-1", "pre-2"), taskStore.getDependencies("dep-1"))
        assertEquals(listOf("dep-1"), taskStore.findDependentTaskIds("pre-2"))

        // Scheduled
        val mSched = taskStore.getTask("sched-1")
        assertEquals(TaskState.scheduled, mSched?.state)
        assertEquals(9000L, mSched?.nextRunAtMs)

        // Retry + merged retry_state
        val mRetry = taskStore.getTask("retry-1")
        assertEquals(TaskState.retrying, mRetry?.state)
        assertEquals(7000L, mRetry?.nextRunAtMs)
        assertEquals(4096L, mRetry?.retryHighWaterBytes)
        assertEquals(2, mRetry?.retryTotalUsed)
        assertNotNull(mRetry?.resumeDataJson)

        // HoldingQueue
        val mHq = taskStore.getTask("hq-1")
        assertEquals(TaskState.queued, mHq?.state)
        assertEquals(2, mHq?.priority)

        // Paused + merged resume_data
        val mPaused = taskStore.getTask("paused-1")
        assertEquals(TaskState.paused, mPaused?.state)
        assertEquals(true, mPaused?.canResume)
        assertTrue(mPaused?.resumeDataJson?.contains("etag2") == true)

        // Running
        assertEquals(TaskState.running, taskStore.getTask("run-1")?.state)

        // Recent completion, events, taps
        assertEquals(TaskStatus.complete.ordinal, taskStore.getRecentCompletion("pre-0", 8000L)?.statusOrdinal)
        assertEquals(mapOf("u1" to """{"status":2}"""), taskStore.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_STATUS))
        assertEquals(mapOf("u1" to """{"progress":0.75}"""), taskStore.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_PROGRESS))
        assertEquals("tok77", taskStore.getNotificationTap(77)?.token)

        // Second call is a strict no-op
        assertFalse(TaskStoreMigrator.migrateV1ToV2(kv, hq, taskStore, nowMs = 20_000L))
    }

    @Test
    fun phase2HardeningStateFilterCascadeDeleteUidtIdAllocatorAndOrphanResume() {
        val store = InMemoryTaskStore()
        val now = 5000L

        // State-filtered deleteTasksByIds + cascade dependency delete
        store.upsertTask(makeRow("q1", state = TaskState.queued))
        store.upsertTask(makeRow("r1", state = TaskState.running))
        store.upsertTask(makeRow("d1", state = TaskState.dependent))
        store.setDependencies("d1", listOf("r1"))

        val deletedQueued = store.deleteTasksByIds(listOf("q1", "r1", "d1"), states = setOf(TaskState.queued))
        assertEquals(listOf("q1"), deletedQueued.map { it.taskId })
        assertTrue(store.hasTask("r1"))
        assertTrue(store.hasTask("d1"))

        // Deleting dependent row cascades task_dependencies cleanup
        store.deleteTask("d1")
        assertTrue(store.getDependencies("d1").isEmpty())
        assertTrue(store.findDependentTaskIds("r1").isEmpty())

        // UIDT job ID allocator is monotonic and collision-free
        val id1 = store.allocateUidtJobId()
        val id2 = store.allocateUidtJobId()
        val id3 = store.allocateUidtJobId()
        assertEquals(100_000, id1)
        assertEquals(100_001, id2)
        assertEquals(100_002, id3)

        // Orphan RESUME_DATA + includeLogicalTasks = false migration
        val kv = FakeKeyValueStore()
        val hq = SimpleHoldingQueueStore()
        val logTask = makeTask("log-skip", taskType = "LogicalTask", protocol = "hls")
        kv.put(
            NativeStoreNamespaces.LOGICAL_TASKS,
            "log-skip",
            """{"task":{"taskId":"log-skip","url":"https://example.com/l","filename":"l","headers":{},"baseDirectory":0,"group":"hls","updates":3,"priority":5,"creationTime":1,"taskType":"LogicalTask","protocol":"hls"},"workingDirectoryRelativePath":"w","status":4}"""
        )
        val orphanTask = makeTask("orphan-1")
        val orphanResume = ResumeData(orphanTask, "/tmp/orphan.part", 512L, "e1")
        kv.put(NativeStoreNamespaces.RESUME_DATA, "orphan-1", bdJson.encodeToString(orphanResume))

        val freshStore = InMemoryTaskStore()
        assertTrue(
            TaskStoreMigrator.migrateV1ToV2(
                kv,
                hq,
                freshStore,
                nowMs = now,
                includeLogicalTasks = false
            )
        )
        assertNull(freshStore.getTask("log-skip"))
        val mOrphan = freshStore.getTask("orphan-1")
        assertNotNull(mOrphan)
        assertEquals(TaskState.failedResumable, mOrphan?.state)
        assertEquals(true, mOrphan?.canResume)
        assertTrue(mOrphan?.resumeDataJson?.contains("orphan.part") == true)
    }

    @Test
    fun phase3MigrateLogicalTasksIfNeededAndClearAllResumeData() {
        val kv = FakeKeyValueStore()
        val hq = SimpleHoldingQueueStore()
        val store = InMemoryTaskStore()
        val now = 9000L

        val runningLogicalJson = bdJson.encodeToString(
            LogicalTaskRecord(
                task = makeTask("log-run", group = "hls", taskType = "LogicalTask", protocol = "hls"),
                workingDirectoryRelativePath = "w/run",
                notificationConfigJsonString = """{"running":{"title":"Run"}}""",
                status = TaskStatus.running
            )
        )
        val pausedLogicalJson = bdJson.encodeToString(
            LogicalTaskRecord(
                task = makeTask("log-pause", group = "s3", allowPause = true, taskType = "LogicalTask", protocol = "s3"),
                workingDirectoryRelativePath = "w/pause",
                status = TaskStatus.paused
            )
        )
        val pausedLegacyLogical = makeTask("log-paused-legacy", taskType = "LogicalTask", protocol = "tus")

        kv.put(NativeStoreNamespaces.LOGICAL_TASKS, "log-run", runningLogicalJson)
        kv.put(NativeStoreNamespaces.LOGICAL_TASKS, "log-pause", pausedLogicalJson)
        kv.put(NativeStoreNamespaces.PAUSED_TASKS, "log-paused-legacy", bdJson.encodeToString(pausedLegacyLogical))

        // Simulate Phase 2 upgrade where migrated_v1_to_v2 is already "1"
        assertTrue(TaskStoreMigrator.migrateV1ToV2(kv, hq, store, nowMs = now, includeLogicalTasks = false))
        assertEquals("1", store.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2))
        assertNull(store.getTask("log-run"))
        assertNull(store.getTask("log-pause"))

        // Phase 3 migration still runs cleanly via SETTING_MIGRATED_LOGICAL_TASKS_V2
        assertTrue(TaskStoreMigrator.migrateLogicalTasksIfNeeded(kv, store, nowMs = now + 100L))
        assertFalse(TaskStoreMigrator.migrateLogicalTasksIfNeeded(kv, store, nowMs = now + 200L))

        val rRun = store.getTask("log-run")
        assertNotNull(rRun)
        assertEquals(TaskState.running, rRun?.state)
        assertEquals(runningLogicalJson, rRun?.compositeStateJson)
        assertTrue(rRun?.notificationConfigJson?.contains("Run") == true)

        val rPause = store.getTask("log-pause")
        assertNotNull(rPause)
        assertEquals(TaskState.paused, rPause?.state)
        assertEquals(true, rPause?.canResume)
        assertNotNull(rPause?.resumeDataJson)
        assertEquals(pausedLogicalJson, rPause?.compositeStateJson)

        val rLegacyPause = store.getTask("log-paused-legacy")
        assertNotNull(rLegacyPause)
        assertEquals(TaskState.paused, rLegacyPause?.state)

        // Legacy logical entries were removed from kv_store
        assertTrue(kv.getAll(NativeStoreNamespaces.LOGICAL_TASKS).isEmpty())
        assertNull(kv.get(NativeStoreNamespaces.PAUSED_TASKS, "log-paused-legacy"))

        // clearAllResumeData clears paused/retrying resume_data and deletes failed_resumable rows
        store.upsertTask(makeRow("p-res", state = TaskState.paused).copy(resumeDataJson = """{"data":"abc"}""", canResume = true))
        store.upsertTask(makeRow("f-res", state = TaskState.failedResumable).copy(resumeDataJson = """{"data":"def"}""", canResume = true))
        val cleared = store.clearAllResumeData()
        assertEquals(3, cleared) // log-pause + p-res + f-res
        assertNull(store.getTask("f-res"))
        assertNull(store.getTask("p-res")?.resumeDataJson)
        assertEquals(false, store.getTask("p-res")?.canResume)
    }

    @Test
    fun phase4MigrateNotificationTapsIfNeededAndCountTaps() {
        val kv = FakeKeyValueStore()
        val store = InMemoryTaskStore()
        val now = 12_000L

        // Simulate v1 already marked migrated and an existing v2 tap row
        store.putSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2, "1", now)
        store.putNotificationTap(
            StoredNotificationTapRow(
                notificationId = 10,
                token = "existing-v2-token",
                taskJson = """{"taskId":"v2-task"}""",
                notificationConfigJson = null,
                notificationType = NotificationType.complete.ordinal,
                updatedAtMs = now
            )
        )

        // Legacy entries left in NativeStoreNamespaces.NOTIFICATION_TAPS (one colliding id, one new, one corrupt)
        kv.put(
            NativeStoreNamespaces.NOTIFICATION_TAPS,
            "tap_10",
            bdJson.encodeToString(StoredNotificationTap("old-v1-token", """{"taskId":"v1-dup"}""", null, 0, 10, 5_000L))
        )
        kv.put(
            NativeStoreNamespaces.NOTIFICATION_TAPS,
            "tap_20",
            bdJson.encodeToString(StoredNotificationTap("v1-token-20", """{"taskId":"v1-task"}""", """{"tapOpensFile":true}""", 2, 20, 6_000L))
        )
        kv.put(NativeStoreNamespaces.NOTIFICATION_TAPS, "tap_bad", "{corrupt-json")

        assertTrue(TaskStoreMigrator.migrateNotificationTapsIfNeeded(kv, store, nowMs = now + 50L))
        assertFalse(TaskStoreMigrator.migrateNotificationTapsIfNeeded(kv, store, nowMs = now + 100L))

        assertEquals(2, store.countNotificationTaps())
        // Existing v2 entry preserved without overwriting
        assertEquals("existing-v2-token", store.getNotificationTap(10)?.token)
        // New v1 entry migrated cleanly
        val migrated = store.getNotificationTap(20)
        assertNotNull(migrated)
        assertEquals("v1-token-20", migrated?.token)
        assertEquals("""{"taskId":"v1-task"}""", migrated?.taskJson)
        assertEquals("""{"tapOpensFile":true}""", migrated?.notificationConfigJson)
        assertEquals(2, migrated?.notificationType)
        assertEquals(6_000L, migrated?.updatedAtMs)
        // Legacy namespace cleared and flag persisted
        assertTrue(kv.getAll(NativeStoreNamespaces.NOTIFICATION_TAPS).isEmpty())
        assertEquals("1", store.getSetting(TaskStoreConstants.SETTING_MIGRATED_NOTIFICATION_TAPS_V2))
    }
}
