package com.bbflight.background_downloader

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationTapStoreTest {

    private class FakeTapBackingStore : TapBackingStore {
        val data = LinkedHashMap<String, String>()
        var putCount = 0

        override fun get(key: String): String? = data[key]

        override fun put(key: String, value: String) {
            data[key] = value
            putCount++
        }

        override fun remove(key: String) {
            data.remove(key)
        }

        override fun getAllKeys(): Set<String> = data.keys.toSet()

        override fun size(): Int = data.size
    }

    @Test
    fun registerAndResolveReturnsStoredTap() {
        val backingStore = FakeTapBackingStore()
        var now = 1_000L
        val engine = NotificationTapStoreEngine(backingStore) { now }

        val negativeId = -4242
        val taskJson = """{"taskId":"t1"}"""
        val configJson = """{"tapOpensFile":true}"""
        val token = engine.register(
            notificationId = negativeId,
            taskJson = taskJson,
            notificationConfigJson = configJson,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )

        assertTrue(token.length == 64)

        val resolved = engine.resolve(negativeId, token)
        assertNotNull(resolved)
        assertEquals(negativeId, resolved?.notificationId)
        assertEquals(taskJson, resolved?.taskJson)
        assertEquals(configJson, resolved?.notificationConfigJson)
        assertEquals(NotificationType.running.ordinal, resolved?.notificationTypeOrdinal)

        // Group notification entries use an empty task payload
        val groupId = 99
        val groupToken = engine.register(
            notificationId = groupId,
            taskJson = "",
            notificationConfigJson = configJson,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        val resolvedGroup = engine.resolve(groupId, groupToken)
        assertNotNull(resolvedGroup)
        assertEquals("", resolvedGroup?.taskJson)
        assertEquals(groupId, resolvedGroup?.notificationId)
    }

    @Test
    fun registerReusesTokenForIdenticalPayload() {
        val backingStore = FakeTapBackingStore()
        val engine = NotificationTapStoreEngine(backingStore) { 5_000L }

        val firstToken = engine.register(
            notificationId = 10,
            taskJson = """{"taskId":"t10"}""",
            notificationConfigJson = """{"progressBar":true}""",
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        val secondToken = engine.register(
            notificationId = 10,
            taskJson = """{"taskId":"t10"}""",
            notificationConfigJson = """{"progressBar":true}""",
            notificationTypeOrdinal = NotificationType.running.ordinal
        )

        assertEquals(firstToken, secondToken)
        assertEquals(1, backingStore.putCount)
    }

    @Test
    fun registerRotatesTokenOnStateChange() {
        val backingStore = FakeTapBackingStore()
        val engine = NotificationTapStoreEngine(backingStore) { 5_000L }

        val runningToken = engine.register(
            notificationId = 11,
            taskJson = """{"taskId":"t11"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        val completeToken = engine.register(
            notificationId = 11,
            taskJson = """{"taskId":"t11"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.complete.ordinal
        )

        assertNotEquals(runningToken, completeToken)
        assertNull(engine.resolve(11, runningToken))
        assertNotNull(engine.resolve(11, completeToken))
    }

    @Test
    fun resolveRejectsMissingOrMismatchedToken() {
        val backingStore = FakeTapBackingStore()
        val engine = NotificationTapStoreEngine(backingStore) { 5_000L }

        val token = engine.register(
            notificationId = 12,
            taskJson = """{"taskId":"t12"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.complete.ordinal
        )

        assertNull(engine.resolve(12, null))
        assertNull(engine.resolve(12, ""))
        assertNull(engine.resolve(12, "wrong-token"))
        assertNull(engine.resolve(999, token))

        // Valid entry remains available after failed lookups
        val resolved = engine.resolve(12, token)
        assertNotNull(resolved)
        assertEquals("""{"taskId":"t12"}""", resolved?.taskJson)
    }

    @Test
    fun resolveConsumesTerminalTapEntries() {
        val backingStore = FakeTapBackingStore()
        val engine = NotificationTapStoreEngine(backingStore) { 5_000L }

        val completeToken = engine.register(
            notificationId = 20,
            taskJson = """{"taskId":"t20"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.complete.ordinal
        )
        assertNotNull(engine.resolve(20, completeToken))
        assertNull(engine.resolve(20, completeToken))

        val errorToken = engine.register(
            notificationId = 21,
            taskJson = """{"taskId":"t21"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.error.ordinal
        )
        assertNotNull(engine.resolve(21, errorToken))
        assertNull(engine.resolve(21, errorToken))
    }

    @Test
    fun resolveRetainsNonTerminalTapEntries() {
        val backingStore = FakeTapBackingStore()
        val engine = NotificationTapStoreEngine(backingStore) { 5_000L }

        val runningToken = engine.register(
            notificationId = 30,
            taskJson = """{"taskId":"t30"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        assertNotNull(engine.resolve(30, runningToken))
        assertNotNull(engine.resolve(30, runningToken))

        val pausedToken = engine.register(
            notificationId = 31,
            taskJson = """{"taskId":"t31"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.paused.ordinal
        )
        assertNotNull(engine.resolve(31, pausedToken))
        assertNotNull(engine.resolve(31, pausedToken))
    }

    @Test
    fun removeDeletesStoredEntry() {
        val backingStore = FakeTapBackingStore()
        val engine = NotificationTapStoreEngine(backingStore) { 5_000L }

        val token = engine.register(
            notificationId = 40,
            taskJson = """{"taskId":"t40"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.running.ordinal
        )
        engine.remove(40)

        assertNull(engine.resolve(40, token))
        assertEquals(0, backingStore.size())
    }

    @Test
    fun pruneRemovesExpiredInactiveEntriesOnly() {
        val backingStore = FakeTapBackingStore()
        var now = 10_000L
        val engine = NotificationTapStoreEngine(backingStore) { now }

        val activeToken = engine.register(
            notificationId = 1,
            taskJson = """{"taskId":"active"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.complete.ordinal
        )
        val expiredToken = engine.register(
            notificationId = 2,
            taskJson = """{"taskId":"expired"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.complete.ordinal
        )

        now += NotificationTapStoreEngine.PRUNE_GRACE_MILLIS + 1L
        val recentToken = engine.register(
            notificationId = 3,
            taskJson = """{"taskId":"recent"}""",
            notificationConfigJson = null,
            notificationTypeOrdinal = NotificationType.complete.ordinal
        )

        // Add malformed entries directly to backing store
        backingStore.put("tap_not_an_int", "{}")
        backingStore.put("tap_4", "invalid-json")

        // Use a fresh engine instance to verify backing-store pruning from disk
        val freshEngine = NotificationTapStoreEngine(backingStore) { now }
        freshEngine.prune(activeNotificationIds = setOf(1))

        assertNotNull(freshEngine.resolve(1, activeToken))
        assertNull(freshEngine.resolve(2, expiredToken))
        assertNotNull(freshEngine.resolve(3, recentToken))
        assertNull(backingStore.get("tap_not_an_int"))
        assertNull(backingStore.get("tap_4"))
    }
}
