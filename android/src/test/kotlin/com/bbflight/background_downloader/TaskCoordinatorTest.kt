package com.bbflight.background_downloader

import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class TaskCoordinatorTest {

    @Before
    fun resetEvaluator() {
        DependencyEvaluator.resetAccessCounterForTesting()
        ActiveTransferRegistry.clear()
    }

    private fun makeTask(
        id: String,
        group: String = "default",
        url: String = "https://example.com/$id.bin",
        priority: Int = 5,
        creationTime: Long = 1000L,
        retries: Int = 0,
        retriesRemaining: Int = retries,
        allowPause: Boolean = false,
        options: TaskOptions? = null,
        taskType: String = "DownloadTask"
    ): Task = Task(
        taskId = id,
        url = url,
        filename = "$id.bin",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = group,
        updates = Updates.statusAndProgress,
        allowPause = allowPause,
        retries = retries,
        retriesRemaining = retriesRemaining,
        priority = priority,
        creationTime = creationTime,
        options = options,
        taskType = taskType
    )

    private fun makeRow(
        task: Task,
        state: TaskState = TaskState.queued,
        generation: Long = 1L,
        depRequiresStatus: Int? = task.options?.startAfterRequires,
        depMatchedAny: Boolean = false,
        createdAtMs: Long = task.creationTime
    ): StoredTaskRow = StoredTaskRow(
        taskId = task.taskId,
        group = task.group,
        host = task.host(),
        taskType = task.taskType,
        parentTaskId = task.logicalParentId(),
        priority = task.priority,
        creationTime = task.creationTime,
        state = state,
        generation = generation,
        taskJson = bdJson.encodeToString(task),
        depRequiresStatus = depRequiresStatus,
        depMatchedAny = depMatchedAny,
        createdAtMs = createdAtMs,
        updatedAtMs = createdAtMs
    )

    @Test
    fun retryPolicyLegacyExponentialBackoffAndCaps() {
        assertEquals(2L, RetryPolicy.calculateBackoffSeconds(retries = 10, nextRetriesRemaining = 9))
        assertEquals(4L, RetryPolicy.calculateBackoffSeconds(retries = 10, nextRetriesRemaining = 8))
        assertEquals(512L, RetryPolicy.calculateBackoffSeconds(retries = 10, nextRetriesRemaining = 1))
        assertEquals(512L, RetryPolicy.calculateBackoffSeconds(retries = 10, nextRetriesRemaining = 0))

        val task = makeTask("r-legacy", retries = 3, retriesRemaining = 2)
        val decision = RetryPolicy.evaluateRetry(
            task = task,
            durableBytes = 0L,
            highWaterMarkBytes = 0L,
            totalRetriesUsed = 1
        )
        assertTrue(decision.willRetry)
        assertEquals(1, decision.nextRetriesRemaining)
        assertEquals(4L, decision.delaySeconds)
        assertEquals(2, decision.newTotalRetriesUsed)

        val exhausted = makeTask("r-exhausted", retries = 3, retriesRemaining = 0)
        assertFalse(
            RetryPolicy.evaluateRetry(exhausted, 5_000_000L, 0L, 3).willRetry
        )
    }

    @Test
    fun retryPolicyRetryConfigProgressResetMaxTotalAndJitter() {
        val cfg = RetryConfig(
            resetRetriesOnProgress = true,
            minProgressBytes = 1024L,
            maxTotalRetries = 4,
            firstRetryDelayMs = 2000L,
            maxRetryDelayMs = 8000L,
            jitter = 0.25
        )
        val taskAtZero = makeTask(
            "r-cfg",
            retries = 2,
            retriesRemaining = 0,
            options = TaskOptions(retryConfig = cfg)
        )

        // Progress >= minProgressBytes rescues a task with retriesRemaining == 0
        val rescued = RetryPolicy.evaluateRetry(
            task = taskAtZero,
            durableBytes = 2048L,
            highWaterMarkBytes = 512L,
            totalRetriesUsed = 2,
            jitterFactorOverride = 1.0
        )
        assertTrue(rescued.willRetry)
        assertEquals(1, rescued.nextRetriesRemaining) // reset to retries (2) - 1
        assertEquals(2L, rescued.delaySeconds)
        assertEquals(2048L, rescued.newHighWaterMarkBytes)
        assertEquals(3, rescued.newTotalRetriesUsed)

        // Insufficient progress cannot reset retriesRemaining == 0
        val stagnant = RetryPolicy.evaluateRetry(
            task = taskAtZero,
            durableBytes = 1000L,
            highWaterMarkBytes = 512L,
            totalRetriesUsed = 2
        )
        assertFalse(stagnant.willRetry)

        // maxTotalRetries hard stop
        val capped = RetryPolicy.evaluateRetry(
            task = makeTask("r-cap", retries = 2, retriesRemaining = 2, options = TaskOptions(retryConfig = cfg)),
            durableBytes = 9999L,
            highWaterMarkBytes = 0L,
            totalRetriesUsed = 4
        )
        assertFalse(capped.willRetry)

        // Jitter & maxRetryDelayMs clamping (consecutiveIndex = 5 -> 2000 * 32 = 64000 capped to 8000)
        val taskWithJitter = makeTask(
            "r-jit",
            retries = 6,
            retriesRemaining = 1,
            options = TaskOptions(retryConfig = cfg)
        )
        val jitterUp = RetryPolicy.evaluateRetry(
            task = taskWithJitter,
            durableBytes = 0L,
            highWaterMarkBytes = 0L,
            totalRetriesUsed = 1,
            jitterFactorOverride = 1.25
        )
        assertEquals(10L, jitterUp.delaySeconds)
    }

    @Test
    fun slotSchedulerEnforcesLimitsOrderAndActiveSlots() {
        val queued = listOf(
            QueuedTaskMeta("t-p5-early", priority = 5, creationTime = 100L, host = "a.com", group = "g1"),
            QueuedTaskMeta("t-p1-hostA", priority = 1, creationTime = 300L, host = "a.com", group = "g2"),
            QueuedTaskMeta("t-p1-hostB", priority = 1, creationTime = 400L, host = "b.com", group = "g1"),
            QueuedTaskMeta("t-p5-late", priority = 5, creationTime = 200L, host = "b.com", group = "g2")
        )
        val activeSlots = mapOf(
            "running-1" to ("a.com" to "g1")
        )
        val selected = SlotScheduler.selectToDispatch(
            queued = queued,
            activeSlots = activeSlots,
            maxConcurrent = 3,
            maxConcurrentByHost = 1,
            maxConcurrentByGroup = 2
        )
        // t-p1-hostA blocked by host limit (a.com already has running-1); t-p5-early blocked too.
        // t-p1-hostB fits (b.com:1, g1:2), leaving 1 global slot for t-p5-late (b.com:2? No: b.com max=1 -> blocked!).
        assertEquals(listOf("t-p1-hostB"), selected.map { it.taskId })
    }

    @Test
    fun dependencyEvaluatorAllAnyCycleWindowAnd24hExpiry() {
        val store = InMemoryTaskStore()
        val now = 100_000L

        // Recent completions inside and outside 10s window
        store.putRecentCompletion(RecentCompletionRow("ok-fresh", TaskStatus.complete.ordinal, now - 5000L))
        store.putRecentCompletion(RecentCompletionRow("fail-fresh", TaskStatus.failed.ordinal, now - 2000L))
        store.putRecentCompletion(RecentCompletionRow("stale", TaskStatus.complete.ordinal, now - 15_000L))

        val tAllOk = makeTask(
            "all-ok",
            options = TaskOptions(
                startAfterTaskIds = listOf("ok-fresh"),
                startAfterRequires = TaskStatus.complete.ordinal
            )
        )
        assertEquals(
            EnqueueDependencyDecision.StartImmediately,
            DependencyEvaluator.evaluateDependencies(store, tAllOk, { false }, now)
        )

        val tAllMismatch = makeTask(
            "all-mismatch",
            options = TaskOptions(
                startAfterTaskIds = listOf("ok-fresh", "fail-fresh"),
                startAfterRequires = TaskStatus.complete.ordinal
            )
        )
        assertEquals(
            EnqueueDependencyDecision.Discard,
            DependencyEvaluator.evaluateDependencies(store, tAllMismatch, { false }, now)
        )

        val tAnyMatch = makeTask(
            "any-match",
            options = TaskOptions(
                startAfterTaskIds = listOf("ok-fresh", "fail-fresh"),
                startAfterRequires = TaskStatus.failed.ordinal
            )
        )
        assertEquals(
            EnqueueDependencyDecision.StartImmediately,
            DependencyEvaluator.evaluateDependencies(store, tAnyMatch, { false }, now)
        )

        // Waiting dependency + cycle check
        val depB = makeTask("b", options = TaskOptions(startAfterTaskIds = listOf("a")))
        store.upsertTask(makeRow(makeTask("a"), state = TaskState.running))
        store.upsertTask(makeRow(depB, state = TaskState.dependent))
        store.setDependencies("b", listOf("a"))

        val cycleTask = makeTask("a", options = TaskOptions(startAfterTaskIds = listOf("b")))
        assertEquals(
            EnqueueDependencyDecision.Discard,
            DependencyEvaluator.evaluateDependencies(store, cycleTask, { false }, now)
        )

        // processCompletionInStore releases dependent cleanly
        val plan = DependencyEvaluator.processCompletionInStore(store, "a", TaskStatus.complete, now)
        assertEquals(listOf("b"), plan.toLaunch.map { it.taskId })
        assertTrue(plan.toCancel.isEmpty())
        store.deleteTask("b") // transitioned away from dependent upon launch

        // 24h expiry purge runs at access 100
        DependencyEvaluator.resetAccessCounterForTesting()
        val oldDep = makeTask("expired-dep")
        store.upsertTask(makeRow(oldDep, state = TaskState.dependent, createdAtMs = now))
        val after24h = now + DependencyEvaluator.EXPIRATION_WINDOW_MS + 1L
        repeat(DependencyEvaluator.PURGE_EVERY_N_ACCESSES - 1) {
            assertTrue(DependencyEvaluator.maybePurgeExpiredLocked(store, after24h).isEmpty())
        }
        val purged = DependencyEvaluator.maybePurgeExpiredLocked(store, after24h)
        assertEquals(listOf("expired-dep"), purged.map { it.taskId })
        assertFalse(store.hasTask("expired-dep"))
    }

    @Test
    fun activeTransferRegistryIsolatesPauseAndCancelByGeneration() {
        ActiveTransferRegistry.markPendingPause("t1", generation = 2L)
        val gen1 = ActiveTransferRegistry.register("t1", 1L, "h.com", "g", isUidt = false)
        assertFalse(ActiveTransferRegistry.isPauseRequested("t1", 1L))

        val gen2 = ActiveTransferRegistry.register("t1", 2L, "h.com", "g", isUidt = true)
        assertTrue(ActiveTransferRegistry.isPauseRequested("t1", 2L))
        assertTrue(ActiveTransferRegistry.isUidtActive("t1"))
        assertFalse(gen1.pauseRequested)
        assertTrue(gen2.pauseRequested)

        ActiveTransferRegistry.unregister("t1", 2L)
        assertFalse(ActiveTransferRegistry.isUidtActive("t1"))
        assertTrue(ActiveTransferRegistry.isActive("t1")) // gen1 still unwinding
        ActiveTransferRegistry.unregister("t1", 1L)
        assertFalse(ActiveTransferRegistry.isActive("t1"))
    }

    @Test
    fun compositeParentIdAndLogicalDependencyLookupFromTaskStore() {
        val logicalChild = makeTask(
            "log-child",
            options = TaskOptions(subTaskOptions = SubTaskOptions(parentTaskId = "log-parent"))
        )
        assertEquals("log-parent", logicalChild.logicalParentId())
        assertEquals("log-parent", logicalChild.compositeParentId())

        val chunkTask = Task(
            taskId = "chunk-1",
            url = "https://example.com/file.bin",
            filename = "c1",
            headers = emptyMap(),
            baseDirectory = BaseDirectory.applicationDocuments,
            group = TaskRunner.chunkGroup,
            updates = Updates.statusAndProgress,
            retries = 0,
            retriesRemaining = 0,
            priority = 5,
            creationTime = 1000L,
            metaData = """{"parentTaskId":"pd-parent","from":0,"to":99}""",
            taskType = "DownloadTask"
        )
        assertEquals(null, chunkTask.logicalParentId())
        assertEquals("pd-parent", chunkTask.chunkParentId())
        assertEquals("pd-parent", chunkTask.compositeParentId())

        val normalTask = makeTask("plain")
        assertEquals(null, normalTask.chunkParentId())
        assertEquals(null, normalTask.compositeParentId())

        // DependencyEvaluator sees active & paused LogicalTasks directly in TaskStore
        val store = InMemoryTaskStore()
        val logicalParent = makeTask("log-p", taskType = "LogicalTask", allowPause = true)
        store.upsertTask(makeRow(logicalParent, state = TaskState.running))
        assertTrue(DependencyEvaluator.isTaskActive(store, "log-p") { false })
        store.upsertTask(makeRow(logicalParent, state = TaskState.paused))
        assertTrue(DependencyEvaluator.isTaskActive(store, "log-p") { false })
    }

    @Test
    fun activeTransferRegistryDoubleRegisterPreservesPauseAndExcludesChunkSlots() {
        ActiveTransferRegistry.clear()
        ActiveTransferRegistry.markPendingPause("uidt-task", 3L)

        // Initial registration in UIDTJobService consumes pendingPause and attaches hook
        val first = ActiveTransferRegistry.register("uidt-task", 3L, "h.com", "dl", isUidt = true)
        var hookInvoked = false
        ActiveTransferRegistry.setCancelHook("uidt-task", 3L) { hookInvoked = true }
        assertTrue(first.pauseRequested)

        // Second registration in TaskRunner.run() must preserve pauseRequested, isUidt, and hook
        val second = ActiveTransferRegistry.register("uidt-task", 3L, "h.com", "dl", isUidt = false)
        assertTrue(second.pauseRequested)
        assertTrue(second.isUidt)
        assertTrue(ActiveTransferRegistry.isPauseRequested("uidt-task", 3L))
        ActiveTransferRegistry.cancelActiveHooks("uidt-task")
        assertTrue(hookInvoked)

        // Chunk child tasks count as active task IDs (for reconciliation) but not top-level slots
        ActiveTransferRegistry.register("chunk-sub-1", 1L, "h.com", TaskRunner.chunkGroup, isUidt = false)
        assertEquals(setOf("uidt-task"), ActiveTransferRegistry.activeSlotsSnapshot().keys)
        assertEquals(setOf("uidt-task", "chunk-sub-1"), ActiveTransferRegistry.activeTaskIds())

        ActiveTransferRegistry.clear()
    }

    @Test
    fun wakeWorkNameIsGenerationScopedAndPauseRejectsRunningNonPausableTasks() {
        val nameGen1 = TransferDispatcher.wakeWorkName("t-wake", 1L)
        val nameGen2 = TransferDispatcher.wakeWorkName("t-wake", 2L)
        assertFalse(nameGen1 == nameGen2)
        assertTrue(nameGen1.contains("t-wake") && nameGen1.contains("1"))
        assertTrue(nameGen2.contains("t-wake") && nameGen2.contains("2"))

        val store = InMemoryTaskStore()
        val nonPausableDownload = makeTask("non-pause", allowPause = false, taskType = "DownloadTask")
        store.upsertTask(makeRow(nonPausableDownload, state = TaskState.running, generation = 1L))
        ActiveTransferRegistry.register("non-pause", 1L, "example.com", "default", isUidt = false)
        val nonPausableOutcome = TaskCoordinator.pauseInStore(store, "non-pause", 2000L)
        assertTrue(nonPausableOutcome.handled)
        assertFalse(nonPausableOutcome.result)
        assertFalse(nonPausableOutcome.isRunningPause)
        assertFalse(ActiveTransferRegistry.isPauseRequested("non-pause", 1L))

        val runningUpload = makeTask("up-pause", allowPause = true, taskType = "UploadTask")
        store.upsertTask(makeRow(runningUpload, state = TaskState.running, generation = 2L))
        ActiveTransferRegistry.register("up-pause", 2L, "example.com", "default", isUidt = false)
        val uploadOutcome = TaskCoordinator.pauseInStore(store, "up-pause", 2000L)
        assertTrue(uploadOutcome.handled)
        assertFalse(uploadOutcome.result)
        assertFalse(uploadOutcome.isRunningPause)
        assertFalse(ActiveTransferRegistry.isPauseRequested("up-pause", 2L))

        val pausableDownload = makeTask("ok-pause", allowPause = true, taskType = "DownloadTask")
        store.upsertTask(makeRow(pausableDownload, state = TaskState.running, generation = 3L))
        ActiveTransferRegistry.register("ok-pause", 3L, "example.com", "default", isUidt = false)
        val okOutcome = TaskCoordinator.pauseInStore(store, "ok-pause", 2000L)
        assertTrue(okOutcome.handled)
        assertTrue(okOutcome.result)
        assertTrue(okOutcome.isRunningPause)
        assertTrue(ActiveTransferRegistry.isPauseRequested("ok-pause", 3L))
    }
}
