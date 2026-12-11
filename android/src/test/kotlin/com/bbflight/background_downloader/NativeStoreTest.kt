package com.bbflight.background_downloader

import android.content.ContextWrapper
import android.content.SharedPreferences
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeStoreTest {

    private class FakeKeyValueStore(
        private val failTransactionCommit: Boolean = false
    ) : KeyValueStore {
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

        override fun <T> inTransaction(block: () -> T): T {
            val snapshot = HashMap<String, LinkedHashMap<String, String>>()
            for ((ns, map) in namespaces) {
                snapshot[ns] = LinkedHashMap(map)
            }
            return try {
                val result = block()
                if (failTransactionCommit) {
                    throw IllegalStateException("Simulated commit failure")
                }
                result
            } catch (t: Throwable) {
                namespaces.clear()
                namespaces.putAll(snapshot)
                throw t
            }
        }
    }

    private class InMemorySharedPreferences : SharedPreferences {
        val data = LinkedHashMap<String, Any?>()

        override fun getAll(): MutableMap<String, *> = LinkedHashMap(data)

        override fun getString(key: String?, defValue: String?): String? =
            (data[key] as? String) ?: defValue

        @Suppress("UNCHECKED_CAST")
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
            (data[key] as? MutableSet<String>) ?: defValues

        override fun getInt(key: String?, defValue: Int): Int =
            (data[key] as? Int) ?: defValue

        override fun getLong(key: String?, defValue: Long): Long =
            (data[key] as? Long) ?: defValue

        override fun getFloat(key: String?, defValue: Float): Float =
            (data[key] as? Float) ?: defValue

        override fun getBoolean(key: String?, defValue: Boolean): Boolean =
            (data[key] as? Boolean) ?: defValue

        override fun contains(key: String?): Boolean = data.containsKey(key)

        override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
            private val pending = LinkedHashMap<String, Any?>()
            private val removals = HashSet<String>()
            private var clearAll = false

            override fun putString(key: String?, value: String?): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putStringSet(
                key: String?,
                values: MutableSet<String>?
            ): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = values
            }

            override fun putInt(key: String?, value: Int): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putLong(key: String?, value: Long): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putFloat(key: String?, value: Float): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun remove(key: String?): SharedPreferences.Editor = apply {
                if (key != null) removals.add(key)
            }

            override fun clear(): SharedPreferences.Editor = apply {
                clearAll = true
            }

            override fun commit(): Boolean {
                apply()
                return true
            }

            override fun apply() {
                if (clearAll) {
                    data.clear()
                }
                removals.forEach { data.remove(it) }
                data.putAll(pending)
            }
        }

        override fun registerOnSharedPreferenceChangeListener(
            listener: SharedPreferences.OnSharedPreferenceChangeListener?
        ) = Unit

        override fun unregisterOnSharedPreferenceChangeListener(
            listener: SharedPreferences.OnSharedPreferenceChangeListener?
        ) = Unit
    }

    private fun makeTask(id: String): Task = Task(
        taskId = id,
        url = "https://example.com/$id",
        filename = "$id.bin",
        headers = mapOf("X-Test" to "1"),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = "default",
        updates = Updates.statusAndProgress,
        taskType = "DownloadTask"
    )

    @Test
    fun taskHelpersIsolatePoisonPillRows() {
        val store = FakeKeyValueStore()
        val valid1 = makeTask("valid1")
        val valid2 = makeTask("valid2")
        store.putTask(valid1)
        store.put(NativeStoreNamespaces.TASKS, "corrupt", "{not valid json")
        store.putTask(valid2)

        assertTrue(store.hasTask("corrupt"))
        assertNull(store.getTask("corrupt"))

        val all = store.getAllTasks()
        assertEquals(setOf("valid1", "valid2"), all.keys)
        assertEquals(valid1.url, all["valid1"]?.url)
        assertEquals(valid2.url, all["valid2"]?.url)
    }

    @Test
    fun popAllAndPutAndDeleteAreAtomicInContract() {
        val store = FakeKeyValueStore()
        store.putTask(makeTask("t1"))
        store.putAndDelete(
            putNamespace = NativeStoreNamespaces.STATUS_UPDATES,
            putKey = "t1",
            putPayload = """{"status":2}""",
            deleteNamespace = NativeStoreNamespaces.TASKS,
            deleteKey = "t1"
        )
        assertFalse(store.hasTask("t1"))
        val popped = store.popAll(NativeStoreNamespaces.STATUS_UPDATES)
        assertEquals(mapOf("t1" to """{"status":2}"""), popped)
        assertEquals(0, store.count(NativeStoreNamespaces.STATUS_UPDATES))
    }

    @Test
    fun schemaEvolutionToleratesMissingOptionalDefaultsAndRemovedFields() {
        // Minimal legacy Task JSON omitting newer defaulted fields (displayName, stallTimeout,
        // transferHints, protocol, protocolData, options, priority, allowPause, retries) AND
        // containing unknown removed fields
        val legacyWithExtraFields = """
            {
              "taskId": "legacy-1",
              "url": "https://example.com/legacy.bin",
              "filename": "legacy.bin",
              "headers": {"Accept": "*/*"},
              "baseDirectory": 0,
              "group": "g1",
              "updates": 3,
              "taskType": "DownloadTask",
              "removedLegacyFlag": true,
              "futureNestedObject": {"a": 1, "b": "two"}
            }
        """.trimIndent()

        val decodedTask = bdJson.decodeFromString<Task>(legacyWithExtraFields)
        assertEquals("legacy-1", decodedTask.taskId)
        assertEquals("https://example.com/legacy.bin", decodedTask.url)
        assertEquals(5, decodedTask.priority)
        assertEquals("", decodedTask.displayName)
        assertFalse(decodedTask.allowPause)
        assertNull(decodedTask.options)
        assertNull(decodedTask.protocol)

        val updateJson = """
            {
              "task": $legacyWithExtraFields,
              "taskStatus": 2,
              "responseStatusCode": 200,
              "removedField": "ignored"
            }
        """.trimIndent()
        val decodedUpdate = bdJson.decodeFromString<TaskStatusUpdate>(updateJson)
        assertEquals("legacy-1", decodedUpdate.task.taskId)
        assertEquals(TaskStatus.complete, decodedUpdate.taskStatus)
        assertEquals(200, decodedUpdate.responseStatusCode)

        val resumeJson = """
            {
              "task": $legacyWithExtraFields,
              "data": "/tmp/part.tmp",
              "requiredStartByte": 512,
              "eTag": "\"abc\"",
              "obsoleteField": 99
            }
        """.trimIndent()
        val decodedResume = bdJson.decodeFromString<ResumeData>(resumeJson)
        assertEquals("legacy-1", decodedResume.task.taskId)
        assertEquals("/tmp/part.tmp", decodedResume.data)
        assertEquals(512L, decodedResume.requiredStartByte)
    }

    @Test
    fun sqliteTapBackingStoreWorksWithNotificationTapStoreEngine() {
        val kv = FakeKeyValueStore()
        val backing = SqliteTapBackingStore(kv)
        val engine = NotificationTapStoreEngine(backing) { 1000L }

        val token = engine.register(
            notificationId = -99,
            taskJson = bdJson.encodeToString(makeTask("tap-1")),
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        assertEquals(1, backing.size())
        val resolved = engine.resolve(-99, token)
        assertNotNull(resolved)
        assertEquals(-99, resolved?.notificationId)

        engine.remove(-99)
        assertEquals(0, backing.size())
    }

    @Test
    fun migrateLegacyPrefsImportsAllMapsAndPreservesPrefsOnCommitFailure() {
        val defaultPrefs = InMemorySharedPreferences()
        val tapPrefs = InMemorySharedPreferences()

        val t1Json = bdJson.encodeToString(makeTask("t1"))
        val t2InvalidLegacyJson = """{"corruptOnly": 123}"""
        defaultPrefs.data[BDPlugin.keyTasksMap] =
            """{"t1":$t1Json,"t2":$t2InvalidLegacyJson}"""
        defaultPrefs.data[BDPlugin.keyStatusUpdateMap] =
            """{"s1":"status-payload-1"}"""
        defaultPrefs.data[BDPlugin.keyProgressUpdateMap] =
            """{"p1":"progress-payload-1"}"""
        defaultPrefs.data[BDPlugin.keyResumeDataMap] =
            """{"r1":"resume-payload-1"}"""
        tapPrefs.data["tap_10"] = """{"token":"abc"}"""
        defaultPrefs.data[BDPlugin.keyRequireWiFi] = 2

        // If transaction fails, legacy prefs MUST NOT be deleted
        val failingStore = FakeKeyValueStore(failTransactionCommit = true)
        runCatching {
            NativeStore.migrateLegacyPrefsIfNeeded(
                context = ContextWrapper(null),
                store = failingStore,
                defaultPrefs = defaultPrefs,
                tapPrefs = tapPrefs
            )
        }
        assertTrue(defaultPrefs.contains(BDPlugin.keyTasksMap))
        assertTrue(tapPrefs.contains("tap_10"))

        // When transaction succeeds, valid rows migrate and legacy map keys are removed
        val store = FakeKeyValueStore()
        NativeStore.migrateLegacyPrefsIfNeeded(
            context = ContextWrapper(null),
            store = store,
            defaultPrefs = defaultPrefs,
            tapPrefs = tapPrefs
        )

        assertEquals("1", store.get(NativeStoreNamespaces.META, "migrated_legacy_prefs_v1"))
        assertEquals("t1", store.getTask("t1")?.taskId)
        assertNull(store.getTask("t2")) // corrupt entry skipped safely
        assertEquals(1, store.getAllTasks().size)
        assertEquals("status-payload-1", store.get(NativeStoreNamespaces.STATUS_UPDATES, "s1"))
        assertEquals("progress-payload-1", store.get(NativeStoreNamespaces.PROGRESS_UPDATES, "p1"))
        assertEquals("resume-payload-1", store.get(NativeStoreNamespaces.RESUME_DATA, "r1"))
        assertEquals("""{"token":"abc"}""", store.get(NativeStoreNamespaces.NOTIFICATION_TAPS, "tap_10"))

        assertFalse(defaultPrefs.contains(BDPlugin.keyTasksMap))
        assertFalse(defaultPrefs.contains(BDPlugin.keyStatusUpdateMap))
        assertFalse(defaultPrefs.contains(BDPlugin.keyProgressUpdateMap))
        assertFalse(defaultPrefs.contains(BDPlugin.keyResumeDataMap))
        assertEquals(0, tapPrefs.data.size)
        // Scalar config settings stay untouched in SharedPreferences
        assertEquals(2, defaultPrefs.getInt(BDPlugin.keyRequireWiFi, 0))

        // Idempotent second run does not overwrite existing entries even if legacy prefs mutated
        defaultPrefs.data[BDPlugin.keyStatusUpdateMap] = """{"s1":"stale"}"""
        NativeStore.migrateLegacyPrefsIfNeeded(
            context = ContextWrapper(null),
            store = store,
            defaultPrefs = defaultPrefs,
            tapPrefs = tapPrefs
        )
        assertEquals("status-payload-1", store.get(NativeStoreNamespaces.STATUS_UPDATES, "s1"))
    }

    @Test
    fun resumeDataAndPausedTaskHelpersRoundTripDeleteByGroupAndIsolatePoisonPills() {
        val store = FakeKeyValueStore()
        val taskA = makeTask("a1").copyWith(group = "groupA")
        val taskA2 = makeTask("a2").copyWith(group = "groupA")
        val taskB = makeTask("b1").copyWith(group = "groupB")
        val resumeA = ResumeData(taskA, "/tmp/a1.tmp", 1024L, "\"etag-a1\"")
        val resumeA2 = ResumeData(taskA2, "/tmp/a2.tmp", 2048L, null)
        val resumeB = ResumeData(taskB, "/tmp/b1.tmp", 4096L, "\"etag-b1\"")

        store.putResumeData(resumeA)
        store.putResumeData(resumeA2)
        store.putResumeData(resumeB)
        store.put(NativeStoreNamespaces.RESUME_DATA, "corrupt", "{not valid json")

        // Round-trip & poison-pill resilience
        assertEquals(resumeA, store.getResumeData("a1"))
        assertTrue(store.hasResumeData("a1"))
        assertEquals(resumeB, store.getResumeData("b1"))
        assertNull(store.getResumeData("corrupt"))
        assertFalse(store.hasResumeData("corrupt"))
        assertNull(store.getResumeData("missing"))
        assertFalse(store.hasResumeData("missing"))

        // Non-destructive get vs destructive pop & delete
        assertEquals(resumeA, store.popResumeData("a1"))
        assertNull(store.getResumeData("a1"))
        assertNotNull(store.getResumeData("a2"))

        store.putResumeData(resumeA)
        assertTrue(store.deleteResumeData("a1"))
        assertFalse(store.deleteResumeData("a1"))
        assertNull(store.getResumeData("a1"))

        val deletedGroupA = store.deleteResumeDataForGroup("groupA")
        assertEquals(listOf(resumeA2), deletedGroupA)
        assertNull(store.getResumeData("a2"))
        assertEquals(resumeB, store.getResumeData("b1"))
        assertTrue(store.contains(NativeStoreNamespaces.RESUME_DATA, "corrupt"))

        store.clearResumeData()
        assertFalse(store.hasResumeData("b1"))
        assertFalse(store.contains(NativeStoreNamespaces.RESUME_DATA, "corrupt"))

        // PAUSED_TASKS namespace round-trip, group filter, and cleanup
        store.putPausedTask(taskA)
        store.putPausedTask(taskA2)
        store.putPausedTask(taskB)
        store.put(NativeStoreNamespaces.PAUSED_TASKS, "corrupt", "{not valid json")

        assertEquals(taskA, store.getPausedTask("a1"))
        assertNull(store.getPausedTask("corrupt"))
        assertEquals(3, store.getAllPausedTasks().size)
        assertEquals(2, store.getAllPausedTasks(group = "groupA").size)
        assertEquals(1, store.getAllPausedTasks(group = "groupB").size)

        assertTrue(store.deletePausedTask("a1"))
        assertFalse(store.deletePausedTask("a1"))
        assertNull(store.getPausedTask("a1"))

        val deletedPausedA = store.deletePausedTasksForGroup("groupA")
        assertEquals(listOf(taskA2), deletedPausedA)
        assertEquals(listOf(taskB), store.getAllPausedTasks())
        assertTrue(store.contains(NativeStoreNamespaces.PAUSED_TASKS, "corrupt"))
    }
}
