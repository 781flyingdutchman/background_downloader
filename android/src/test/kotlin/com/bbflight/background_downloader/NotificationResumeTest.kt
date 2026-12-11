package com.bbflight.background_downloader

import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationResumeTest {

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

    private fun makeTask(id: String = "task-1", priority: Int = 5): Task = Task(
        taskId = id,
        url = "https://example.com/$id.bin",
        filename = "$id.bin",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = "default",
        updates = Updates.statusAndProgress,
        allowPause = true,
        priority = priority,
        taskType = "DownloadTask"
    )

    private val sampleNotificationConfigJson =
        """{"running":{"title":"Downloading"},"paused":{"title":"Paused"},"progressBar":true,"tapOpensFile":false,"groupNotificationId":""}"""

    @Test
    fun resolveResumeDataPrefersInMemoryThenLocalStoreThenUndeliveredFallback() {
        val task = makeTask("t-resolve")
        val inMemoryResume = ResumeData(task, "/tmp/mem.tmp", 100L, "\"etag-mem\"")
        val localStoreResume = ResumeData(task, "/tmp/local.tmp", 200L, "\"etag-local\"")
        val undeliveredResume = ResumeData(task, "/tmp/undelivered.tmp", 300L, "\"etag-undelivered\"")

        val store = InMemoryKeyValueStore()
        store.putLocalResumeData(localStoreResume)
        store.put(
            NativeStoreNamespaces.RESUME_DATA,
            task.taskId,
            bdJson.encodeToString(undeliveredResume)
        )

        // 1. In-memory present -> prefers in-memory
        val fromMemory = NotificationReceiver.resolveResumeData(
            task.taskId,
            mapOf(task.taskId to inMemoryResume),
            store
        )
        assertEquals(inMemoryResume, fromMemory)

        // 2. In-memory empty (process killed) -> prefers LOCAL_RESUME_DATA without consuming RESUME_DATA
        val fromLocalStore = NotificationReceiver.resolveResumeData(
            task.taskId,
            emptyMap(),
            store
        )
        assertEquals(localStoreResume, fromLocalStore)
        assertTrue(store.contains(NativeStoreNamespaces.RESUME_DATA, task.taskId))

        // 3. LOCAL_RESUME_DATA empty -> falls back to RESUME_DATA (e.g. upgraded from v9.7.1)
        store.deleteLocalResumeData(task.taskId)
        val fromUndelivered = NotificationReceiver.resolveResumeData(
            task.taskId,
            emptyMap(),
            store
        )
        assertEquals(undeliveredResume, fromUndelivered)

        // 4. Corrupt JSON in LOCAL_RESUME_DATA -> skips safely and falls back to RESUME_DATA, then null
        store.put(NativeStoreNamespaces.LOCAL_RESUME_DATA, task.taskId, "{corrupt json")
        val recoveredFromCorruptLocal = NotificationReceiver.resolveResumeData(
            task.taskId,
            emptyMap(),
            store
        )
        assertEquals(undeliveredResume, recoveredFromCorruptLocal)

        store.delete(NativeStoreNamespaces.RESUME_DATA, task.taskId)
        assertNull(
            NotificationReceiver.resolveResumeData(
                task.taskId,
                emptyMap(),
                store
            )
        )
    }

    @Test
    fun planResumeActionResumesFromNativeStoreAfterProcessKill() {
        val task = makeTask("t-kill")
        val persisted = ResumeData(task, "/tmp/killed.tmp", 4096L, "\"etag-k\"")
        val store = InMemoryKeyValueStore()
        store.putLocalResumeData(persisted)

        val plan = NotificationReceiver.planResumeAction(
            taskId = task.taskId,
            parsedTask = task,
            notificationConfigJsonString = sampleNotificationConfigJson,
            isTaskAlreadyActive = false,
            inMemory = emptyMap(),
            store = store
        )

        assertEquals(NotificationReceiver.Companion.ResumeActionKind.resumeWithData, plan.kind)
        assertEquals(task.taskId, plan.task?.taskId)
        assertEquals(persisted, plan.resumeData)
    }

    @Test
    fun planResumeActionIgnoresDuplicateTapWhenTaskAlreadyActive() {
        val task = makeTask("t-dup")
        val store = InMemoryKeyValueStore()
        // Simulate first tap already cleared LOCAL_RESUME_DATA and scheduled the task
        val plan = NotificationReceiver.planResumeAction(
            taskId = task.taskId,
            parsedTask = task,
            notificationConfigJsonString = sampleNotificationConfigJson,
            isTaskAlreadyActive = true,
            inMemory = emptyMap(),
            store = store
        )

        assertEquals(NotificationReceiver.Companion.ResumeActionKind.ignoreAlreadyActive, plan.kind)
        assertNull(plan.resumeData)
    }

    @Test
    fun planResumeActionRestartsTaskWhenResumeDataMissingButTaskPresent() {
        val task = makeTask("t-restart")
        val store = InMemoryKeyValueStore()

        val plan = NotificationReceiver.planResumeAction(
            taskId = task.taskId,
            parsedTask = task,
            notificationConfigJsonString = sampleNotificationConfigJson,
            isTaskAlreadyActive = false,
            inMemory = emptyMap(),
            store = store
        )

        assertEquals(NotificationReceiver.Companion.ResumeActionKind.restartWithoutResumeData, plan.kind)
        assertNotNull(plan.task)
        assertEquals(task.taskId, plan.task?.taskId)
        assertNull(plan.resumeData)
    }

    @Test
    fun planResumeActionCancelsWhenNotificationConfigOrTaskMissing() {
        val task = makeTask("t-cancel")
        val persisted = ResumeData(task, "/tmp/cancel.tmp", 1024L, null)
        val store = InMemoryKeyValueStore()
        store.putLocalResumeData(persisted)

        // Missing notificationConfig even when resumeData exists
        val missingConfigPlan = NotificationReceiver.planResumeAction(
            taskId = task.taskId,
            parsedTask = task,
            notificationConfigJsonString = null,
            isTaskAlreadyActive = false,
            inMemory = emptyMap(),
            store = store
        )
        assertEquals(NotificationReceiver.Companion.ResumeActionKind.cancelMissingTask, missingConfigPlan.kind)
        assertEquals(task.taskId, missingConfigPlan.task?.taskId)

        // Missing both resumeData and parsedTask
        store.deleteLocalResumeData(task.taskId)
        val missingBothPlan = NotificationReceiver.planResumeAction(
            taskId = task.taskId,
            parsedTask = null,
            notificationConfigJsonString = sampleNotificationConfigJson,
            isTaskAlreadyActive = false,
            inMemory = emptyMap(),
            store = store
        )
        assertEquals(NotificationReceiver.Companion.ResumeActionKind.cancelMissingTask, missingBothPlan.kind)
        assertNull(missingBothPlan.task)
    }

    @Test
    fun resolveNotificationButtonTextUsesCachedValueOrFallsBackToResources() {
        val populated = mapOf(
            "Cancel" to "Annuler",
            "Pause" to "Mettre en pause",
            "Resume" to "Reprendre"
        )
        var fallbackCalled = false
        assertEquals(
            "Annuler",
            NotificationService.resolveNotificationButtonText("Cancel", populated) {
                fallbackCalled = true
                "Cancel"
            }
        )
        assertFalse(fallbackCalled)

        // Fresh background process where BDPlugin.notificationButtonText is empty
        val emptyMap = emptyMap<String, String>()
        assertEquals(
            "Cancel",
            NotificationService.resolveNotificationButtonText("Cancel", emptyMap) { "Cancel" }
        )
        assertEquals(
            "Pause",
            NotificationService.resolveNotificationButtonText("Pause", emptyMap) { "Pause" }
        )
        assertEquals(
            "Resume",
            NotificationService.resolveNotificationButtonText("Resume", emptyMap) { "Resume" }
        )

        // Blank cached value also falls back
        assertEquals(
            "Resume",
            NotificationService.resolveNotificationButtonText("Resume", mapOf("Resume" to "")) {
                "Resume"
            }
        )
    }

    @Test
    fun shouldUseUidtJobSchedulerRequiresPriorityZeroRunningNotificationApi34PermissionAndAppOp() {
        assertTrue(
            BDPlugin.shouldUseUidtJobScheduler(
                taskPriority = 0,
                hasRunningNotification = true,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = true
            )
        )
        assertFalse(
            BDPlugin.shouldUseUidtJobScheduler(
                taskPriority = 1,
                hasRunningNotification = true,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = true
            )
        )
        assertFalse(
            BDPlugin.shouldUseUidtJobScheduler(
                taskPriority = 0,
                hasRunningNotification = false,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = true
            )
        )
        assertFalse(
            BDPlugin.shouldUseUidtJobScheduler(
                taskPriority = 0,
                hasRunningNotification = true,
                sdkInt = 33,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = true
            )
        )
        assertFalse(
            BDPlugin.shouldUseUidtJobScheduler(
                taskPriority = 0,
                hasRunningNotification = true,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = false,
                canRunUserInitiatedJobs = true
            )
        )
        assertFalse(
            BDPlugin.shouldUseUidtJobScheduler(
                taskPriority = 0,
                hasRunningNotification = true,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = false
            )
        )
    }
}
