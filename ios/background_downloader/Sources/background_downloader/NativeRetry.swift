//
//  NativeRetry.swift
//  background_downloader
//

import Foundation
import os.log

/// Persisted payload describing a task waiting for its next native retry attempt on iOS.
struct RetryItem: Encodable {
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
    let scheduledAtMs: Int64
    let retryAtMs: Int64
    let scheduleToken: Int64
}

extension RetryItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case task
        case notificationConfigJsonString
        case resumeDataAsBase64String
        case scheduledAtMs
        case retryAtMs
        case scheduleToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(Task.self, forKey: .task)
        notificationConfigJsonString = try container.decodeIfPresent(String.self, forKey: .notificationConfigJsonString)
        resumeDataAsBase64String = try container.decodeIfPresent(String.self, forKey: .resumeDataAsBase64String) ?? ""
        scheduledAtMs = try container.decodeIfPresent(Int64.self, forKey: .scheduledAtMs) ?? 0
        retryAtMs = try container.decodeIfPresent(Int64.self, forKey: .retryAtMs) ?? 0
        scheduleToken = try container.decodeIfPresent(Int64.self, forKey: .scheduleToken) ?? 0
    }
}

/// Persisted progress-aware retry state for a task on iOS.
struct RetryProgressState: Codable {
    var highWaterMarkBytes: Int64 = 0
    var totalRetriesUsed: Int = 0
}

struct RetryDecision {
    let willRetry: Bool
    let nextRetriesRemaining: Int
    let delaySeconds: TimeInterval
    let highWaterMarkBytes: Int64
    let totalRetriesUsed: Int
}

