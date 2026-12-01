package com.bbflight.background_downloader

import android.app.Notification
import android.content.Context
import androidx.core.app.NotificationCompat.Builder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.ArrayDeque
import java.util.Collections

class UIDTNotificationFinishTest {

    private class FakeUIDTNotificationTarget(
        override var notificationId: Int,
        override var runInForeground: Boolean = true,
        private val setFinalNotificationResult: Boolean = true
    ) : UIDTNotificationTarget {
        override val appContext: Context
            get() = error("appContext not used in unit test")
        override lateinit var task: Task
        override var notificationConfig: NotificationConfig? = null
        override var notificationProgress: Double = 2.0
        override var networkSpeed: Double = -1.0
        override var taskCanResume: Boolean = false
        override var notificationConfigJsonString: String? = null
        override val isTaskStopped: Boolean = false
        override val runId: String? = null
        override val isActive: Boolean
            get() = !isFinishing

        override var isFinishing: Boolean = false
        override var pendingTerminalNotification: PendingTerminalNotification? = null

        val markedForRemovalIds = mutableListOf<Int>()
        val finalNotifications = mutableListOf<Triple<Int, Notification, Int>>()

        override suspend fun setForegroundNotification(
            notificationId: Int,
            notification: Notification,
            notificationType: Int
        ) {}

        override fun getInputLong(key: String, defaultValue: Long): Long = defaultValue
        override fun getInputString(key: String): String? = null
        override suspend fun updateNotification(
            task: Task,
            status: TaskStatus,
            progress: Double,
            timeRemaining: Long
        ) {}

        override fun updateEstimatedNetworkBytes(downloadBytes: Long, uploadBytes: Long) {}

        override fun markNotificationForRemovalOnJobEnd(notificationId: Int): Boolean {
            markedForRemovalIds.add(notificationId)
            return true
        }

        override fun setFinalNotification(
            notificationId: Int,
            notification: Notification,
            jobEndNotificationPolicy: Int
        ): Boolean {
            finalNotifications.add(Triple(notificationId, notification, jobEndNotificationPolicy))
            return setFinalNotificationResult
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun <T> stubInstance(clazz: Class<T>): T {
        val field = Class.forName("sun.misc.Unsafe").getDeclaredField("theUnsafe")
        field.isAccessible = true
        val unsafe = field.get(null)
        val allocate = unsafe.javaClass.getMethod("allocateInstance", Class::class.java)
        return allocate.invoke(unsafe, clazz) as T
    }

    private fun stubBuilder(): Builder = stubInstance(Builder::class.java)

    private fun stubNotification(): Notification = stubInstance(Notification::class.java)

    @Test
    fun removalMarkedSetsRemovePolicyAndCleansStaleRunningEntries() {
        val notificationId = 101
        val target = FakeUIDTNotificationTarget(notificationId = notificationId)
        val otherWorker = FakeUIDTNotificationTarget(notificationId = 202)
        val queue = ArrayDeque<NotificationData>().apply {
            add(NotificationData(target, NotificationType.running, stubBuilder()))
            add(NotificationData(otherWorker, NotificationType.running, stubBuilder()))
        }
        val removedIds = Collections.synchronizedSet(HashSet<Int>())

        val shouldSignal = NotificationService.enqueueNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            taskWorker = target,
            notificationType = null,
            builder = null,
            sdkInt = 34
        )

        assertTrue(shouldSignal)
        assertTrue(removedIds.contains(notificationId))
        assertNull(target.pendingTerminalNotification)

        val result = NotificationService.finalizeUIDTJobNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            target = target,
            buildNotification = { stubNotification() },
            detachPolicy = 0
        )

        assertTrue(target.isFinishing)
        assertEquals(listOf(notificationId), target.markedForRemovalIds)
        assertTrue(target.finalNotifications.isEmpty())
        assertTrue(removedIds.contains(notificationId)) // preserved for post-jobFinished fallback
        assertFalse(result.enqueueFallback)
        assertTrue(result.shouldRemoveTapStore)
        // Stale running entry for notificationId was dropped; otherWorker's entry remains
        assertEquals(1, queue.count { it.notificationType == NotificationType.running })
        assertSame(otherWorker, queue.first { it.notificationType == NotificationType.running }.taskWorker)
    }

    @Test
    fun terminalNotificationOnApi34IsDeliveredSynchronouslyBeforeJobFinished() {
        val notificationId = 303
        val target = FakeUIDTNotificationTarget(notificationId = notificationId)
        val otherWorker = FakeUIDTNotificationTarget(notificationId = 404)
        val queue = ArrayDeque<NotificationData>().apply {
            add(NotificationData(target, NotificationType.running, stubBuilder()))
            add(NotificationData(otherWorker, NotificationType.running, stubBuilder()))
        }
        val removedIds = Collections.synchronizedSet(HashSet<Int>())
        val completeBuilder = stubBuilder()
        val builtNotification = stubNotification()

        val shouldSignal = NotificationService.enqueueNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            taskWorker = target,
            notificationType = NotificationType.complete,
            builder = completeBuilder,
            sdkInt = 34
        )

        assertFalse(shouldSignal)
        assertNotNull(target.pendingTerminalNotification)
        assertEquals(NotificationType.complete, target.pendingTerminalNotification?.notificationType)
        assertSame(completeBuilder, target.pendingTerminalNotification?.builder)
        // Earlier entry for target was cleared from queue; otherWorker remains
        assertEquals(1, queue.size)
        assertSame(otherWorker, queue.first().taskWorker)

