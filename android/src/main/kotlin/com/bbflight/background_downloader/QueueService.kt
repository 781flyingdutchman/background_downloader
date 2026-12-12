package com.bbflight.background_downloader

import android.util.Log
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * Queue service that executes things on a queue, to ensure ordered execution
 * and potentially manage delay
 */
@Suppress("ConstPropertyName")
object QueueService {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    private data class DeletionItem(
        val taskId: String,
        val generation: Long,
        val deleteAtMillis: Long
    )

    private sealed class BackgroundQueueItem {
        data class Post(val bgPost: BackgroundPost) : BackgroundQueueItem()
        data class Barrier(val done: CompletableDeferred<Unit>) : BackgroundQueueItem()
    }

    private val taskGeneration = ConcurrentHashMap<String, AtomicLong>()
    private val taskIdDeletionQueue = Channel<DeletionItem>(capacity = Channel.UNLIMITED)
    private const val minTaskIdDeletionDelay: Long = 2000L //ms

    private val backgroundPostQueue = Channel<BackgroundQueueItem>(capacity = Channel.UNLIMITED)


    /**
     * Starts listening to the queues and processes each item
     *
     * taskIdDeletionQueue:
     *    Each item is a [DeletionItem]; if the task's generation has not advanced since it was
     *    scheduled for cleanup, its entries are removed from BDPlugin maps.
     *
     * backgroundPostQueue:
     *    Each item is a [BackgroundPost] that will be invoked sequentially on [Dispatchers.Main],
     *    with [BackgroundPost.onSuccess] / [BackgroundPost.onFail] dispatched on [Dispatchers.IO].
     */
    init {
        scope.launch {
            for (item in taskIdDeletionQueue) {
                val remaining = item.deleteAtMillis - System.currentTimeMillis()
                if (remaining > 0) {
                    delay(remaining)
                }
                val currentGen = taskGeneration[item.taskId]?.get() ?: 0L
                if (currentGen == item.generation) {
                    BDPlugin.bgChannelByTaskId.remove(item.taskId)
                    BDPlugin.notificationConfigJsonStrings.remove(item.taskId)
                    BDPlugin.removeCachedTaskCanResumeIfFalse(item.taskId)
                }
            }
        }
        scope.launch {
            for (queueItem in backgroundPostQueue) {
                when (queueItem) {
                    is BackgroundQueueItem.Barrier -> {
                        queueItem.done.complete(Unit)
                    }

                    is BackgroundQueueItem.Post -> {
                        val bgPost = queueItem.bgPost
                        val success = CompletableDeferred<Boolean>()
                        try {
                            withContext(Dispatchers.Main) {
                                val argList = mutableListOf<Any>(
                                    TransferWorker.taskToJsonString(bgPost.task)
                                )
                                if (bgPost.arg is ArrayList<*>) {
                                    argList.addAll(bgPost.arg)
                                } else {
                                    argList.add(bgPost.arg)
                                }
                                val bgChannel = BDPlugin.backgroundChannel(taskId = bgPost.task.taskId)
                                if (bgChannel != null) {
                                    bgChannel.invokeMethod(
                                        bgPost.method, argList, FlutterBooleanResultHandler(success)
                                    )
                                } else {
                                    Log.i(
                                        TaskRunner.TAG,
                                        "Could not post ${bgPost.method} to background channel"
                                    )
                                    success.complete(false)
                                }
                            }
                        } catch (e: Exception) {
                            Log.w(
                                TaskRunner.TAG,
                                "Exception trying to post ${bgPost.method} to background channel: ${e.message}"
                            )
                            if (!success.isCompleted) {
                                success.complete(false)
                            }
                        }
                        val posted = !BDPlugin.forceFailPostOnBackgroundChannel && success.await()
                        if (bgPost.onSuccess != null || bgPost.onFail != null) {
                            scope.launch(Dispatchers.IO) {
                                if (posted) {
                                    bgPost.onSuccess?.invoke()
                                } else {
                                    bgPost.onFail?.invoke()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /**
     * Advances the generation counter for [taskId] so any previously scheduled cleanup for an
     * earlier run of the same taskId will not remove active state.
     */
    fun markTaskActive(taskId: String): Long =
        taskGeneration.getOrPut(taskId) { AtomicLong(0L) }.incrementAndGet()

    /**
     * Remove this [taskId] from [BDPlugin.bgChannelByTaskId] and
     * [BDPlugin.notificationConfigJsonStrings] if not superseded by a newer run.
     */
    suspend fun cleanupTaskId(taskId: String) {
        val currentGen = taskGeneration[taskId]?.get() ?: 0L
        taskIdDeletionQueue.send(
            DeletionItem(
                taskId = taskId,
                generation = currentGen,
                deleteAtMillis = System.currentTimeMillis() + minTaskIdDeletionDelay
            )
        )
    }

    /**
     * Post this [BackgroundPost] on the background channel
     */
    suspend fun postOnBackgroundChannel(bgPost: BackgroundPost) {
        backgroundPostQueue.send(BackgroundQueueItem.Post(bgPost))
    }

    /**
     * Waits until all previously queued [BackgroundPost] items have been processed
     * (or [timeoutMs] elapses), ensuring callers such as [TaskCoordinator.reset] do not
     * return while cancel status updates are still draining to Dart.
     */
    suspend fun flushBackgroundPosts(timeoutMs: Long = 15_000L) {
        val done = CompletableDeferred<Unit>()
        backgroundPostQueue.send(BackgroundQueueItem.Barrier(done))
        withTimeoutOrNull(timeoutMs) {
            done.await()
        }
    }
}

/**
 * BackgroundPost to be sent via backgroundChannel to Flutter, used in [QueueService]
 */
data class BackgroundPost(
    val task: Task,
    val method: String,
    val arg: Any,
    val onFail: (suspend () -> Unit)? = null,
    val onSuccess: (suspend () -> Unit)? = null
)
