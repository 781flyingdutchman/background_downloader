package com.bbflight.background_downloader

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class NativeDependentTest {

    private class InMemoryKeyValueStore : KeyValueStore {
        private val buckets = HashMap<String, MutableMap<String, String>>()

        private fun bucket(namespace: String): MutableMap<String, String> =
            buckets.getOrPut(namespace) { LinkedHashMap() }

        override fun put(namespace: String, key: String, payload: String) {
            bucket(namespace)[key] = payload
        }

        override fun get(namespace: String, key: String): String? =
            buckets[namespace]?.get(key)

        override fun contains(namespace: String, key: String): Boolean =
            buckets[namespace]?.containsKey(key) == true

        override fun getAll(namespace: String): Map<String, String> =
            buckets[namespace]?.toMap() ?: emptyMap()

        override fun keys(namespace: String): Set<String> =
            buckets[namespace]?.keys?.toSet() ?: emptySet()

        override fun count(namespace: String): Int =
            buckets[namespace]?.size ?: 0

        override fun delete(namespace: String, key: String): Boolean =
            buckets[namespace]?.remove(key) != null

        override fun clear(namespace: String) {
            buckets.remove(namespace)
        }

        override fun popAll(namespace: String): Map<String, String> {
            val existing = buckets.remove(namespace) ?: return emptyMap()
            return existing.toMap()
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

    private fun sampleTask(
        taskId: String,
        startAfterTaskIds: List<String>? = null,
        startAfterRequires: Int? = null,
        group: String = "default"
    ): Task = Task(
        taskId = taskId,
        url = "https://example.com/$taskId",
        filename = "$taskId.bin",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.temporary,
        group = group,
        updates = Updates.status,
        options = if (startAfterTaskIds != null || startAfterRequires != null) {
            TaskOptions(
                startAfterTaskIds = startAfterTaskIds,
                startAfterRequires = startAfterRequires
            )
        } else {
            null
        },
        taskType = "DownloadTask"
    )

    @Before
    fun resetCounters() {
        NativeDependent.resetAccessCountForTesting()
    }

    @Test
    fun dependentItemAndTaskOptionsSerializationRoundTrip() {
        val store = InMemoryKeyValueStore()
        val task = sampleTask(
            taskId = "dep_serial",
            startAfterTaskIds = listOf("prereq_a", "prereq_b"),
            startAfterRequires = TaskStatus.complete.ordinal
        )
        val item = DependentItem(
            task = task,
            notificationConfigJsonString = "{\"running\":{\"title\":\"Running\"}}",
            remainingDependencyIds = mutableListOf("prereq_b"),
            startAfterRequires = TaskStatus.complete.ordinal,
            createdAtMillis = 123_456_789L
        )
        store.putDependentItem(item)
        assertTrue(store.hasDependentItem("dep_serial"))

        val decoded = store.getDependentItem("dep_serial")
        assertNotNull(decoded)
        assertEquals("dep_serial", decoded!!.task.taskId)
        assertEquals(
            listOf("prereq_a", "prereq_b"),
            decoded.task.options?.startAfterTaskIds
        )
        assertEquals(
            TaskStatus.complete.ordinal,
            decoded.task.options?.startAfterRequires
        )
        assertEquals(listOf("prereq_b"), decoded.remainingDependencyIds)
        assertEquals(TaskStatus.complete.ordinal, decoded.startAfterRequires)
        assertEquals(123_456_789L, decoded.createdAtMillis)
        assertEquals(
            "{\"running\":{\"title\":\"Running\"}}",
            decoded.notificationConfigJsonString
        )

        val popped = store.popDependentItem("dep_serial")
        assertNotNull(popped)
        assertFalse(store.hasDependentItem("dep_serial"))
        assertNull(store.getDependentItem("dep_serial"))
    }

    @Test
    fun evaluateDependenciesHandlesActiveRecentMismatchMissingAndCycles() = runTest {
        val store = InMemoryKeyValueStore()
        val now = 1_000_000L

        // Active prerequisite -> Wait
        val depWait = sampleTask(
            taskId = "dep_wait",
            startAfterTaskIds = listOf("active_1", "active_2"),
            startAfterRequires = TaskStatus.complete.ordinal
        )
        val waitDecision = NativeDependent.evaluateDependenciesWithStore(
            store = store,
            task = depWait,
            nowMillis = now,
            isActive = { id -> id == "active_1" || id == "active_2" }
        )
        assertEquals(
            EnqueueDependencyDecision.Wait(listOf("active_1", "active_2")),
            waitDecision
        )

        // Recently completed matching prerequisite -> StartImmediately
        NativeDependent.recordRecentCompletion(store, "done_ok", TaskStatus.complete, now - 2_000L)
        val depImmediate = sampleTask(
            taskId = "dep_immediate",
            startAfterTaskIds = listOf("done_ok"),
            startAfterRequires = TaskStatus.complete.ordinal
        )
        assertEquals(
            EnqueueDependencyDecision.StartImmediately,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = depImmediate,
                nowMillis = now,
                isActive = { false }
            )
        )

        // Recently completed with mismatched status -> Discard
        NativeDependent.recordRecentCompletion(store, "done_failed", TaskStatus.failed, now - 1_000L)
        val depMismatch = sampleTask(
            taskId = "dep_mismatch",
            startAfterTaskIds = listOf("done_failed"),
            startAfterRequires = TaskStatus.complete.ordinal
        )
        assertEquals(
            EnqueueDependencyDecision.Discard,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = depMismatch,
                nowMillis = now,
                isActive = { false }
            )
        )

        // Missing prerequisite (not active and not in 10s recent completions) -> Discard
        val depMissing = sampleTask(
            taskId = "dep_missing",
            startAfterTaskIds = listOf("never_existed")
        )
        assertEquals(
            EnqueueDependencyDecision.Discard,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = depMissing,
                nowMillis = now,
                isActive = { false }
            )
        )

        // Expired recent completion (>10s old) -> Discard
        NativeDependent.recordRecentCompletion(store, "expired_ok", TaskStatus.complete, now - 10_001L)
        val depExpiredRecent = sampleTask(
            taskId = "dep_expired_recent",
            startAfterTaskIds = listOf("expired_ok")
        )
        assertEquals(
            EnqueueDependencyDecision.Discard,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = depExpiredRecent,
                nowMillis = now,
                isActive = { false }
            )
        )

        // Self-cycle -> Discard
        val selfCycle = sampleTask(
            taskId = "self_cycle",
            startAfterTaskIds = listOf("self_cycle")
        )
        assertEquals(
            EnqueueDependencyDecision.Discard,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = selfCycle,
                nowMillis = now,
                isActive = { false }
            )
        )

        // Indirect cycle: C waits on B, enqueue B waiting on C -> Discard
        store.putDependentItem(
            DependentItem(
                task = sampleTask("node_c", startAfterTaskIds = listOf("node_b")),
                remainingDependencyIds = mutableListOf("node_b"),
                createdAtMillis = now
            )
        )
        val nodeB = sampleTask("node_b", startAfterTaskIds = listOf("node_c"))
        assertEquals(
            EnqueueDependencyDecision.Discard,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = nodeB,
                nowMillis = now,
                isActive = { true }
            )
        )
    }

    @Test
    fun processCompletionInStoreHandlesFanInMismatchAndNullRequires() {
        val store = InMemoryKeyValueStore()
        val now = 2_000_000L

        // Fan-in: dep_fan waits for A and B both completing.
        store.putDependentItem(
            DependentItem(
                task = sampleTask(
                    "dep_fan",
                    startAfterTaskIds = listOf("prereq_a", "prereq_b"),
                    startAfterRequires = TaskStatus.complete.ordinal
                ),
                remainingDependencyIds = mutableListOf("prereq_a", "prereq_b"),
                startAfterRequires = TaskStatus.complete.ordinal,
                createdAtMillis = now
            )
        )
        // Null requires: dep_any accepts any final status.
        store.putDependentItem(
            DependentItem(
                task = sampleTask("dep_any", startAfterTaskIds = listOf("prereq_fail")),
                remainingDependencyIds = mutableListOf("prereq_fail"),
                startAfterRequires = null,
                createdAtMillis = now
            )
        )
        // Strict complete: dep_strict rejects failed status.
        store.putDependentItem(
            DependentItem(
                task = sampleTask(
                    "dep_strict",
                    startAfterTaskIds = listOf("prereq_fail"),
                    startAfterRequires = TaskStatus.complete.ordinal
                ),
                remainingDependencyIds = mutableListOf("prereq_fail"),
                startAfterRequires = TaskStatus.complete.ordinal,
                createdAtMillis = now
            )
        )

        // Completing A leaves dep_fan waiting on B.
        val first = NativeDependent.processCompletionInStore(
            store = store,
            taskId = "prereq_a",
            status = TaskStatus.complete,
            nowMillis = now + 100L
        )
        assertTrue(first.first.isEmpty())
        assertTrue(first.second.isEmpty())
        assertEquals(listOf("prereq_b"), store.getDependentItem("dep_fan")?.remainingDependencyIds)

        // Completing B launches dep_fan.
        val second = NativeDependent.processCompletionInStore(
            store = store,
            taskId = "prereq_b",
            status = TaskStatus.complete,
            nowMillis = now + 200L
        )
        assertTrue(second.first.isEmpty())
        assertEquals(listOf("dep_fan"), second.second.map { it.task.taskId })
        assertFalse(store.hasDependentItem("dep_fan"))

        // Failing prereq_fail cancels dep_strict and launches dep_any.
        val third = NativeDependent.processCompletionInStore(
            store = store,
            taskId = "prereq_fail",
            status = TaskStatus.failed,
            nowMillis = now + 300L
        )
        assertEquals(listOf("dep_strict"), third.first.map { it.task.taskId })
        assertEquals(listOf("dep_any"), third.second.map { it.task.taskId })
        assertFalse(store.hasDependentItem("dep_strict"))
        assertFalse(store.hasDependentItem("dep_any"))

        // Recent completion lookup works within 10s and returns null after 10s.
        assertEquals(
            TaskStatus.failed,
            NativeDependent.recentCompletionStatus(store, "prereq_fail", now + 10_299L)
        )
        assertNull(
            NativeDependent.recentCompletionStatus(store, "prereq_fail", now + 10_301L)
        )
    }

    @Test
    fun modulo100PurgeOnlyRunsEvery100StoreAccesses() {
        val store = InMemoryKeyValueStore()
        val createdAt = 1_000_000L
        val over24Hours = createdAt + NativeDependent.EXPIRATION_WINDOW_MS + 1_000L

        store.putDependentItem(
            DependentItem(
                task = sampleTask("stale_dep", startAfterTaskIds = listOf("a")),
                remainingDependencyIds = mutableListOf("a"),
                createdAtMillis = createdAt
            )
        )
        store.putDependentItem(
            DependentItem(
                task = sampleTask("fresh_dep", startAfterTaskIds = listOf("a")),
                remainingDependencyIds = mutableListOf("a"),
                createdAtMillis = over24Hours - 1_000L
            )
        )

        for (i in 1 until NativeDependent.PURGE_EVERY_N_ACCESSES) {
            val purged = NativeDependent.maybePurgeExpired(store, over24Hours)
            assertEquals(i, NativeDependent.currentAccessCountForTesting())
            assertTrue(purged.isEmpty())
        }
        assertTrue(store.hasDependentItem("stale_dep"))
        assertTrue(store.hasDependentItem("fresh_dep"))

        val purgedAt100 = NativeDependent.maybePurgeExpired(store, over24Hours)
        assertEquals(NativeDependent.PURGE_EVERY_N_ACCESSES, NativeDependent.currentAccessCountForTesting())
        assertEquals(listOf("stale_dep"), purgedAt100.map { it.task.taskId })
        assertFalse(store.hasDependentItem("stale_dep"))
        assertTrue(store.hasDependentItem("fresh_dep"))
    }

    @Test
    fun corruptRowInDependentBucketDoesNotBreakDecodingValidItems() {
        val store = InMemoryKeyValueStore()
        store.put(NativeStoreNamespaces.DEPENDENT_TASKS, "corrupt", "{not valid json")
        val validItem = DependentItem(
            task = sampleTask("valid_dep", startAfterTaskIds = listOf("p1")),
            remainingDependencyIds = mutableListOf("p1"),
            createdAtMillis = 500L
        )
        store.put(
            NativeStoreNamespaces.DEPENDENT_TASKS,
            "valid_dep",
            bdJson.encodeToString(validItem)
        )

        val items = store.getAllDependentItems()
        assertEquals(1, items.size)
        assertEquals("valid_dep", items.single().task.taskId)
    }

    @Test
    fun dependentItemMatchedAnySerializationAndLegacyDefault() {
        val store = InMemoryKeyValueStore()
        val itemWithMatched = DependentItem(
            task = sampleTask(
                taskId = "dep_matched",
                startAfterTaskIds = listOf("a", "b"),
                startAfterRequires = TaskStatus.failed.ordinal
            ),
            remainingDependencyIds = mutableListOf("b"),
            startAfterRequires = TaskStatus.failed.ordinal,
            createdAtMillis = 42L,
            matchedAny = true
        )
        store.putDependentItem(itemWithMatched)
        val decoded = store.getDependentItem("dep_matched")
        assertNotNull(decoded)
        assertTrue(decoded!!.matchedAny)

        // Legacy payload without "matchedAny" field defaults to false.
        val legacyJson = bdJson.encodeToString(itemWithMatched).replace(",\"matchedAny\":true", "")
        store.put(NativeStoreNamespaces.DEPENDENT_TASKS, "dep_legacy", legacyJson)
        val legacyDecoded = store.getDependentItem("dep_legacy")
        assertNotNull(legacyDecoded)
        assertFalse(legacyDecoded!!.matchedAny)
    }

    @Test
    fun anyMatchModeEvaluatesAndWaitsForAllPrerequisites() = runTest {
        val store = InMemoryKeyValueStore()
        val now = 3_000_000L

        NativeDependent.recordRecentCompletion(store, "done_ok_1", TaskStatus.complete, now - 500L)
        NativeDependent.recordRecentCompletion(store, "done_ok_2", TaskStatus.complete, now - 400L)
        NativeDependent.recordRecentCompletion(store, "done_fail", TaskStatus.failed, now - 300L)
        NativeDependent.recordRecentCompletion(store, "done_canceled", TaskStatus.canceled, now - 200L)

        // A completed (10s) + B active -> Wait([B], matchedAny = false)
        assertEquals(
            EnqueueDependencyDecision.Wait(listOf("active_b"), matchedAny = false),
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = sampleTask(
                    "eval_1",
                    startAfterTaskIds = listOf("done_ok_1", "active_b"),
                    startAfterRequires = TaskStatus.failed.ordinal
                ),
                nowMillis = now,
                isActive = { it == "active_b" }
            )
        )

        // A failed (10s) + B active -> Wait([B], matchedAny = true)
        assertEquals(
            EnqueueDependencyDecision.Wait(listOf("active_b"), matchedAny = true),
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = sampleTask(
                    "eval_2",
                    startAfterTaskIds = listOf("done_fail", "active_b"),
                    startAfterRequires = TaskStatus.failed.ordinal
                ),
                nowMillis = now,
                isActive = { it == "active_b" }
            )
        )

        // A failed (10s) + B completed (10s) -> StartImmediately
        assertEquals(
            EnqueueDependencyDecision.StartImmediately,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = sampleTask(
                    "eval_3",
                    startAfterTaskIds = listOf("done_fail", "done_ok_1"),
                    startAfterRequires = TaskStatus.failed.ordinal
                ),
                nowMillis = now,
                isActive = { false }
            )
        )

        // Both A and B completed (10s) -> Discard
        assertEquals(
            EnqueueDependencyDecision.Discard,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = sampleTask(
                    "eval_4",
                    startAfterTaskIds = listOf("done_ok_1", "done_ok_2"),
                    startAfterRequires = TaskStatus.failed.ordinal
                ),
                nowMillis = now,
                isActive = { false }
            )
        )

        // Canceled ANY mode works identically.
        assertEquals(
            EnqueueDependencyDecision.StartImmediately,
            NativeDependent.evaluateDependenciesWithStore(
                store = store,
                task = sampleTask(
                    "eval_canceled",
                    startAfterTaskIds = listOf("done_canceled", "done_ok_1"),
                    startAfterRequires = TaskStatus.canceled.ordinal
                ),
                nowMillis = now,
                isActive = { false }
            )
        )
    }

    @Test
    fun processCompletionInStoreAnyMatchWaitsForAllBeforeLaunchOrCancel() {
        val store = InMemoryKeyValueStore()
        val now = 4_000_000L

        // Case 1: B fails first, then A completes -> stays waiting until A completes, then launches.
        store.putDependentItem(
            DependentItem(
                task = sampleTask(
                    "any_b_then_a",
                    startAfterTaskIds = listOf("p_a1", "p_b1"),
                    startAfterRequires = TaskStatus.failed.ordinal
                ),
                remainingDependencyIds = mutableListOf("p_a1", "p_b1"),
                startAfterRequires = TaskStatus.failed.ordinal,
                createdAtMillis = now
            )
        )
        val bFails = NativeDependent.processCompletionInStore(store, "p_b1", TaskStatus.failed, now + 10L)
        assertTrue(bFails.first.isEmpty())
        assertTrue(bFails.second.isEmpty())
        val storedAfterB = store.getDependentItem("any_b_then_a")
        assertNotNull(storedAfterB)
        assertEquals(listOf("p_a1"), storedAfterB!!.remainingDependencyIds)
        assertTrue(storedAfterB.matchedAny)

        val aCompletes = NativeDependent.processCompletionInStore(store, "p_a1", TaskStatus.complete, now + 20L)
        assertTrue(aCompletes.first.isEmpty())
        assertEquals(listOf("any_b_then_a"), aCompletes.second.map { it.task.taskId })
        assertFalse(store.hasDependentItem("any_b_then_a"))

        // Case 2: A completes first, then B fails -> stays waiting until B fails, then launches.
        store.putDependentItem(
            DependentItem(
                task = sampleTask(
                    "any_a_then_b",
                    startAfterTaskIds = listOf("p_a2", "p_b2"),
                    startAfterRequires = TaskStatus.notFound.ordinal
                ),
                remainingDependencyIds = mutableListOf("p_a2", "p_b2"),
                startAfterRequires = TaskStatus.notFound.ordinal,
                createdAtMillis = now
            )
        )
        val aOk2 = NativeDependent.processCompletionInStore(store, "p_a2", TaskStatus.complete, now + 30L)
        assertTrue(aOk2.first.isEmpty())
        assertTrue(aOk2.second.isEmpty())
        assertFalse(store.getDependentItem("any_a_then_b")!!.matchedAny)

        val bNotFound2 = NativeDependent.processCompletionInStore(store, "p_b2", TaskStatus.notFound, now + 40L)
        assertTrue(bNotFound2.first.isEmpty())
        assertEquals(listOf("any_a_then_b"), bNotFound2.second.map { it.task.taskId })

        // Case 3: Both A and B complete -> waits for both, then emits canceled.
        store.putDependentItem(
            DependentItem(
                task = sampleTask(
                    "any_none_matched",
                    startAfterTaskIds = listOf("p_a3", "p_b3"),
                    startAfterRequires = TaskStatus.failed.ordinal
                ),
                remainingDependencyIds = mutableListOf("p_a3", "p_b3"),
                startAfterRequires = TaskStatus.failed.ordinal,
                createdAtMillis = now
            )
        )
        val aOk3 = NativeDependent.processCompletionInStore(store, "p_a3", TaskStatus.complete, now + 50L)
        assertTrue(aOk3.first.isEmpty())
        assertTrue(aOk3.second.isEmpty())

        val bOk3 = NativeDependent.processCompletionInStore(store, "p_b3", TaskStatus.complete, now + 60L)
        assertEquals(listOf("any_none_matched"), bOk3.first.map { it.task.taskId })
        assertTrue(bOk3.second.isEmpty())
        assertFalse(store.hasDependentItem("any_none_matched"))
    }
}
