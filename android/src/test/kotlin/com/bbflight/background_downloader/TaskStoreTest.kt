package com.bbflight.background_downloader

import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TaskStoreTest {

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
    fun phase2HardeningStateFilterCascadeDeleteUidtIdAllocatorAndClearAllResumeData() {
        val store = InMemoryTaskStore()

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

        // clearAllResumeData clears paused/retrying resume_data and deletes failed_resumable rows
        store.upsertTask(makeRow("p-res", state = TaskState.paused).copy(resumeDataJson = """{"data":"abc"}""", canResume = true))
        store.upsertTask(makeRow("f-res", state = TaskState.failedResumable).copy(resumeDataJson = """{"data":"def"}""", canResume = true))
        val cleared = store.clearAllResumeData()
        assertEquals(2, cleared)
        assertNull(store.getTask("f-res"))
        assertNull(store.getTask("p-res")?.resumeDataJson)
        assertEquals(false, store.getTask("p-res")?.canResume)
    }
}
