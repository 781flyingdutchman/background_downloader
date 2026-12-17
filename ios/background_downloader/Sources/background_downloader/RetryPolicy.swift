//
//  RetryPolicy.swift
//  background_downloader
//
//  Pure retry evaluation and backoff policy on iOS.
//

import Foundation

// MARK: - RetryPolicy (Pure)

struct RetryDecision: Equatable {
    let willRetry: Bool
    let nextRetriesRemaining: Int
    let delaySeconds: TimeInterval
    let highWaterMarkBytes: Int64
    let totalRetriesUsed: Int
}

enum RetryPolicy {
    static func calculateBackoffSeconds(retries: Int, nextRetriesRemaining: Int) -> TimeInterval {
        let retryIndex = max(0, retries - nextRetriesRemaining - 1)
        return TimeInterval(2 << min(retryIndex, 8))
    }

    static func extractResumeBytes(from resumeData: Data?) -> Int64? {
        guard let data = resumeData, !data.isEmpty else { return nil }
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let bytes = plist["NSURLSessionResumeBytesReceived"] as? NSNumber {
            return bytes.int64Value
        }
        let allowedClasses: [AnyClass] = [
            NSDictionary.self,
            NSString.self,
            NSNumber.self,
            NSData.self,
            NSURL.self,
            NSArray.self,
            NSDate.self
        ]
        if let dict = (try? NSKeyedUnarchiver.unarchivedObject(ofClasses: allowedClasses, from: data)) as? [String: Any],
           let bytes = dict["NSURLSessionResumeBytesReceived"] as? NSNumber {
            return bytes.int64Value
        }
        return nil
    }

    static func evaluateRetry(
        task: Task,
        durableBytes: Int64,
        highWaterBytes: Int64,
        totalRetriesUsed: Int,
        jitterFactorOverride: Double? = nil
    ) -> RetryDecision {
        if logicalParentId(task: task) != nil || isLogicalTask(task: task) || task.retries <= 0 {
            return RetryDecision(
                willRetry: false,
                nextRetriesRemaining: 0,
                delaySeconds: 0,
                highWaterMarkBytes: highWaterBytes,
                totalRetriesUsed: totalRetriesUsed
            )
        }
        guard let config = task.options?.retryConfig else {
            if task.retriesRemaining <= 0 {
                return RetryDecision(
                    willRetry: false,
                    nextRetriesRemaining: 0,
                    delaySeconds: 0,
                    highWaterMarkBytes: highWaterBytes,
                    totalRetriesUsed: totalRetriesUsed
                )
            }
            let nextRemaining = task.retriesRemaining - 1
            return RetryDecision(
                willRetry: true,
                nextRetriesRemaining: nextRemaining,
                delaySeconds: calculateBackoffSeconds(retries: task.retries, nextRetriesRemaining: nextRemaining),
                highWaterMarkBytes: highWaterBytes,
                totalRetriesUsed: totalRetriesUsed + 1
            )
        }

        if totalRetriesUsed >= config.maxTotalRetries {
            return RetryDecision(
                willRetry: false,
                nextRetriesRemaining: 0,
                delaySeconds: 0,
                highWaterMarkBytes: highWaterBytes,
                totalRetriesUsed: totalRetriesUsed
            )
        }

        let madeProgress = config.resetRetriesOnProgress &&
            durableBytes > 0 &&
            (durableBytes - highWaterBytes) >= config.minProgressBytes
        let effectiveRemaining = madeProgress ? task.retries : task.retriesRemaining
        if effectiveRemaining <= 0 {
            return RetryDecision(
                willRetry: false,
                nextRetriesRemaining: 0,
                delaySeconds: 0,
                highWaterMarkBytes: highWaterBytes,
                totalRetriesUsed: totalRetriesUsed
            )
        }

        let nextRemaining = effectiveRemaining - 1
        let consecutiveIndex = max(0, task.retries - nextRemaining - 1)
        let clampedFirstMs = max(0.0, Double(config.firstRetryDelayMs))
        let clampedMaxMs = max(0.0, Double(config.maxRetryDelayMs))
        let rawMs = clampedFirstMs * Double(1 << min(consecutiveIndex, 16))
        let finiteRawMs = rawMs.isFinite ? rawMs : clampedMaxMs
        let cappedMs = clampedMaxMs > 0.0 ? min(finiteRawMs, clampedMaxMs) : finiteRawMs
        let clampedJitter = config.jitter.isFinite ? min(1.0, max(0.0, config.jitter)) : 0.0
        let jitteredMs: Double
        if clampedJitter > 0.0 {
            let rawFactor = jitterFactorOverride ?? (1.0 + (Double.random(in: -1.0...1.0) * clampedJitter))
            let safeFactor = rawFactor.isFinite ? max(0.0, rawFactor) : 1.0
            let product = cappedMs * safeFactor
            jitteredMs = product.isFinite ? product.rounded() : cappedMs
        } else {
            jitteredMs = cappedMs
        }
        let safeDelayMs = jitteredMs.isFinite ? max(1000.0, jitteredMs) : 1000.0
        let rawSeconds = (safeDelayMs / 1000.0).rounded()
        let delaySeconds = TimeInterval(rawSeconds.isFinite ? min(86_400.0, max(1.0, rawSeconds)) : 1.0)
        return RetryDecision(
            willRetry: true,
            nextRetriesRemaining: nextRemaining,
            delaySeconds: delaySeconds,
            highWaterMarkBytes: madeProgress ? durableBytes : highWaterBytes,
            totalRetriesUsed: totalRetriesUsed + 1
        )
    }

    static func willRetryAfterFailure(
        task: Task,
        durableBytes: Int64,
        highWaterBytes: Int64,
        totalRetriesUsed: Int
    ) -> Bool {
        evaluateRetry(
            task: task,
            durableBytes: durableBytes,
            highWaterBytes: highWaterBytes,
            totalRetriesUsed: totalRetriesUsed
        ).willRetry
    }
}
