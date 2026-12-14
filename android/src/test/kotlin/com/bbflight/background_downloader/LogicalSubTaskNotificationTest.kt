package com.bbflight.background_downloader

import android.content.ContextWrapper
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LogicalSubTaskNotificationTest {

    private fun makeParentTask(priority: Int = 0): Task = Task(
        taskId = "logical-parent-1",
        url = "https://example.com/upload",
        filename = "video.mp4",
        headers = emptyMap(),
        baseDirectory = BaseDirectory.applicationDocuments,
        group = "default",
        updates = Updates.statusAndProgress,
        priority = priority,
        taskType = "LogicalTask",
        protocol = "tus"
    )

    private fun makeSubTask(
        id: String,
        taskType: String,
        parentId: String = "logical-parent-1",
        priority: Int = 0
    ): Task = Task(
        taskId = id,
        url = "https://example.com/chunk",
        filename = id,
        headers = emptyMap(),
        baseDirectory = BaseDirectory.temporary,
        group = "default",
        updates = Updates.statusAndProgress,
        priority = priority,
        options = TaskOptions(
            subTaskOptions = SubTaskOptions(parentTaskId = parentId, progressWeight = 0.5)
        ),
        taskType = taskType
    )

    private fun makeNotificationConfigJson(
        hasRunning: Boolean = true,
        groupNotificationId: String = ""
    ): String = bdJson.encodeToString(
        NotificationConfig(
            running = if (hasRunning) TaskNotification("Uploading {filename}", "{progress}") else null,
            complete = TaskNotification("Done", "Complete"),
            error = null,
            paused = null,
            canceled = null,
            progressBar = true,
            tapOpensFile = false,
            groupNotificationId = groupNotificationId
        )
    )

    @Test
    fun resolveSubTaskNotificationConfigJsonForwardsOnlyTransferSubTasksWithRunningNotification() {
        val parent = makeParentTask(priority = 0)
        val runningConfigJson = makeNotificationConfigJson(hasRunning = true, groupNotificationId = "uploads")
        val recordWithRunning = LogicalTaskRecord(
            task = parent,
            workingDirectoryRelativePath = "logical_tasks/logical-parent-1/work",
            notificationConfigJsonString = runningConfigJson
        )

        val uploadSubTask = makeSubTask(id = "sub-upload-1", taskType = "UploadTask", priority = 0)
        val downloadSubTask = makeSubTask(id = "sub-download-1", taskType = "DownloadTask", priority = 0)
        val dataSubTask = makeSubTask(id = "sub-data-1", taskType = "DataTask", priority = 0)

        assertEquals(
            runningConfigJson,
            LogicalTaskManager.resolveSubTaskNotificationConfigJson(recordWithRunning, uploadSubTask)
        )
        assertEquals(
            runningConfigJson,
            LogicalTaskManager.resolveSubTaskNotificationConfigJson(recordWithRunning, downloadSubTask)
        )
        assertNull(
            LogicalTaskManager.resolveSubTaskNotificationConfigJson(recordWithRunning, dataSubTask)
        )

        val withoutRunningJson = makeNotificationConfigJson(hasRunning = false)
        val recordWithoutRunning = LogicalTaskRecord(
            task = parent,
            workingDirectoryRelativePath = "logical_tasks/logical-parent-1/work",
            notificationConfigJsonString = withoutRunningJson
        )
        assertNull(
            LogicalTaskManager.resolveSubTaskNotificationConfigJson(recordWithoutRunning, uploadSubTask)
        )
    }

    @Test
    fun priorityZeroSubTaskWithInheritedRunningConfigQualifiesForUidt() {
        val parent = makeParentTask(priority = 0)
        val runningConfigJson = makeNotificationConfigJson(hasRunning = true)
        val record = LogicalTaskRecord(
            task = parent,
            workingDirectoryRelativePath = "logical_tasks/logical-parent-1/work",
            notificationConfigJsonString = runningConfigJson
        )
        val uploadSubTask = makeSubTask(id = "sub-upload-uidt", taskType = "UploadTask", priority = 0)

        val forwardedConfig = LogicalTaskManager.resolveSubTaskNotificationConfigJson(record, uploadSubTask)
        val decoded = forwardedConfig?.let { bdJson.decodeFromString<NotificationConfig>(it) }

        assertTrue(
            TransferDispatcher.shouldUseUidtJobScheduler(
                taskPriority = uploadSubTask.priority,
                hasRunningNotification = decoded?.running != null,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = true
            )
        )
        assertFalse(
            TransferDispatcher.shouldUseUidtJobScheduler(
                taskPriority = uploadSubTask.priority,
                hasRunningNotification = false,
                sdkInt = 34,
                hasRunUserInitiatedJobsPermission = true,
                canRunUserInitiatedJobs = true
            )
        )
    }

    @Test
    fun registerEnqueueIgnoresLogicalSubTasksForGroupNotifications() {
        runBlocking {
            NotificationService.groupNotifications.clear()
            val subTask = makeSubTask(id = "sub-grouped-1", taskType = "UploadTask")
            val groupConfigJson = makeNotificationConfigJson(
                hasRunning = true,
                groupNotificationId = "grp-logical"
            )
            // ContextWrapper(null) is never dereferenced because registerEnqueue returns early for sub-tasks
            val dummyContext = ContextWrapper(null)

            NotificationService.registerEnqueue(
                EnqueueItem(dummyContext, subTask, groupConfigJson),
                success = true
            )
            assertTrue(NotificationService.groupNotifications.isEmpty())
        }
    }
}