        val result = NotificationService.finalizeUIDTJobNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            target = target,
            buildNotification = {
                assertSame(completeBuilder, it)
                builtNotification
            },
            detachPolicy = 0
        )

        assertTrue(target.isFinishing)
        assertNull(target.pendingTerminalNotification)
        assertTrue(target.markedForRemovalIds.isEmpty())
        assertEquals(1, target.finalNotifications.size)
        assertEquals(notificationId, target.finalNotifications[0].first)
        assertSame(builtNotification, target.finalNotifications[0].second)
        assertEquals(0, target.finalNotifications[0].third)
        assertFalse(result.enqueueFallback)
        assertFalse(result.shouldRemoveTapStore)
        assertEquals(1, queue.size)
    }

    @Test
    fun terminalNotificationFallsBackToQueueWhenSetFinalNotificationFails() {
        val notificationId = 505
        val target = FakeUIDTNotificationTarget(
            notificationId = notificationId,
            setFinalNotificationResult = false
        )
        val queue = ArrayDeque<NotificationData>()
        val removedIds = Collections.synchronizedSet(HashSet<Int>())
        val errorBuilder = stubBuilder()

        val shouldSignal = NotificationService.enqueueNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            taskWorker = target,
            notificationType = NotificationType.error,
            builder = errorBuilder,
            sdkInt = 34
        )
        assertFalse(shouldSignal)
        assertTrue(queue.isEmpty())

        val result = NotificationService.finalizeUIDTJobNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            target = target,
            buildNotification = { stubNotification() },
            detachPolicy = 0
        )

        assertTrue(result.enqueueFallback)
        assertFalse(result.shouldRemoveTapStore)
        assertEquals(1, queue.size)
        val fallbackItem = queue.first()
        assertSame(target, fallbackItem.taskWorker)
        assertEquals(NotificationType.error, fallbackItem.notificationType)
        assertSame(errorBuilder, fallbackItem.builder)
    }

    @Test
    fun groupIntermediateTaskPreservesRunningUpdateAndDoesNotMarkRemoval() {
        val groupNotificationId = -936032479
        val finishedWorker = FakeUIDTNotificationTarget(notificationId = groupNotificationId)
        val activeSibling = FakeUIDTNotificationTarget(notificationId = groupNotificationId)
        val queue = ArrayDeque<NotificationData>()
        val removedIds = Collections.synchronizedSet(HashSet<Int>())

        val shouldSignal = NotificationService.enqueueNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            taskWorker = finishedWorker,
            notificationType = NotificationType.running,
            builder = stubBuilder(),
            sdkInt = 34
        )

        assertTrue(shouldSignal)
        assertNull(finishedWorker.pendingTerminalNotification)
        assertFalse(removedIds.contains(groupNotificationId))
        assertEquals(1, queue.size)

        val result = NotificationService.finalizeUIDTJobNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            target = finishedWorker,
            buildNotification = { stubNotification() },
            detachPolicy = 0
        )

        assertTrue(finishedWorker.isFinishing)
        assertTrue(finishedWorker.markedForRemovalIds.isEmpty())
        assertTrue(finishedWorker.finalNotifications.isEmpty())
        assertFalse(result.enqueueFallback)
        assertFalse(result.shouldRemoveTapStore)
        assertEquals(1, queue.size)
        assertSame(finishedWorker, queue.first().taskWorker)
        assertFalse(activeSibling.isFinishing)
    }

    @Test
    fun groupLastTaskWithNoCompleteClearsStaleSiblingRunningEntriesAndMarksRemoval() {
        val groupNotificationId = -936032479
        val siblingWorker = FakeUIDTNotificationTarget(notificationId = groupNotificationId)
        val lastWorker = FakeUIDTNotificationTarget(notificationId = groupNotificationId)
        val queue = ArrayDeque<NotificationData>().apply {
            add(NotificationData(siblingWorker, NotificationType.running, stubBuilder()))
            add(NotificationData(lastWorker, NotificationType.running, stubBuilder()))
        }
        val removedIds = Collections.synchronizedSet(HashSet<Int>())

        val shouldSignal = NotificationService.enqueueNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            taskWorker = lastWorker,
            notificationType = null,
            builder = null,
            sdkInt = 34
        )
        assertTrue(shouldSignal)

        val result = NotificationService.finalizeUIDTJobNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            target = lastWorker,
            buildNotification = { stubNotification() },
            detachPolicy = 0
        )

        assertEquals(listOf(groupNotificationId), lastWorker.markedForRemovalIds)
        assertTrue(result.shouldRemoveTapStore)
        assertFalse(result.enqueueFallback)
        assertTrue(queue.none { it.notificationType == NotificationType.running })
    }

    @Test
    fun preApi34DoesNotInterceptTerminalNotifications() {
        val target = FakeUIDTNotificationTarget(notificationId = 707)
        val queue = ArrayDeque<NotificationData>()
        val removedIds = Collections.synchronizedSet(HashSet<Int>())
        val completeBuilder = stubBuilder()

        val shouldSignal = NotificationService.enqueueNotificationLocked(
            pendingQueue = queue,
            removedIds = removedIds,
            taskWorker = target,
            notificationType = NotificationType.complete,
            builder = completeBuilder,
            sdkInt = 33
        )

        assertTrue(shouldSignal)
        assertNull(target.pendingTerminalNotification)
        assertEquals(1, queue.size)
        assertEquals(NotificationType.complete, queue.first().notificationType)
        assertSame(completeBuilder, queue.first().builder)
    }
}
