package com.bbflight.background_downloader

import android.content.ContextWrapper
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Collections
import java.util.concurrent.CopyOnWriteArrayList

class HoldingQueueTest {

    private class FakeHoldingQueueStore : HoldingQueueStore {
        private val items = LinkedHashMap<String, StoredHoldingQueueItem>()
        private val lock = Any()
        var closed = false

        private val itemComparator = compareBy<StoredHoldingQueueItem>(
            { it.priority },
            { it.creationTime },
            { it.taskId }
        )

        override fun put(item: StoredHoldingQueueItem): Boolean = synchronized(lock) {
            val existed = items.containsKey(item.taskId)
            items[item.taskId] = item
            existed
        }

        override fun contains(taskId: String): Boolean = synchronized(lock) {
            items.containsKey(taskId)
        }

        override fun peekMetaOrdered(): List<HoldingQueueItemMeta> = synchronized(lock) {
            items.values.sortedWith(itemComparator).map {
                HoldingQueueItemMeta(
                    taskId = it.taskId,
                    priority = it.priority,
                    creationTime = it.creationTime,
                    host = it.host,
                    group = it.group
                )
            }
        }

        override fun get(taskId: String): StoredHoldingQueueItem? = synchronized(lock) {
            items[taskId]
        }

        override fun getByGroup(group: String?): List<StoredHoldingQueueItem> = synchronized(lock) {
            items.values
                .filter { group == null || it.group == group }
                .sortedWith(itemComparator)
        }

        override fun delete(taskId: String): Boolean = synchronized(lock) {
            items.remove(taskId) != null
        }

        override fun deleteAll(taskIds: Collection<String>): List<StoredHoldingQueueItem> =
            synchronized(lock) {
                taskIds.mapNotNull { items.remove(it) }
            }

        override fun deleteByGroup(group: String): List<StoredHoldingQueueItem> =
            synchronized(lock) {
                val matching = items.values.filter { it.group == group }.sortedWith(itemComparator)
                matching.forEach { items.remove(it.taskId) }
                matching
            }

        override fun drainAll(): List<StoredHoldingQueueItem> = synchronized(lock) {
            val all = items.values.sortedWith(itemComparator)
            items.clear()
            all
        }

        override fun count(): Int = synchronized(lock) { items.size }

        override fun close() {
            closed = true
        }
    }

    private fun makeTask(
        id: String,
        url: String = "https://host-a.example.com/file/$id",
        priority: Int = 5,
        creationTime: Long = 1_000L,
        group: String = "default",
        allowPause: Boolean = true
    ): Task = Task(
        taskId = id,
        url = url,
        filename = "$id.bin",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = group,
        updates = Updates.statusAndProgress,
        allowPause = allowPause,
        priority = priority,
        creationTime = creationTime,
        taskType = "DownloadTask"
    )

    private fun makeItem(task: Task): EnqueueItem = EnqueueItem(
        context = ContextWrapper(null),
        task = task,
        notificationConfigJsonString = null,
        resumeData = null
    )

