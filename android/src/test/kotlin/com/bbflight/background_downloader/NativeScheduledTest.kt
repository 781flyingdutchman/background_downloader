package com.bbflight.background_downloader

import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeScheduledTest {

    private class InMemoryKeyValueStore : KeyValueStore {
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
            val popped = getAll(namespace)
            clear(namespace)
            return popped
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

    private fun makeTask(
        id: String = "sched-1",
        taskType: String = "DownloadTask",
        earliestStartTime: Long? = null
    ): Task = Task(
        taskId = id,
        url = if (taskType == "LogicalTask") "" else "https://example.com/$id",
        filename = "$id.bin",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = "default",
        updates = Updates.statusAndProgress,
        options = earliestStartTime?.let { TaskOptions(earliestStartTime = it) },
        taskType = taskType,
        protocol = if (taskType == "LogicalTask") "callback" else null
    )

    @Test
    fun computeDelayMillisRespectsPastPresentParallelAndLogicalTasks() {
        val now = 10_000L
        assertNull(NativeScheduled.computeDelayMillis(makeTask(earliestStartTime = null), now))
        assertNull(NativeScheduled.computeDelayMillis(makeTask(earliestStartTime = 10_000L), now))
        assertNull(NativeScheduled.computeDelayMillis(makeTask(earliestStartTime = 9_500L), now))
        assertNull(
            NativeScheduled.computeDelayMillis(
                makeTask(taskType = "ParallelDownloadTask", earliestStartTime = 20_000L),
                now
            )
        )
        assertEquals(
            5_000L,
            NativeScheduled.computeDelayMillis(makeTask(earliestStartTime = 15_000L), now)
        )
        assertEquals(
            7_500L,
            NativeScheduled.computeDelayMillis(
                makeTask(taskType = "LogicalTask", earliestStartTime = 17_500L),
                now
            )
        )
    }

    @Test
    fun prepareAndStoreScheduledPersistsRetrievesAndPops() {
        val store = InMemoryKeyValueStore()
        val task = makeTask(id = "sched-10", earliestStartTime = 25_000L)
        var capturedDelay = -1L

        val stored = NativeScheduled.prepareAndStoreScheduled(
            store = store,
            task = task,
            notificationConfigJsonString = """{"running":{"title":"Scheduled"}}""",
            nowMillis = 10_000L
        ) { _, delayMillis ->
            capturedDelay = delayMillis
        }

        assertNotNull(stored)
        assertEquals(15_000L, capturedDelay)
        assertEquals(10_000L, stored?.scheduledAtMillis)
        assertEquals(25_000L, stored?.earliestStartTimeMillis)
        assertEquals(25_000L, stored?.task?.options?.earliestStartTime)
        assertEquals("""{"running":{"title":"Scheduled"}}""", stored?.notificationConfigJsonString)
        assertTrue(store.hasScheduledItem("sched-10"))

        val retrieved = store.getScheduledItem("sched-10")
        assertEquals(stored, retrieved)

        val popped = store.popScheduledItem("sched-10")
        assertEquals(stored, popped)
        assertFalse(store.hasScheduledItem("sched-10"))
        assertNull(store.popScheduledItem("sched-10"))
    }

    @Test
    fun scheduledItemDecodesAcrossSchemaEvolutionAndIsolatesCorruptRows() {
        val store = InMemoryKeyValueStore()
        val valid = ScheduledItem(
            task = makeTask("valid-sched", earliestStartTime = 50_000L),
            scheduledAtMillis = 10_000L,
            earliestStartTimeMillis = 50_000L
        )
        store.putScheduledItem(valid)
        store.put(NativeStoreNamespaces.SCHEDULED_TASKS, "corrupt-sched", "{broken json")

        val minimalJsonWithUnknownField = """
            {
              "task": ${bdJson.encodeToString(makeTask("evolved", earliestStartTime = 60_000L))},
              "futureField": "ignored"
            }
        """.trimIndent()
        store.put(NativeStoreNamespaces.SCHEDULED_TASKS, "evolved", minimalJsonWithUnknownField)

        assertNull(store.getScheduledItem("corrupt-sched"))
        val evolved = store.getScheduledItem("evolved")
        assertNotNull(evolved)
        assertEquals(60_000L, evolved?.task?.options?.earliestStartTime)
        assertEquals(0L, evolved?.scheduledAtMillis)

        val all = store.getAllScheduledItems()
        assertEquals(setOf("valid-sched", "evolved"), all.map { it.task.taskId }.toSet())
    }
}
