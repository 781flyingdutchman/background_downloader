package com.bbflight.background_downloader

import android.app.NotificationManager
import android.content.Context
import kotlinx.serialization.InternalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * Persisted payload associated with a posted notification tap action
 */
@OptIn(InternalSerializationApi::class)
@Serializable
internal data class StoredNotificationTap(
    val token: String,
    val taskJson: String,
    val notificationConfigJson: String?,
    val notificationTypeOrdinal: Int,
    val notificationId: Int,
    val createdAtMillis: Long
)

/**
 * Stores pending notification tap payloads locally keyed by notification ID and token,
 * backed directly by [TaskStore] `notification_taps`.
 */
internal class NotificationTapStoreEngine(
    private val store: TaskStore,
    private val clock: () -> Long = System::currentTimeMillis
) {
    companion object {
        private const val TOKEN_BYTE_LENGTH = 32
        private const val MAX_ENTRIES_BEFORE_PRUNE = 50
        internal const val PRUNE_GRACE_MILLIS = 60_000L
        private val HEX_CHARS = "0123456789abcdef".toCharArray()
    }

    private val lock = Any()
    private val secureRandom = SecureRandom()
    private val cache = HashMap<Int, StoredNotificationTap>()

    fun register(
        notificationId: Int,
        taskJson: String,
        notificationConfigJson: String?,
        notificationTypeOrdinal: Int,
        activeNotificationIds: (() -> Set<Int>?)? = null
    ): String {
        synchronized(lock) {
            val existing = loadEntryLocked(notificationId)
            if (existing != null &&
                existing.taskJson == taskJson &&
                existing.notificationConfigJson == notificationConfigJson &&
                existing.notificationTypeOrdinal == notificationTypeOrdinal
            ) {
                return existing.token
            }
            val token = generateToken()
            val now = clock()
            val entry = StoredNotificationTap(
                token = token,
                taskJson = taskJson,
                notificationConfigJson = notificationConfigJson,
                notificationTypeOrdinal = notificationTypeOrdinal,
                notificationId = notificationId,
                createdAtMillis = now
            )
            cache[notificationId] = entry
            store.putNotificationTap(
                StoredNotificationTapRow(
                    notificationId = notificationId,
                    token = token,
                    taskJson = taskJson,
                    notificationConfigJson = notificationConfigJson,
                    notificationType = notificationTypeOrdinal,
                    updatedAtMs = now
                )
            )
            if (store.countNotificationTaps() > MAX_ENTRIES_BEFORE_PRUNE && activeNotificationIds != null) {
                pruneLocked(activeNotificationIds())
            }
            return token
        }
    }

    fun resolve(
        notificationId: Int,
        token: String?,
        consumeIfTerminal: Boolean = true
    ): StoredNotificationTap? {
        if (token.isNullOrEmpty()) {
            return null
        }
        synchronized(lock) {
            val entry = loadEntryLocked(notificationId) ?: return null
            val matches = MessageDigest.isEqual(
                entry.token.toByteArray(Charsets.UTF_8),
                token.toByteArray(Charsets.UTF_8)
            )
            if (!matches) {
                return null
            }
            if (consumeIfTerminal && isTerminalType(entry.notificationTypeOrdinal)) {
                removeLocked(notificationId)
            }
            return entry
        }
    }

    fun remove(notificationId: Int) {
        synchronized(lock) {
            removeLocked(notificationId)
        }
    }

    fun prune(activeNotificationIds: Set<Int>?) {
        synchronized(lock) {
            pruneLocked(activeNotificationIds)
        }
    }

    private fun loadEntryLocked(notificationId: Int): StoredNotificationTap? {
        cache[notificationId]?.let { return it }
        val row = store.getNotificationTap(notificationId) ?: return null
        val entry = StoredNotificationTap(
            token = row.token,
            taskJson = row.taskJson,
            notificationConfigJson = row.notificationConfigJson,
            notificationTypeOrdinal = row.notificationType,
            notificationId = row.notificationId,
            createdAtMillis = row.updatedAtMs
        )
        cache[notificationId] = entry
        return entry
    }

    private fun removeLocked(notificationId: Int) {
        cache.remove(notificationId)
        store.deleteNotificationTap(notificationId)
    }

    private fun pruneLocked(activeNotificationIds: Set<Int>?) {
        if (activeNotificationIds == null) {
            return
        }
        val now = clock()
        for (row in store.getAllNotificationTaps()) {
            val id = row.notificationId
            if (id !in activeNotificationIds && (now - row.updatedAtMs) > PRUNE_GRACE_MILLIS) {
                removeLocked(id)
            }
        }
    }

    private fun isTerminalType(notificationTypeOrdinal: Int): Boolean {
        return notificationTypeOrdinal == NotificationType.complete.ordinal ||
            notificationTypeOrdinal == NotificationType.error.ordinal
    }

    private fun generateToken(): String {
        val bytes = ByteArray(TOKEN_BYTE_LENGTH)
        secureRandom.nextBytes(bytes)
        val chars = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            chars[i * 2] = HEX_CHARS[v ushr 4]
            chars[i * 2 + 1] = HEX_CHARS[v and 0x0F]
        }
        return String(chars)
    }
}

internal object NotificationTapStore {
    @Volatile
    private var engine: NotificationTapStoreEngine? = null

    private fun getEngine(context: Context): NotificationTapStoreEngine {
        return engine ?: synchronized(this) {
            engine ?: NotificationTapStoreEngine(
                TaskStoreProvider.getInstance(context)
            ).also { engine = it }
        }
    }

    fun register(
        context: Context,
        notificationId: Int,
        taskJson: String,
        notificationConfigJson: String?,
        notificationTypeOrdinal: Int
    ): String {
        return getEngine(context).register(
            notificationId = notificationId,
            taskJson = taskJson,
            notificationConfigJson = notificationConfigJson,
            notificationTypeOrdinal = notificationTypeOrdinal,
            activeNotificationIds = { getActiveNotificationIds(context) }
        )
    }

    fun resolve(context: Context, notificationId: Int, token: String?): StoredNotificationTap? {
        return getEngine(context).resolve(notificationId, token)
    }

    fun remove(context: Context, notificationId: Int) {
        getEngine(context).remove(notificationId)
    }

    fun prune(context: Context) {
        getEngine(context).prune(getActiveNotificationIds(context))
    }

    private fun getActiveNotificationIds(context: Context): Set<Int>? {
        return try {
            val manager = context.applicationContext
                .getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            manager?.activeNotifications?.map { it.id }?.toSet()
        } catch (_: Exception) {
            null
        }
    }
}
