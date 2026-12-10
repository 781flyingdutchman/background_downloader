package com.bbflight.background_downloader

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GroupNotificationTest {

    private fun createTask(taskId: String): Task {
        return Task(
            taskId = taskId,
            url = "https://example.com/file",
            filename = "file_$taskId.txt",
            headers = mapOf(),
            baseDirectory = BaseDirectory.applicationDocuments,
            group = "testGroup",
            updates = Updates.statusAndProgress,
            taskType = "DownloadTask",
            displayName = "File $taskId"
        )
    }

    private fun createNotificationConfig(
        groupNotificationId: String = "testGroup",
        running: TaskNotification? = null,
        complete: TaskNotification? = null,
        error: TaskNotification? = null,
        paused: TaskNotification? = null,
        canceled: TaskNotification? = null,
        progressBar: Boolean = true,
        tapOpensFile: Boolean = false
    ): NotificationConfig {
        return NotificationConfig(
            running = running,
            complete = complete,
            error = error,
            paused = paused,
            canceled = canceled,
            progressBar = progressBar,
            tapOpensFile = tapOpensFile,
            groupNotificationId = groupNotificationId
        )
    }

    @Test
    fun groupNotificationInitialState() {
        val config = createNotificationConfig()
        val group = GroupNotification("testGroup", config)

        assertEquals("testGroup", group.name)
        assertEquals("groupNotificationtestGroup".hashCode(), group.notificationId)
        assertEquals(0, group.numTotal)
        assertEquals(0, group.numFinished)
        assertEquals(0, group.numFailed)
        assertEquals(2.0, group.progress, 0.001)
        assertTrue(group.isFinished)
        assertFalse(group.hasError)
        assertTrue(group.runningTasks.isEmpty())
    }

    @Test
    fun groupNotificationTransitions() {
        val config = createNotificationConfig()
        val group = GroupNotification("testGroup", config)
        val t1 = createTask("1")
        val t2 = createTask("2")

        // Enqueue t1 and t2 as running
        assertTrue(group.update(t1, NotificationType.running))
        assertEquals(1, group.numTotal)
        assertEquals(0, group.numFinished)
        assertFalse(group.isFinished)
        assertEquals(0.0, group.progress, 0.001)

        // Duplicate update returns false
        assertFalse(group.update(t1, NotificationType.running))

        assertTrue(group.update(t2, NotificationType.running))
        assertEquals(2, group.numTotal)
        assertEquals(0, group.numFinished)
        assertFalse(group.isFinished)

        // Finish t1 as complete
        assertTrue(group.update(t1, NotificationType.complete))
        assertEquals(2, group.numTotal)
        assertEquals(1, group.numFinished)
        assertEquals(0.5, group.progress, 0.001)
        assertFalse(group.isFinished)
        assertFalse(group.hasError)

        // Finish t2 as canceled (as in issue #756)
        assertTrue(group.update(t2, NotificationType.canceled))
        assertEquals(2, group.numTotal)
        assertEquals(2, group.numFinished)
        assertEquals(1.0, group.progress, 0.001)
        assertTrue(group.isFinished)
        assertFalse(group.hasError)
        assertTrue(group.runningTasks.isEmpty())
    }

    @Test
    fun groupNotificationWithError() {
        val config = createNotificationConfig()
        val group = GroupNotification("testGroup", config)
        val t1 = createTask("1")
        val t2 = createTask("2")

        group.update(t1, NotificationType.running)
        group.update(t2, NotificationType.running)

        // t1 finishes with error
        group.update(t1, NotificationType.error)
        assertEquals(1, group.numFailed)
        assertTrue(group.hasError)
        assertFalse(group.isFinished)

        // t2 canceled
        group.update(t2, NotificationType.canceled)
        assertEquals(2, group.numFinished)
        assertEquals(1, group.numFailed)
        assertTrue(group.isFinished)
        assertTrue(group.hasError)
    }

    @Test
    fun groupNotificationRetryAndReEnqueueReplacesEntry() {
        val config = createNotificationConfig()
        val group = GroupNotification("testGroup", config)
        val t1 = createTask("1").copyWith(retries = 2, retriesRemaining = 2)

        assertTrue(group.update(t1, NotificationType.running))
        assertEquals(1, group.numTotal)
        assertEquals(0, group.numFinished)

        // Automatic retry decrements retriesRemaining -> same taskId, stays running
        assertFalse(group.update(t1.copyWith(retriesRemaining = 1), NotificationType.running))
        assertEquals(1, group.numTotal)
        assertEquals(0, group.numFinished)

        // Modified filename (e.g. server-suggested) completes -> replaces entry
        assertTrue(group.update(t1.copyWith(filename = "resolved.txt"), NotificationType.complete))
        assertEquals(1, group.numTotal)
        assertEquals(1, group.numFinished)
        assertTrue(group.isFinished)
        assertFalse(group.hasError)

        // Re-enqueue a failed task with a fresh URL -> clears error and completes cleanly
        val t2 = createTask("2")
        assertTrue(group.update(t2, NotificationType.running))
        assertTrue(group.update(t2, NotificationType.error))
        assertTrue(group.hasError)
        assertEquals(1, group.numFailed)

        assertTrue(group.update(t2.copyWith(url = "https://example.com/fresh"), NotificationType.running))
        assertEquals(2, group.numTotal)
        assertEquals(1, group.numFinished)
        assertEquals(0, group.numFailed)
        assertFalse(group.hasError)
        assertFalse(group.isFinished)

        assertTrue(group.update(t2.copyWith(url = "https://example.com/fresh"), NotificationType.complete))
        assertEquals(2, group.numTotal)
        assertEquals(2, group.numFinished)
        assertEquals(0, group.numFailed)
        assertTrue(group.isFinished)
        assertFalse(group.hasError)
    }

    @Test
    fun groupNotificationProgressCountsRunningTasks() {
        val group = GroupNotification(
            "testGroup",
            createNotificationConfig(running = TaskNotification("Uploading", "{numFinished} of {numTotal}"))
        )
        val t1 = createTask("1")
        val t2 = createTask("2")
        val t3 = createTask("3")
        group.update(t1, NotificationType.running)
        group.update(t2, NotificationType.running)
        group.update(t3, NotificationType.running)

        group.updateProgress(t1, 0.5, now = 0)
        group.updateProgress(t2, 0.25, now = 0)
        assertEquals(0.75 / 3, group.progress, 0.001)

        // A finished task counts whole, whatever progress it last reported
        group.update(t1, NotificationType.complete)
        assertEquals(1.25 / 3, group.progress, 0.001)

        // Progress is clamped, and ignored for a task that is not running
        group.updateProgress(t2, 1.5, now = 0)
        assertFalse(group.updateProgress(t1, 0.1, now = 5000))
        assertEquals(2.0 / 3, group.progress, 0.001)

        // A task that runs again starts from zero
        group.update(t1, NotificationType.error)
        group.update(t1, NotificationType.running)
        assertEquals(1.0 / 3, group.progress, 0.001)
    }

    @Test
    fun groupNotificationProgressUpdatesAreThrottled() {
        val group = GroupNotification(
            "testGroup",
            createNotificationConfig(running = TaskNotification("Uploading", "{numFinished} of {numTotal}"))
        )
        val t1 = createTask("1")
        group.update(t1, NotificationType.running)
        group.progressShown(group.progress, now = 10_000)

        // Not within the interval since the progress was last shown
        assertFalse(group.updateProgress(t1, 0.5, now = 10_500))
        // After the interval, with a new whole percentage
        assertTrue(group.updateProgress(t1, 0.5, now = 11_000))
        group.progressShown(group.progress, now = 11_000)
        // Not without a new whole percentage
        assertFalse(group.updateProgress(t1, 0.502, now = 20_000))
        assertTrue(group.updateProgress(t1, 0.51, now = 20_000))
    }

    @Test
    fun groupNotificationProgressIgnoredWhenNotShown() {
        val group = GroupNotification(
            "testGroup",
            createNotificationConfig(
                running = TaskNotification("Uploading", "{numFinished} of {numTotal}"),
                progressBar = false
            )
        )
        val t1 = createTask("1")
        group.update(t1, NotificationType.running)

        assertFalse(group.updateProgress(t1, 0.5, now = 5000))
        assertEquals(0.0, group.progress, 0.001)

        val noRunningNotification = GroupNotification(
            "testGroup",
            createNotificationConfig(running = null, progressBar = true)
        )
        noRunningNotification.update(t1, NotificationType.running)
        assertFalse(noRunningNotification.updateProgress(t1, 0.5, now = 5000))
        assertEquals(0.0, noRunningNotification.progress, 0.001)

        val withToken = GroupNotification(
            "testGroup",
            createNotificationConfig(running = TaskNotification("Uploading {progress}", ""), progressBar = false)
        )
        withToken.update(t1, NotificationType.running)
        assertTrue(withToken.updateProgress(t1, 0.5, now = 5000))
    }

    @Test
    fun groupNotificationDirectFailureStateChangeDetected() {
        val config = createNotificationConfig()
        val group = GroupNotification("testGroup", config)
        val t1 = createTask("1")

        assertTrue(group.update(t1, NotificationType.running))
        assertTrue(group.update(t1, NotificationType.error))
        assertEquals(1, group.numFailed)
        assertTrue(group.hasError)

        // Direct transition from error -> complete changes numFailed even though numTotal/numFinished are unchanged
        assertTrue(group.update(t1, NotificationType.complete))
        assertEquals(1, group.numTotal)
        assertEquals(1, group.numFinished)
        assertEquals(0, group.numFailed)
        assertFalse(group.hasError)
    }
}
