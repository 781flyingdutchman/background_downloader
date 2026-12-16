package com.bbflight.background_downloader

import android.content.ContextWrapper
import android.content.SharedPreferences
import kotlinx.serialization.encodeToString
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeStoreTest {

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
    fun taskStoreWorksWithNotificationTapStoreEngine() {
        val store = InMemoryTaskStore()
        val engine = NotificationTapStoreEngine(store) { 1000L }

        val token = engine.register(
            notificationId = -99,
            taskJson = bdJson.encodeToString(makeTask("tap-1")),
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        assertEquals(1, store.countNotificationTaps())
        val resolved = engine.resolve(-99, token)
        assertNotNull(resolved)
        assertEquals(-99, resolved?.notificationId)

        engine.remove(-99)
        assertEquals(0, store.countNotificationTaps())
    }

    @Test
    fun cleanupLegacyV1StorageFailsLegacyPrefsTasksPreservesOnFailureAndIsIdempotent() {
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

        val backingStore = InMemoryTaskStore()
        val failingStore = object : TaskStore by backingStore {
            override fun <T> inTransaction(block: () -> T): T {
                throw IllegalStateException("Simulated commit failure")
            }
        }
        runCatching {
            NativeStore.cleanupLegacyV1StorageIfNeeded(
                context = ContextWrapper(null),
                nativeStore = null,
                taskStore = failingStore,
                nowMs = 1000L,
                defaultPrefs = defaultPrefs,
                tapPrefs = tapPrefs
            )
        }
        assertTrue(defaultPrefs.contains(BDPlugin.keyTasksMap))
        assertTrue(tapPrefs.contains("tap_10"))

        val store = InMemoryTaskStore()
        val migrated = NativeStore.cleanupLegacyV1StorageIfNeeded(
            context = ContextWrapper(null),
            nativeStore = null,
            taskStore = store,
            nowMs = 2000L,
            defaultPrefs = defaultPrefs,
            tapPrefs = tapPrefs
        )
        assertTrue(migrated)
        assertEquals("1", store.getSetting(TaskStoreConstants.SETTING_MIGRATED_V1_TO_V2))

        val events = store.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_STATUS)
        assertEquals(setOf("t1"), events.keys)
        val decoded = bdJson.decodeFromString<TaskStatusUpdate>(events.getValue("t1"))
        assertEquals("t1", decoded.task.taskId)
        assertEquals(TaskStatus.failed, decoded.taskStatus)
        assertEquals(NativeStore.UPGRADE_FAILURE_DESCRIPTION, decoded.exception?.description)

        assertFalse(defaultPrefs.contains(BDPlugin.keyTasksMap))
        assertFalse(defaultPrefs.contains(BDPlugin.keyStatusUpdateMap))
        assertFalse(defaultPrefs.contains(BDPlugin.keyProgressUpdateMap))
        assertFalse(defaultPrefs.contains(BDPlugin.keyResumeDataMap))
        assertEquals(0, tapPrefs.data.size)
        assertEquals(2, defaultPrefs.getInt(BDPlugin.keyRequireWiFi, 0))

        // Idempotent second run does not re-emit events even if legacy prefs reappear
        defaultPrefs.data[BDPlugin.keyTasksMap] = """{"t3":$t1Json}"""
        val secondRun = NativeStore.cleanupLegacyV1StorageIfNeeded(
            context = ContextWrapper(null),
            nativeStore = null,
            taskStore = store,
            nowMs = 3000L,
            defaultPrefs = defaultPrefs,
            tapPrefs = tapPrefs
        )
        assertFalse(secondRun)
        assertTrue(store.popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_STATUS).isEmpty())
    }

    @Test
    fun isPathContainedInRootsRejectsTraversalAndProtectedDirs() {
        val tempRoot = kotlin.io.path.createTempDirectory("bd_temp_test").toFile()
        try {
            val cacheDir = File(tempRoot, "cache").apply { mkdirs() }
            val filesDir = File(tempRoot, "files").apply { mkdirs() }
            val allowedFile = File(cacheDir, "com.bbflight.background_downloader123")
            val protectedDb = File(filesDir, "databases/store.db")
            val protectedLocalStore = File(filesDir, "backgroundDownloaderTaskRecords/abc")
            val outsideFile = File(tempRoot, "outside.txt")
            val traversal = File(cacheDir, "../outside.txt")

            val roots = listOf(cacheDir, filesDir)
            assertTrue(isPathContainedInRoots(allowedFile.path, roots))
            assertFalse(isPathContainedInRoots(cacheDir.path, roots))
            assertFalse(isPathContainedInRoots(protectedDb.path, roots))
            assertFalse(isPathContainedInRoots(protectedLocalStore.path, roots))
            assertFalse(isPathContainedInRoots(outsideFile.path, roots))
            assertFalse(isPathContainedInRoots(traversal.path, roots))
            assertFalse(isPathContainedInRoots("", roots))
            assertFalse(isPathContainedInRoots("${allowedFile.path}\u0000.png", roots))
        } finally {
            tempRoot.deleteRecursively()
        }
    }

    @Test
    fun parseTaskRecordDeleteArgsRejectsMalformedInputs() {
        assertEquals(ParsedTaskRecordDelete(null, null, null), parseTaskRecordDeleteArgs(listOf(null, null, null)))
        assertEquals(ParsedTaskRecordDelete("id1", null, null), parseTaskRecordDeleteArgs(listOf("id1", null, null)))
        assertEquals(ParsedTaskRecordDelete(null, "g1", null), parseTaskRecordDeleteArgs(listOf(null, "g1", null)))
        assertEquals(
            ParsedTaskRecordDelete(null, null, listOf("a", "b")),
            parseTaskRecordDeleteArgs(listOf(null, null, listOf("a", "b")))
        )

        assertNull(parseTaskRecordDeleteArgs(null))
        assertNull(parseTaskRecordDeleteArgs("not-a-list"))
        assertNull(parseTaskRecordDeleteArgs(listOf(null, null)))
        assertNull(parseTaskRecordDeleteArgs(listOf(123, null, null)))
        assertNull(parseTaskRecordDeleteArgs(listOf(null, 456, null)))
        assertNull(parseTaskRecordDeleteArgs(listOf(null, null, "not-a-list")))
        assertNull(parseTaskRecordDeleteArgs(listOf(null, null, listOf("ok", 2))))
    }
}
