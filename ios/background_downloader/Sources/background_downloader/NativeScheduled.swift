//
//  NativeScheduled.swift
//  background_downloader
//
//  Created for TaskOptions.earliestStartTime scheduling on iOS.
//

import Foundation
import os.log

/// Persisted payload describing a task scheduled to start at/after `earliestStartTimeMs`.
struct ScheduledItem: Encodable {
    let task: Task
    let rawTaskJsonString: String
    let notificationConfigJsonString: String?
    let scheduledAtMs: Int64
    let earliestStartTimeMs: Int64
    let isLogicalTask: Bool
    let scheduleToken: Int64
}

extension ScheduledItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case task
        case rawTaskJsonString
        case notificationConfigJsonString
        case scheduledAtMs
        case earliestStartTimeMs
        case isLogicalTask
        case scheduleToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(Task.self, forKey: .task)
        rawTaskJsonString = try container.decodeIfPresent(String.self, forKey: .rawTaskJsonString) ?? ""
        notificationConfigJsonString = try container.decodeIfPresent(String.self, forKey: .notificationConfigJsonString)
        scheduledAtMs = try container.decodeIfPresent(Int64.self, forKey: .scheduledAtMs) ?? 0
        earliestStartTimeMs = try container.decodeIfPresent(Int64.self, forKey: .earliestStartTimeMs) ?? 0
        isLogicalTask = try container.decodeIfPresent(Bool.self, forKey: .isLogicalTask) ?? false
        scheduleToken = try container.decodeIfPresent(Int64.self, forKey: .scheduleToken) ?? 0
    }
}

/// Manages persistence, URLSession `earliestBeginDate` scheduling, cancellation,
/// pausing, and wake-up handoff for tasks with `TaskOptions.earliestStartTime` on iOS.
enum NativeScheduled {
    static let logicalSentinelPrefix = "__bd_logical_schedule__:"
    private static let fallbackSentinelUrl = URL(string: "https://example.invalid")!
    private static let scheduleLock = NSLock()
    private static var nextScheduleToken: Int64 = 0

    /// Extracts the `taskId` from a sentinel `URLSessionTask.taskDescription`, or `nil`.
    static func logicalSentinelTaskId(from description: String?) -> String? {
        guard let description, description.hasPrefix(logicalSentinelPrefix) else {
            return nil
        }
        let taskId = String(description.dropFirst(logicalSentinelPrefix.count))
        return taskId.isEmpty ? nil : taskId
    }