/// Manages native retry persistence, scheduling via `URLSessionTask.earliestBeginDate`,
/// cancellation, and inspection for iOS.
enum NativeRetry {
    private static let retryLock = NSLock()
    private static var nextScheduleToken: Int64 = 0
    private static var inFlightScheduleTasks = [String: (token: Int64, task: _Concurrency.Task<Void, Never>)]()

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
        if let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) {
            unarchiver.requiresSecureCoding = false
            if let dict = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? [String: Any],
               let bytes = dict["NSURLSessionResumeBytesReceived"] as? NSNumber {
                return bytes.int64Value
            }
        }
        return nil
    }

    static func getRetryState(taskId: String) -> RetryProgressState {
        guard let raw = NativeStore.shared.get(namespace: .retryState, key: taskId),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(RetryProgressState.self, from: data)
        else {
            return RetryProgressState()
        }
        return decoded
    }

    static func putRetryState(taskId: String, state: RetryProgressState) {
        if let data = try? JSONEncoder().encode(state),
           let json = String(data: data, encoding: .utf8) {
            NativeStore.shared.put(namespace: .retryState, key: taskId, payload: json)
        }
    }

    static func clearRetryState(taskId: String) {
        _ = NativeStore.shared.pop(namespace: .retryState, key: taskId)
    }

    static func evaluateRetry(
        task: Task,
        durableBytes: Int64,
        state: RetryProgressState,
        jitterFactorOverride: Double? = nil
    ) -> RetryDecision {
        guard let config = task.options?.retryConfig else {
            if task.retriesRemaining <= 0 {
                return RetryDecision(willRetry: false, nextRetriesRemaining: 0, delaySeconds: 0, highWaterMarkBytes: state.highWaterMarkBytes, totalRetriesUsed: state.totalRetriesUsed)
            }
            let nextRemaining = task.retriesRemaining - 1
            return RetryDecision(
                willRetry: true,
                nextRetriesRemaining: nextRemaining,
                delaySeconds: calculateBackoffSeconds(retries: task.retries, nextRetriesRemaining: nextRemaining),
                highWaterMarkBytes: state.highWaterMarkBytes,
                totalRetriesUsed: state.totalRetriesUsed + 1
            )
        }

        if task.retries <= 0 || state.totalRetriesUsed >= config.maxTotalRetries {
            return RetryDecision(willRetry: false, nextRetriesRemaining: 0, delaySeconds: 0, highWaterMarkBytes: state.highWaterMarkBytes, totalRetriesUsed: state.totalRetriesUsed)
        }

        let madeProgress = config.resetRetriesOnProgress &&
            durableBytes > 0 &&
            (durableBytes - state.highWaterMarkBytes) >= config.minProgressBytes
        let effectiveRemaining = madeProgress ? task.retries : task.retriesRemaining
        if effectiveRemaining <= 0 {
            return RetryDecision(willRetry: false, nextRetriesRemaining: 0, delaySeconds: 0, highWaterMarkBytes: state.highWaterMarkBytes, totalRetriesUsed: state.totalRetriesUsed)
        }

        let nextRemaining = effectiveRemaining - 1
        let consecutiveIndex = max(0, task.retries - nextRemaining - 1)
        let rawMs = Double(config.firstRetryDelayMs) * Double(1 << min(consecutiveIndex, 16))
        let cappedMs = min(rawMs, Double(config.maxRetryDelayMs))
        let jitteredMs: Double
        if config.jitter > 0.0 {
            let factor = jitterFactorOverride ?? (1.0 + (Double.random(in: -1.0...1.0) * config.jitter))
            jitteredMs = (cappedMs * factor).rounded()
        } else {
            jitteredMs = cappedMs
        }
        let delaySeconds = TimeInterval(max(1.0, (max(1000.0, jitteredMs) / 1000.0).rounded()))
        return RetryDecision(
            willRetry: true,
            nextRetriesRemaining: nextRemaining,
            delaySeconds: delaySeconds,
            highWaterMarkBytes: madeProgress ? durableBytes : state.highWaterMarkBytes,
            totalRetriesUsed: state.totalRetriesUsed + 1
        )
    }

    static func willRetryAfterFailure(task: Task, durableBytes: Int64) -> Bool {
        if task.retries <= 0 || logicalParentId(task: task) != nil {
            return false
        }
        if task.options?.retryConfig == nil {
            return task.retriesRemaining > 0
        }
        let state = getRetryState(taskId: task.taskId)
        return evaluateRetry(task: task, durableBytes: durableBytes, state: state).willRetry
    }

    static func get(taskId: String) -> RetryItem? {
        guard let raw = NativeStore.shared.get(namespace: .retryTasks, key: taskId),
              let data = raw.data(using: .utf8)
        else {
            return nil
        }
        return try? JSONDecoder().decode(RetryItem.self, from: data)
    }

    static func pop(taskId: String) -> RetryItem? {
        retryLock.withLock {
            guard let raw = NativeStore.shared.pop(namespace: .retryTasks, key: taskId),
                  let data = raw.data(using: .utf8)
            else {
                return nil
            }
            return try? JSONDecoder().decode(RetryItem.self, from: data)
        }
    }

    static func has(taskId: String) -> Bool {
        return NativeStore.shared.get(namespace: .retryTasks, key: taskId) != nil
    }

    static func allTaskIds() -> Set<String> {
        return NativeStore.shared.keys(namespace: .retryTasks)
    }

    static func allTasks(group: String? = nil) -> [Task] {
        let rawMap = NativeStore.shared.getAll(namespace: .retryTasks)
        var result = [Task]()
        let decoder = JSONDecoder()
        for (taskId, raw) in rawMap {
            guard let data = raw.data(using: .utf8),
                  let item = try? decoder.decode(RetryItem.self, from: data)
            else {
                os_log("NativeRetry: skipping undecodable retry item %@", log: log, type: .info, taskId)
                continue
            }
            if group == nil || item.task.group == group {
                result.append(item.task)
            }
        }
        return result
    }

    static func taskForId(_ taskId: String) -> Task? {
        return get(taskId: taskId)?.task
    }

    /// Persists a retry entry synchronously, emits `TaskStatus.waitingToRetry` + `-4.0` progress,
    /// and schedules the delayed `URLSessionTask` with `earliestBeginDate`.
    static func scheduleRetry(
        task: Task,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String
    ) {
        let resumeData = Data(base64Encoded: resumeDataAsBase64String)
        let durableBytes = extractResumeBytes(from: resumeData) ?? 0
        let state = getRetryState(taskId: task.taskId)
        let decision = evaluateRetry(task: task, durableBytes: durableBytes, state: state)
        let nextRetriesRemaining = decision.willRetry ? decision.nextRetriesRemaining : max(0, task.retriesRemaining - 1)
        let delaySeconds = decision.willRetry ? decision.delaySeconds : calculateBackoffSeconds(retries: task.retries, nextRetriesRemaining: nextRetriesRemaining)
        if task.options?.retryConfig != nil {
            putRetryState(
                taskId: task.taskId,
                state: RetryProgressState(
                    highWaterMarkBytes: decision.highWaterMarkBytes,
                    totalRetriesUsed: decision.totalRetriesUsed
                )
            )
        }
        let retryTask = task.copyWith(retriesRemaining: nextRetriesRemaining)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let retryAt = Date(timeIntervalSince1970: Double(nowMs) / 1000.0 + delaySeconds)
        let token = retryLock.withLock { () -> Int64 in
            nextScheduleToken += 1
            return nextScheduleToken
        }
        let item = RetryItem(
            task: retryTask,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: resumeDataAsBase64String,
            scheduledAtMs: nowMs,
            retryAtMs: nowMs + Int64(delaySeconds * 1000.0),
            scheduleToken: token
        )
        guard let retryJson = jsonStringFor(task: retryTask),
              let itemData = try? JSONEncoder().encode(item),
              let itemJson = String(data: itemData, encoding: .utf8)
        else {
            os_log("NativeRetry: failed to serialize retry item for taskId %@", log: log, type: .error, task.taskId)
            return
        }

        UrlSessionDelegate.enterPendingBackgroundCallback()
        retryLock.withLock {
            NativeStore.shared.put(namespace: .retryTasks, key: retryTask.taskId, payload: itemJson)
            let scheduleTask = _Concurrency.Task.detached {
                defer {
                    retryLock.withLock {
                        if inFlightScheduleTasks[retryTask.taskId]?.token == token {
                            inFlightScheduleTasks.removeValue(forKey: retryTask.taskId)
                        }
                    }
                    UrlSessionDelegate.leavePendingBackgroundCallback()
                }
                // Abort if canceled or superseded before doEnqueue starts
                let stillScheduled = retryLock.withLock {
                    get(taskId: retryTask.taskId)?.scheduleToken == token
                }
                guard stillScheduled else {
                    return
                }
                let ok = await BDPlugin.instance.doEnqueue(
                    taskJsonString: retryJson,
                    notificationConfigJsonString: notificationConfigJsonString,
                    resumeDataAsBase64String: resumeDataAsBase64String,
                    earliestBeginDate: retryAt,
                    skipEnqueuedStatusUpdate: true
                )
                if !ok {
                    guard let popped = pop(taskId: retryTask.taskId),
                          popped.scheduleToken == token
                    else {
                        return
                    }
                    await handleRetryEnqueueFailure(item: popped)
                }
            }
            inFlightScheduleTasks[retryTask.taskId] = (token: token, task: scheduleTask)
        }

        os_log(
            "TaskId %@ failed, waiting %.0f seconds before retrying. %d retries remaining",
            log: log,
            type: .info,
            retryTask.taskId,
            delaySeconds,
            nextRetriesRemaining
        )

        processStatusUpdate(task: retryTask, status: .waitingToRetry)
        if providesProgressUpdates(task: retryTask) {
            processProgressUpdate(task: retryTask, progress: -4.0)
        }
    }

    static func cancelRetry(taskId: String, emitCanceled: Bool) async -> Bool {
        let (item, pendingSchedule) = retryLock.withLock { () -> (RetryItem?, _Concurrency.Task<Void, Never>?) in
            let raw = NativeStore.shared.pop(namespace: .retryTasks, key: taskId)
            clearRetryState(taskId: taskId)
            let decoded = raw.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(RetryItem.self, from: $0) }
            let inFlight = inFlightScheduleTasks.removeValue(forKey: taskId)?.task
            return (decoded, inFlight)
        }
        guard let item else {
            return false
        }
        // Wait for any in-flight doEnqueue to observe the cleared retryTasks row (and bail or finish)
        await pendingSchedule?.value
        await suppressAndCancelSessionTasks(for: [taskId])
        BDPlugin.removeTempUploadFile(taskId: taskId)
        if emitCanceled {
            emitCanceledForItem(item)
        }
        return true
    }

    static func resetGroup(_ group: String) async -> Int {
        let (matching, pendingSchedules) = retryLock.withLock { () -> ([RetryItem], [_Concurrency.Task<Void, Never>]) in
            let all = allTasksWithPayload()
            var removed = [RetryItem]()
            var inFlight = [_Concurrency.Task<Void, Never>]()
            for item in all where item.task.group == group {
                NativeStore.shared.delete(namespace: .retryTasks, key: item.task.taskId)
                clearRetryState(taskId: item.task.taskId)
                removed.append(item)
                if let pending = inFlightScheduleTasks.removeValue(forKey: item.task.taskId)?.task {
                    inFlight.append(pending)
                }
            }
            return (removed, inFlight)
        }
        guard !matching.isEmpty else {
            return 0
        }
        for pending in pendingSchedules {
            await pending.value
        }
        let ids = Set(matching.map { $0.task.taskId })
        await suppressAndCancelSessionTasks(for: ids)
        for item in matching {
            BDPlugin.removeTempUploadFile(taskId: item.task.taskId)
            emitCanceledForItem(item)
        }
        return matching.count
    }

    /// Consumes a waiting retry when the delayed `URLSessionTask` begins or wakes up.
    ///
    /// Returns `true` if the `URLSessionTask` may proceed loading, or `false` if it was
    /// handed over to `HoldingQueue` and should be canceled with its completion suppressed.
    static func handleDelayedTaskStart(
        urlSessionTask: URLSessionTask,
        task: Task
    ) async -> Bool {
        guard let retryItem = pop(taskId: task.taskId) else {
            return true
        }
        if let configJson = retryItem.notificationConfigJsonString {
            BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[task.taskId] = configJson
            }
        }
        if let hq = BDPlugin.currentHoldingQueue() {
            let enqueueItem = EnqueueItem(
                task: retryItem.task,
                notificationConfigJsonString: retryItem.notificationConfigJsonString,
                resumeDataAsBase64String: retryItem.resumeDataAsBase64String
            )
            let acquired = await hq.tryAcquireSlotOrEnqueue(
                item: enqueueItem,
                beforeAdvance: {
                    processStatusUpdate(task: retryItem.task, status: .enqueued)
                }
            )
            if !acquired {
                BDPlugin.propertyLock.withLock {
                    _ = BDPlugin.suppressedUrlSessionTaskIdentifiers.insert(urlSessionTask.taskIdentifier)
                }
                return false
            }
        } else {
            processStatusUpdate(task: retryItem.task, status: .enqueued)
            await registerEnqueue(
                task: retryItem.task,
                notificationConfigJsonString: retryItem.notificationConfigJsonString,
                success: true
            )
        }
        return true
    }

    /// Synchronous fallback in case `willBeginDelayedRequest` was skipped (e.g. `withResumeData`),
    /// ensuring `.enqueued` is still emitted before `.running` or terminal status.
    static func consumeFallbackIfNeeded(task: Task) {
        guard let retryItem = pop(taskId: task.taskId) else {
            return
        }
        if let configJson = retryItem.notificationConfigJsonString {
            BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[task.taskId] = configJson
            }
        }
        processStatusUpdate(task: retryItem.task, status: .enqueued)
        _Concurrency.Task {
            await registerEnqueue(
                task: retryItem.task,
                notificationConfigJsonString: retryItem.notificationConfigJsonString,
                success: true
            )
        }
    }

    private static func allTasksWithPayload() -> [RetryItem] {
        let rawMap = NativeStore.shared.getAll(namespace: .retryTasks)
        let decoder = JSONDecoder()
        return rawMap.compactMap { (_, raw) in
            guard let data = raw.data(using: .utf8) else { return nil }
            return try? decoder.decode(RetryItem.self, from: data)
        }
    }

    private static func suppressAndCancelSessionTasks(for taskIds: Set<String>) async {
        let tasks = await UrlSessionDelegate.getAllUrlSessionTasks().filter { urlTask in
            guard let bgdTask = getTaskFrom(urlSessionTask: urlTask) else { return false }
            return taskIds.contains(bgdTask.taskId)
        }
        if !tasks.isEmpty {
            BDPlugin.propertyLock.withLock {
                for urlTask in tasks {
                    BDPlugin.suppressedUrlSessionTaskIdentifiers.insert(urlTask.taskIdentifier)
                }
            }
            for urlTask in tasks {
                urlTask.cancel()
            }
        }
    }

    private static func emitCanceledForItem(_ item: RetryItem) {
        processStatusUpdate(task: item.task, status: .canceled)
        let configString = item.notificationConfigJsonString
            ?? BDPlugin.propertyLock.withLock { BDPlugin.notificationConfigJsonStrings[item.task.taskId] }
        let config = configString.flatMap { notificationConfigFrom(jsonString: $0) }
        updateNotification(task: item.task, notificationType: .canceled, notificationConfig: config)
        BDPlugin.propertyLock.withLock {
            _ = BDPlugin.notificationConfigJsonStrings.removeValue(forKey: item.task.taskId)
        }
    }

    private static func handleRetryEnqueueFailure(item: RetryItem) async {
        os_log("Could not re-enqueue taskId %@ after retry timeout", log: log, type: .info, item.task.taskId)
        clearRetryState(taskId: item.task.taskId)
        BDPlugin.removeTempUploadFile(taskId: item.task.taskId)
        let exception = TaskException(
            type: .general,
            httpResponseCode: -1,
            description: "Could not enqueue taskId \(item.task.taskId) after retry timeout"
        )
        processStatusUpdate(
            task: item.task,
            status: .failed,
            taskException: exception,
            suppressRetry: true
        )
        let config = item.notificationConfigJsonString.flatMap { notificationConfigFrom(jsonString: $0) }
        if config != nil {
            updateNotification(task: item.task, notificationType: .error, notificationConfig: config)
        }
        if item.task.options?.hasOnFinishedCallback() == true {
            let statusUpdate = TaskStatusUpdate(
                task: item.task,
                taskStatus: .failed,
                exception: exception
            )
            UrlSessionDelegate.enterPendingBackgroundCallback()
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            if !(await invokeOnTaskFinishedCallback(taskStatusUpdate: statusUpdate)) {
                os_log("Could not invoke onTaskFinishedCallback", log: log, type: .error)
            }
        }
    }
}
