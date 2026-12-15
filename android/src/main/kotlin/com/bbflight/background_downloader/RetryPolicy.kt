package com.bbflight.background_downloader

import java.security.SecureRandom
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToLong

/**
 * Pure retry evaluation decision used for both unit tests and live [TaskCoordinator] scheduling.
 */
internal data class RetryDecision(
    val willRetry: Boolean,
    val nextRetriesRemaining: Int,
    val delaySeconds: Long,
    val newHighWaterMarkBytes: Long,
    val newTotalRetriesUsed: Int
)

/**
 * Pure retry policy supporting both legacy `retries`/`retriesRemaining` exponential backoff
 * (`2..512s`) and configurable [RetryConfig] with progress-reset, max total retries, and jitter.
 */
internal object RetryPolicy {
    private val jitterRandom = SecureRandom()

    fun calculateBackoffSeconds(retries: Int, nextRetriesRemaining: Int): Long {
        val retryIndex = max(0, retries - nextRetriesRemaining - 1)
        return 2L shl min(retryIndex, 8)
    }

    fun evaluateRetry(
        task: Task,
        durableBytes: Long,
        highWaterMarkBytes: Long,
        totalRetriesUsed: Int,
        jitterFactorOverride: Double? = null
    ): RetryDecision {
        val config = task.options?.retryConfig
        if (config == null) {
            if (task.retriesRemaining <= 0) {
                return RetryDecision(
                    willRetry = false,
                    nextRetriesRemaining = task.retriesRemaining,
                    delaySeconds = 0L,
                    newHighWaterMarkBytes = highWaterMarkBytes,
                    newTotalRetriesUsed = totalRetriesUsed
                )
            }
            val nextRemaining = task.retriesRemaining - 1
            return RetryDecision(
                willRetry = true,
                nextRetriesRemaining = nextRemaining,
                delaySeconds = calculateBackoffSeconds(task.retries, nextRemaining),
                newHighWaterMarkBytes = highWaterMarkBytes,
                newTotalRetriesUsed = totalRetriesUsed + 1
            )
        }

        if (task.retries <= 0 || totalRetriesUsed >= config.maxTotalRetries) {
            return RetryDecision(
                willRetry = false,
                nextRetriesRemaining = task.retriesRemaining,
                delaySeconds = 0L,
                newHighWaterMarkBytes = highWaterMarkBytes,
                newTotalRetriesUsed = totalRetriesUsed
            )
        }

        val madeProgress = config.resetRetriesOnProgress &&
            durableBytes > 0L &&
            (durableBytes - highWaterMarkBytes) >= config.minProgressBytes
        val effectiveRemaining = if (madeProgress) task.retries else task.retriesRemaining
        if (effectiveRemaining <= 0) {
            return RetryDecision(
                willRetry = false,
                nextRetriesRemaining = effectiveRemaining,
                delaySeconds = 0L,
                newHighWaterMarkBytes = highWaterMarkBytes,
                newTotalRetriesUsed = totalRetriesUsed
            )
        }

        val nextRemaining = effectiveRemaining - 1
        val consecutiveIndex = max(0, task.retries - nextRemaining - 1)
        val multiplier = 1L shl min(consecutiveIndex, 16)
        val rawDelayMs = if (config.firstRetryDelayMs > 0L && multiplier > Long.MAX_VALUE / config.firstRetryDelayMs) {
            config.maxRetryDelayMs
        } else {
            config.firstRetryDelayMs * multiplier
        }
        val cappedMs = min(rawDelayMs, config.maxRetryDelayMs)
        val jitteredMs = if (config.jitter > 0.0) {
            val factor = jitterFactorOverride ?: (1.0 + ((jitterRandom.nextDouble() * 2.0 - 1.0) * config.jitter))
            (cappedMs * factor).roundToLong()
        } else {
            cappedMs
        }
        val delaySeconds = max(1L, (max(1000L, jitteredMs) / 1000.0).roundToLong())
        return RetryDecision(
            willRetry = true,
            nextRetriesRemaining = nextRemaining,
            delaySeconds = delaySeconds,
            newHighWaterMarkBytes = if (madeProgress) durableBytes else highWaterMarkBytes,
            newTotalRetriesUsed = totalRetriesUsed + 1
        )
    }

    fun willRetryAfterFailure(
        taskStore: TaskStore,
        task: Task,
        durableBytes: Long
    ): Boolean {
        if (task.retries <= 0 || task.logicalParentId() != null) {
            return false
        }
        if (task.options?.retryConfig == null) {
            return task.retriesRemaining > 0
        }
        val row = taskStore.getTask(task.taskId)
        return evaluateRetry(
            task = task,
            durableBytes = durableBytes,
            highWaterMarkBytes = row?.retryHighWaterBytes ?: 0L,
            totalRetriesUsed = row?.retryTotalUsed ?: 0
        ).willRetry
    }
}