    /// Returns the `Date` to schedule for [task], or `nil` if [task] should execute immediately.
    static func shouldSchedule(task: Task, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)) -> Date? {
        guard let earliestMs = task.options?.earliestStartTime else {
            return nil
        }
        if isParallelDownloadTask(task: task) {
            if earliestMs > nowMs {
                os_log(
                    "earliestStartTime is not supported for ParallelDownloadTask %@; starting immediately",
                    log: log,
                    type: .info,
                    task.taskId
                )
            }
            return nil
        }
        guard earliestMs > nowMs else {
            return nil
        }
        return Date(timeIntervalSince1970: Double(earliestMs) / 1000.0)
    }

    static func get(taskId: String) -> ScheduledItem? {
        guard let raw = NativeStore.shared.get(namespace: .scheduledTasks, key: taskId),
              let data = raw.data(using: .utf8)
        else {
            return nil
        }
        return try? JSONDecoder().decode(ScheduledItem.self, from: data)
    }

    static func pop(taskId: String) -> ScheduledItem? {
        scheduleLock.withLock {
            guard let raw = NativeStore.shared.pop(namespace: .scheduledTasks, key: taskId),
                  let data = raw.data(using: .utf8)
            else {
                return nil
            }
            return try? JSONDecoder().decode(ScheduledItem.self, from: data)
        }
    }

    static func has(taskId: String) -> Bool {
        return NativeStore.shared.get(namespace: .scheduledTasks, key: taskId) != nil
    }

    static func allTaskIds() -> Set<String> {
        return NativeStore.shared.keys(namespace: .scheduledTasks)
    }

    static func allTasks(group: String? = nil) -> [Task] {
        return allItemsWithPayload()
            .filter { group == nil || $0.task.group == group }
            .map { $0.task }
    }

    static func allTaskJsonStrings(group: String? = nil) -> [String] {
        return allItemsWithPayload()
            .filter { group == nil || $0.task.group == group }
            .compactMap { item in
                item.rawTaskJsonString.isEmpty ? jsonStringFor(task: item.task) : item.rawTaskJsonString
            }
    }

    static func taskJsonString(forId taskId: String) -> String? {
        guard let item = get(taskId: taskId) else {
            return nil
        }
        return item.rawTaskJsonString.isEmpty ? jsonStringFor(task: item.task) : item.rawTaskJsonString
    }

    static func taskForId(_ taskId: String) -> Task? {
        return get(taskId: taskId)?.task
    }

    /// Persists and schedules [task] for future execution at/after [earliestStartDate].
    static func schedule(
        task: Task,
        rawTaskJsonString: String,
        notificationConfigJsonString: String?,
        earliestStartDate: Date,
        skipEnqueuedStatusUpdate: Bool = false
    ) async -> Bool {
        let isLogical = isLogicalTask(task: task)
        if isLogical {
            guard let protocolName = task.protocolName,
                  !protocolName.isEmpty,
                  LogicalTaskManager.shared.hasHandler(for: protocolName)
            else {
                os_log(
                    "Cannot schedule LogicalTask %@: missing protocol or unregistered handler",
                    log: log,
                    type: .error,
                    task.taskId
                )
                return false
            }
        } else if validateUrl(task) == nil {
            os_log("Invalid url for scheduled task %@: %@", log: log, type: .info, task.taskId, task.url)
            return false
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let earliestMs = Int64((earliestStartDate.timeIntervalSince1970 * 1000.0).rounded())
        let token = scheduleLock.withLock { () -> Int64 in
            nextScheduleToken += 1
            return nextScheduleToken
        }
        let item = ScheduledItem(
            task: task,
            rawTaskJsonString: rawTaskJsonString,
            notificationConfigJsonString: notificationConfigJsonString,
            scheduledAtMs: nowMs,
            earliestStartTimeMs: earliestMs,
            isLogicalTask: isLogical,
            scheduleToken: token
        )
        guard let itemData = try? JSONEncoder().encode(item),
              let itemJson = String(data: itemData, encoding: .utf8)
        else {
            os_log("NativeScheduled: failed to serialize scheduled item for taskId %@", log: log, type: .error, task.taskId)
            return false
        }

        scheduleLock.withLock {
            NativeStore.shared.put(namespace: .scheduledTasks, key: task.taskId, payload: itemJson)
        }
        if let notificationConfigJsonString {
            BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
            }
        }

        if isLogical {
            UrlSessionDelegate.createUrlSession()
            guard let urlSession = UrlSessionDelegate.urlSession else {
                _ = pop(taskId: task.taskId)
                return false
            }
            let sentinelUrl = validateUrl(task) ?? fallbackSentinelUrl
            var request = URLRequest(url: sentinelUrl)
            if taskRequiresWiFi(task: task) {
                request.allowsCellularAccess = false
            }
            let sentinelTask = urlSession.downloadTask(with: request)
            sentinelTask.taskDescription = "\(logicalSentinelPrefix)\(task.taskId)"
            sentinelTask.priority = 1 - Float(task.priority) / 10
            sentinelTask.earliestBeginDate = earliestStartDate
            sentinelTask.resume()
            if !skipEnqueuedStatusUpdate {
                processStatusUpdate(task: task, status: .enqueued)
                await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
            }
            return true
        }

        if !skipEnqueuedStatusUpdate {
            processStatusUpdate(task: task, status: .enqueued)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
        }

        let ok = await BDPlugin.instance.doEnqueue(
            taskJsonString: rawTaskJsonString,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: "",
            earliestBeginDate: earliestStartDate,
            skipEnqueuedStatusUpdate: true
        )
        if !ok {
            _ = pop(taskId: task.taskId)
            return false
        }
        return true
    }

    /// Called from `willBeginDelayedRequest` when a sentinel `URLSessionTask` for a
    /// scheduled `LogicalTask` wakes up. Starts the `LogicalTask` before the caller
    /// cancels the sentinel with `(.cancel, nil)`.
    static func handleLogicalSentinelWake(urlSessionTask: URLSessionTask) async {
        guard let taskId = logicalSentinelTaskId(from: urlSessionTask.taskDescription),
              let item = pop(taskId: taskId)
        else {
            return
        }
        UrlSessionDelegate.enterPendingBackgroundCallback()
        defer { UrlSessionDelegate.leavePendingBackgroundCallback() }

        let taskJson = item.rawTaskJsonString.isEmpty
            ? (jsonStringFor(task: item.task) ?? "")
            : item.rawTaskJsonString
        let ok = await LogicalTaskManager.shared.enqueue(
            taskJsonString: taskJson,
            notificationConfigJsonString: item.notificationConfigJsonString,
            skipEnqueuedStatusUpdate: true
        )
        if !ok {
            emitScheduledFailure(
                item: item,
                exception: TaskException(
                    type: .general,
                    httpResponseCode: -1,
                    description: "Could not start scheduled LogicalTask \(item.task.taskId)"
                )
            )
        }
    }

    /// Called from `didCompleteWithError` when a sentinel `URLSessionTask` finishes.
    /// `NSURLErrorCancelled` is expected when `willBeginDelayedRequest` cancels the sentinel
    /// or when the user cancels the scheduled task; any other error fails the task.
    static func handleLogicalSentinelCompleted(urlSessionTask: URLSessionTask, error: Error?) {
        guard let taskId = logicalSentinelTaskId(from: urlSessionTask.taskDescription) else {
            return
        }
        if let error {
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled {
                return
            }
            guard let item = pop(taskId: taskId) else {
                return
            }
            let exceptionType: ExceptionType = nsError.code == NSURLErrorTimedOut ? .connection : .general
            emitScheduledFailure(
                item: item,
                exception: TaskException(
                    type: exceptionType,
                    httpResponseCode: -1,
                    description: error.localizedDescription
                )
            )
        }
    }

    /// Consumes a scheduled regular task when `willBeginDelayedRequest` runs, handing it over
    /// to `HoldingQueue` if active (without emitting a duplicate `.enqueued` status).
    static func handleDelayedTaskStart(
        urlSessionTask: URLSessionTask,
        task: Task
    ) async -> Bool {
        guard let item = pop(taskId: task.taskId) else {
            return true
        }
        if let configJson = item.notificationConfigJsonString {
            BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[task.taskId] = configJson
            }
        }
        if let hq = BDPlugin.currentHoldingQueue() {
            let enqueueItem = EnqueueItem(
                task: item.task,
                notificationConfigJsonString: item.notificationConfigJsonString,
                resumeDataAsBase64String: ""
            )
            let acquired = await hq.tryAcquireSlotOrEnqueue(
                item: enqueueItem,
                beforeAdvance: nil
            )
            if !acquired {
                BDPlugin.propertyLock.withLock {
                    _ = BDPlugin.suppressedUrlSessionTaskIdentifiers.insert(urlSessionTask.taskIdentifier)
                }
                return false
            }
        }
        return true
    }

    /// Fallback cleanup if `willBeginDelayedRequest` was skipped for a scheduled regular task.
    static func consumeFallbackIfNeeded(task: Task) {
        guard let item = pop(taskId: task.taskId) else {
            return
        }
        if let configJson = item.notificationConfigJsonString {
            BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[task.taskId] = configJson
            }
        }
    }

    static func cancelScheduled(taskId: String, emitCanceled: Bool) async -> Bool {
        guard let item = pop(taskId: taskId) else {
            return false
        }
        await suppressAndCancelSessionTasks(for: [taskId])
        BDPlugin.removeTempUploadFile(taskId: taskId)
        if emitCanceled {
            emitCanceledForItem(item)
        }
        return true
    }

    static func pauseScheduled(taskId: String) async -> Bool {
        guard let existing = get(taskId: taskId) else {
            return false
        }
        guard !existing.isLogicalTask,
              existing.task.allowPause,
              isDownloadTask(task: existing.task),
              existing.task.post == nil
        else {
            return false
        }
        guard let item = pop(taskId: taskId) else {
            return false
        }
        await suppressAndCancelSessionTasks(for: [taskId])
        _ = processResumeData(task: item.task, resumeData: Data())
        processStatusUpdate(task: item.task, status: .paused)
        os_log("Paused scheduled task with id %@", log: log, type: .info, taskId)
        return true
    }

    static func resetGroup(_ group: String) async -> Int {
        let matching = scheduleLock.withLock { () -> [ScheduledItem] in
            let all = allItemsWithPayload()
            var removed = [ScheduledItem]()
            for item in all where item.task.group == group {
                NativeStore.shared.delete(namespace: .scheduledTasks, key: item.task.taskId)
                removed.append(item)
            }
            return removed
        }
        guard !matching.isEmpty else {
            return 0
        }
        let ids = Set(matching.map { $0.task.taskId })
        await suppressAndCancelSessionTasks(for: ids)
        for item in matching {
            BDPlugin.removeTempUploadFile(taskId: item.task.taskId)
            emitCanceledForItem(item)
        }
        return matching.count
    }

    private static func allItemsWithPayload() -> [ScheduledItem] {
        let rawMap = NativeStore.shared.getAll(namespace: .scheduledTasks)
        let decoder = JSONDecoder()
        return rawMap.compactMap { (_, raw) in
            guard let data = raw.data(using: .utf8) else { return nil }
            return try? decoder.decode(ScheduledItem.self, from: data)
        }
    }

    private static func suppressAndCancelSessionTasks(for taskIds: Set<String>) async {
        UrlSessionDelegate.createUrlSession()
        guard let allTasks = await UrlSessionDelegate.urlSession?.allTasks else { return }
        let matching = allTasks.filter { urlTask in
            if let sentinelId = logicalSentinelTaskId(from: urlTask.taskDescription),
               taskIds.contains(sentinelId) {
                return true
            }
            if let bgdTask = getTaskFrom(urlSessionTask: urlTask),
               taskIds.contains(bgdTask.taskId) {
                return true
            }
            return false
        }
        if !matching.isEmpty {
            BDPlugin.propertyLock.withLock {
                for urlTask in matching {
                    BDPlugin.suppressedUrlSessionTaskIdentifiers.insert(urlTask.taskIdentifier)
                }
            }
            for urlTask in matching {
                urlTask.cancel()
            }
        }
    }

    private static func emitCanceledForItem(_ item: ScheduledItem) {
        processStatusUpdate(task: item.task, status: .canceled)
        let configString = item.notificationConfigJsonString
            ?? BDPlugin.propertyLock.withLock { BDPlugin.notificationConfigJsonStrings[item.task.taskId] }
        let config = configString.flatMap { notificationConfigFrom(jsonString: $0) }
        updateNotification(task: item.task, notificationType: .canceled, notificationConfig: config)
        BDPlugin.propertyLock.withLock {
            _ = BDPlugin.notificationConfigJsonStrings.removeValue(forKey: item.task.taskId)
        }
    }

    private static func emitScheduledFailure(item: ScheduledItem, exception: TaskException) {
        BDPlugin.removeTempUploadFile(taskId: item.task.taskId)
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
        BDPlugin.propertyLock.withLock {
            _ = BDPlugin.notificationConfigJsonStrings.removeValue(forKey: item.task.taskId)
        }
    }
}