    private suspend fun awaitCondition(timeoutMs: Long = 5_000L, condition: suspend () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!condition()) {
                kotlinx.coroutines.delay(10L)
            }
        }
    }

    @Test
    fun priorityCreationOrderAndConcurrencyLimitsEnforced() = runBlocking {
        val store = FakeHoldingQueueStore()
        val started = CopyOnWriteArrayList<String>()
        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                started.add(item.task.taskId)
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 2, maxConcurrentByHost = 1, maxConcurrentByGroup = 2)

        val tA1 = makeTask("a1", url = "https://host-a.example.com/1", priority = 5, creationTime = 100)
        val tA2 = makeTask("a2", url = "https://host-a.example.com/2", priority = 1, creationTime = 200)
        val tA3 = makeTask("a3", url = "https://host-a.example.com/3", priority = 1, creationTime = 100)
        val tB1 = makeTask("b1", url = "https://host-b.example.com/1", priority = 5, creationTime = 300)

        hq.add(makeItem(tA1))
        awaitCondition { started.contains("a1") }

        // While a1 holds host-a, a2 and a3 must wait, while b1 on host-b can start
        hq.add(makeItem(tA2))
        hq.add(makeItem(tA3))
        hq.add(makeItem(tB1))
        awaitCondition { started.contains("b1") }
        assertEquals(listOf("a1", "b1"), started.toList())
        assertEquals(2, hq.heldCount())

        // Finishing a1 allows a3 (priority 1, creationTime 100) before a2 (priority 1, creationTime 200)
        hq.taskFinished(tA1)
        awaitCondition { started.contains("a3") }
        assertFalse(started.contains("a2"))

        hq.taskFinished(tA3)
        awaitCondition { started.contains("a2") }
        assertEquals(listOf("a1", "b1", "a3", "a2"), started.toList())
        hq.shutdownAndDrain()
    }

    @Test
    fun emitsEnqueuedStrictlyBeforeEnqueue() = runBlocking {
        val store = FakeHoldingQueueStore()
        val events = CopyOnWriteArrayList<String>()
        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                events.add("enqueue:${item.task.taskId}")
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 2, maxConcurrentByHost = 2, maxConcurrentByGroup = 2)

        val t1 = makeTask("t1")
        hq.add(makeItem(t1), beforeAdvance = {
            events.add("enqueued:${t1.taskId}")
        })
        awaitCondition { events.size >= 2 }
        assertEquals(listOf("enqueued:t1", "enqueue:t1"), events.toList())
        hq.shutdownAndDrain()
    }

    @Test
    fun deduplicatesDuplicateTaskIdWhileHeld() = runBlocking {
        val store = FakeHoldingQueueStore()
        val startedUrls = CopyOnWriteArrayList<String>()
        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                startedUrls.add("${item.task.taskId}:${item.task.url}")
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 1, maxConcurrentByGroup = 1)

        val t1 = makeTask("t1")
        hq.add(makeItem(t1))
        awaitCondition { startedUrls.size == 1 }

        hq.add(makeItem(makeTask("t2", url = "https://host-a.example.com/old")))
        hq.add(makeItem(makeTask("t2", url = "https://host-a.example.com/new")))
        assertEquals(1, hq.heldCount())

        hq.taskFinished(t1)
        awaitCondition { startedUrls.size == 2 }
        kotlinx.coroutines.delay(50)
        assertEquals(
            listOf("t1:https://host-a.example.com/file/t1", "t2:https://host-a.example.com/new"),
            startedUrls.toList()
        )
        hq.shutdownAndDrain()
    }

    @Test
    fun slowEnqueueDoesNotBlockAndHandlesInFlightCancel() = runBlocking {
        val store = FakeHoldingQueueStore()
        val slowGate = CompletableDeferred<Boolean>()
        val started = CopyOnWriteArrayList<String>()
        val canceledActive = CopyOnWriteArrayList<String>()
        val emittedStatuses = CopyOnWriteArrayList<Pair<String, TaskStatus>>()

        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                started.add("begin:${item.task.taskId}")
                if (item.task.taskId == "slow") {
                    slowGate.await()
                } else {
                    true
                }
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = { task ->
                canceledActive.add(task.taskId)
                emittedStatuses.add(task.taskId to TaskStatus.canceled)
            },
            statusEmitter = { task, status, _, _, _ ->
                emittedStatuses.add(task.taskId to status)
            },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 2, maxConcurrentByHost = 2, maxConcurrentByGroup = 2)

        val slowTask = makeTask("slow", creationTime = 1)
        val fastTask = makeTask("fast", creationTime = 2)
        hq.add(makeItem(slowTask))
        awaitCondition { started.contains("begin:slow") }

        // Must immediately accept and enqueue fastTask even while slowTask's executor awaits
        hq.add(makeItem(fastTask))
        awaitCondition { started.contains("begin:fast") }

        // Cancel slowTask while in-flight
        val removedIds = hq.cancelTasksWithIds(ContextWrapper(null), listOf("slow"))
        assertEquals(listOf("slow"), removedIds)

        // Complete slowTask's enqueue as true -> must invoke cancelActiveExecutor and emit canceled
        slowGate.complete(true)
        awaitCondition { canceledActive.contains("slow") }
        assertTrue(emittedStatuses.contains("slow" to TaskStatus.canceled))

        // Slot from slowTask must now be freed for a new task even when fastTask still holds 1 slot
        val thirdTask = makeTask("third", creationTime = 3)
        hq.add(makeItem(thirdTask))
        awaitCondition { started.contains("begin:third") }
        hq.shutdownAndDrain()
    }

    @Test
    fun pauseTaskWithIdPausesHeldDownloadableOnly() = runBlocking {
        val store = FakeHoldingQueueStore()
        val started = CopyOnWriteArrayList<String>()
        val emitted = CopyOnWriteArrayList<Triple<String, TaskStatus, ResumeData?>>()
        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                started.add(item.task.taskId)
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { task, status, resumeData, _, _ ->
                emitted.add(Triple(task.taskId, status, resumeData))
            },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 1, maxConcurrentByGroup = 1)

        val t1 = makeTask("t1")
        hq.add(makeItem(t1))
        awaitCondition { started.contains("t1") }

        val pausable = makeTask("pausable", allowPause = true)
        val nonPausable = makeTask("nonPausable", allowPause = false)
        hq.add(makeItem(pausable))
        hq.add(makeItem(nonPausable))

        assertEquals(false, hq.pauseTaskWithId("nonPausable"))
        assertEquals(null, hq.pauseTaskWithId("missing"))
        assertEquals(true, hq.pauseTaskWithId("pausable"))
        assertEquals(1, hq.heldCount())

        val pausedEvent = emitted.firstOrNull { it.first == "pausable" }
        assertNotNull(pausedEvent)
        assertEquals(TaskStatus.paused, pausedEvent?.second)
        assertNotNull(pausedEvent?.third)

        // Finishing t1 starts nonPausable, never pausable
        hq.taskFinished(t1)
        awaitCondition { started.contains("nonPausable") }
        assertFalse(started.contains("pausable"))
        hq.shutdownAndDrain()
    }

    @Test
    fun reconfigureRaisingMaxConcurrentImmediatelyAdvances() = runBlocking {
        val store = FakeHoldingQueueStore()
        val started = CopyOnWriteArrayList<String>()
        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                started.add(item.task.taskId)
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 10, maxConcurrentByGroup = 10)

        hq.add(makeItem(makeTask("t1", creationTime = 1)))
        hq.add(makeItem(makeTask("t2", creationTime = 2)))
        hq.add(makeItem(makeTask("t3", creationTime = 3)))
        awaitCondition { started.size == 1 }
        assertEquals(2, hq.heldCount())

        hq.reconfigure(maxConcurrent = 3, maxConcurrentByHost = 10, maxConcurrentByGroup = 10)
        awaitCondition { started.size == 3 }
        assertEquals(0, hq.heldCount())
        hq.shutdownAndDrain()
    }

    @Test
    fun shutdownAndDrainFlushesRemainingItemsInPriorityOrderWithSkipFlag() = runBlocking {
        val store = FakeHoldingQueueStore()
        val enqueuedCalls = CopyOnWriteArrayList<Pair<String, Boolean>>()
        val hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, skipEnqueued ->
                enqueuedCalls.add(item.task.taskId to skipEnqueued)
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 1, maxConcurrentByGroup = 1)

        hq.add(makeItem(makeTask("t1", priority = 5, creationTime = 1)))
        awaitCondition { enqueuedCalls.size == 1 }
        hq.add(makeItem(makeTask("tLow", priority = 10, creationTime = 2)))
        hq.add(makeItem(makeTask("tHigh", priority = 1, creationTime = 3)))

        hq.shutdownAndDrain()
        assertEquals(
            listOf("t1" to false, "tHigh" to true, "tLow" to true),
            enqueuedCalls.toList()
        )
        assertTrue(store.closed)
        assertNull(hq.taskForId("tHigh"))
    }

    @Test
    fun persistsAcrossRecreationAndWatchdogSyncsActiveSlots() = runBlocking {
        val sharedStore = FakeHoldingQueueStore()
        val t1 = makeTask("t1", creationTime = 1)
        val t2 = makeTask("t2", creationTime = 2)
        val started1 = CopyOnWriteArrayList<String>()

        val hq1 = HoldingQueue(
            context = ContextWrapper(null),
            store = sharedStore,
            enqueueExecutor = { item, _ ->
                started1.add(item.task.taskId)
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq1.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 1, maxConcurrentByGroup = 1)
        hq1.add(makeItem(t1))
        hq1.add(makeItem(t2))
        awaitCondition { started1.contains("t1") }
        assertEquals(1, sharedStore.count())

        // Recreate HoldingQueue against the same store while OS still reports t1 active
        var activeSlots = listOf(ActiveSlotInfo("t1", "host-a.example.com", "default"))
        val started2 = CopyOnWriteArrayList<String>()
        val hq2 = HoldingQueue(
            context = ContextWrapper(null),
            store = sharedStore,
            enqueueExecutor = { item, _ ->
                started2.add(item.task.taskId)
                true
            },
            activeTasksProvider = { activeSlots },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> },
            watchdogDelayMillis = 40L
        )
        hq2.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 1, maxConcurrentByGroup = 1)
        kotlinx.coroutines.delay(80L)
        assertTrue("t2 must wait while OS still holds t1 slot", started2.isEmpty())

        // Once OS completes t1 silently, watchdog detects free slot via calculateState and drains t2
        activeSlots = emptyList()
        awaitCondition { started2.contains("t2") }
        assertEquals(0, sharedStore.count())
        hq2.shutdownAndDrain()
    }

    @Test
    fun thousandItemBatchOrderingAndChunkedCancel() = runBlocking {
        val store = FakeHoldingQueueStore()
        val started = Collections.synchronizedList(mutableListOf<Pair<String, Int>>())
        lateinit var hq: HoldingQueue
        hq = HoldingQueue(
            context = ContextWrapper(null),
            store = store,
            enqueueExecutor = { item, _ ->
                started.add(item.task.taskId to item.task.priority)
                true
            },
            activeTasksProvider = { emptyList() },
            cancelActiveExecutor = {},
            statusEmitter = { _, _, _, _, _ -> },
            registerGroupEnqueue = { _, _ -> }
        )
        hq.reconfigure(maxConcurrent = 1, maxConcurrentByHost = 1, maxConcurrentByGroup = 1)

        val first = makeTask("t-0", priority = 0, creationTime = 0L)
        hq.add(makeItem(first))
        awaitCondition { started.size == 1 }

        for (i in 1 until 1000) {
            hq.add(makeItem(makeTask("t-$i", priority = 9 - (i % 10), creationTime = i.toLong())))
        }
        assertEquals(999, hq.heldCount())

        // Cancel 700 held tasks in a single chunked call
        val idsToCancel = (1..700).map { "t-$it" }
        val canceled = hq.cancelTasksWithIds(ContextWrapper(null), idsToCancel)
        assertEquals(700, canceled.size)
        assertEquals(299, hq.heldCount())

        // Drain remaining 299 tasks sequentially and verify non-decreasing priority order
        hq.taskFinished(first)
        var lastCount = 1
        while (lastCount < 300) {
            awaitCondition { started.size > lastCount }
            val newlyStartedId = started[lastCount].first
            lastCount++
            hq.taskFinished(makeTask(newlyStartedId))
        }
        assertEquals(300, started.size)
        for (idx in 1 until started.size) {
            assertTrue(
                "Priority order violated at index $idx: ${started[idx - 1]} before ${started[idx]}",
                started[idx - 1].second <= started[idx].second
            )
        }
        hq.shutdownAndDrain()
    }
}
