package com.bbflight.background_downloader

import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class NativeRetryTest {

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

    private fun makeRetryTask(
        id: String = "retry-1",
        retries: Int = 3,
        retriesRemaining: Int = 3
    ): Task = Task(
        taskId = id,
        url = "https://example.com/$id",
        filename = "$id.bin",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = "default",
        updates = Updates.statusAndProgress,
        retries = retries,
        retriesRemaining = retriesRemaining,
        taskType = "DownloadTask"
    )

    @Test
    fun backoffMatchesDartExponentialScheduleAndCapsAt512Seconds() {
        assertEquals(2L, NativeRetry.calculateBackoffSeconds(retries = 3, nextRetriesRemaining = 2))
        assertEquals(4L, NativeRetry.calculateBackoffSeconds(retries = 3, nextRetriesRemaining = 1))
        assertEquals(8L, NativeRetry.calculateBackoffSeconds(retries = 3, nextRetriesRemaining = 0))
        // Retry 9 and 10 both cap at 2 << 8 = 512 seconds
        assertEquals(512L, NativeRetry.calculateBackoffSeconds(retries = 10, nextRetriesRemaining = 1))
        assertEquals(512L, NativeRetry.calculateBackoffSeconds(retries = 10, nextRetriesRemaining = 0))
    }

    @Test
    fun prepareAndStoreRetryDecrementsRetriesAndPreservesMetadata() {
        val store = InMemoryKeyValueStore()
        val task = makeRetryTask(id = "r-10", retries = 4, retriesRemaining = 2)
        val resumeData = ResumeData(task, "/tmp/partial.tmp", 2048L, "etag-1")
        var scheduledDelay = -1L

        val stored = NativeRetry.prepareAndStoreRetry(
            store = store,
            task = task,
            notificationConfigJsonString = """{"running":{"title":"Downloading"}}""",
            resumeData = resumeData,
            nowMillis = 10_000L
        ) { _, delaySeconds ->
            scheduledDelay = delaySeconds
        }

        assertEquals(8L, scheduledDelay)
        assertEquals(1, stored.task.retriesRemaining)
        assertEquals(10_000L, stored.scheduledAtMillis)
        assertEquals(18_000L, stored.retryAtMillis)
        assertEquals("""{"running":{"title":"Downloading"}}""", stored.notificationConfigJsonString)
        assertEquals(1, stored.resumeData?.task?.retriesRemaining)
        assertEquals("/tmp/partial.tmp", stored.resumeData?.data)
        assertTrue(store.hasRetryItem("r-10"))

        val retrieved = store.getRetryItem("r-10")
        assertNotNull(retrieved)
        assertEquals(stored, retrieved)

        val popped = store.popRetryItem("r-10")
        assertNotNull(popped)
        assertFalse(store.hasRetryItem("r-10"))
        assertNull(store.popRetryItem("r-10"))
    }

    @Test
    fun retryItemDecodesAcrossSchemaEvolutionAndIsolatesCorruptRows() {
        val store = InMemoryKeyValueStore()
        val valid = RetryItem(task = makeRetryTask("valid-retry", retries = 2, retriesRemaining = 1))
        store.putRetryItem(valid)
        store.put(NativeStoreNamespaces.RETRY_TASKS, "corrupt-retry", "{broken json")

        val minimalJsonWithUnknownField = """
            {
              "task": ${bdJson.encodeToString(makeRetryTask("evolved", retries = 1, retriesRemaining = 0))},
              "futureField": "ignored"
            }
        """.trimIndent()
        store.put(NativeStoreNamespaces.RETRY_TASKS, "evolved", minimalJsonWithUnknownField)

        assertNull(store.getRetryItem("corrupt-retry"))
        val evolved = store.getRetryItem("evolved")
        assertNotNull(evolved)
        assertNull(evolved?.notificationConfigJsonString)
        assertNull(evolved?.resumeData)
        assertEquals(0L, evolved?.scheduledAtMillis)

        val all = store.getAllRetryItems()
        assertEquals(setOf("valid-retry", "evolved"), all.map { it.task.taskId }.toSet())
    }

    @Test
    fun deleteResumeTempFileRemovesExistingFileOnly() {
        val tempFile = File.createTempFile("bd_retry_test_", ".tmp")
        assertTrue(tempFile.exists())
        val resumeData = ResumeData(makeRetryTask("tmp-del"), tempFile.absolutePath, 100L, null)
        NativeRetry.deleteResumeTempFile(resumeData)
        assertFalse(tempFile.exists())

        // No-op when file does not exist or resumeData is null
        NativeRetry.deleteResumeTempFile(null)
        NativeRetry.deleteResumeTempFile(ResumeData(makeRetryTask("tmp-empty"), "", 0L, null))
    }
}
