//
//  NativeDependent.swift
//  background_downloader
//
//  Created for TaskOptions.startAfterTaskIds & startAfterRequires on iOS.
//

import Foundation
import os.log

/// Persisted payload describing a task waiting for prerequisite task IDs to finish.
struct DependentItem: Codable {
    let task: Task
    let rawTaskJsonString: String
    let notificationConfigJsonString: String?
    var remainingDependencyIds: [String]
    let startAfterRequires: Int?
    let createdAtMs: Int64
    var matchedAny: Bool

    enum CodingKeys: String, CodingKey {
        case task
        case rawTaskJsonString
        case notificationConfigJsonString
        case remainingDependencyIds
        case startAfterRequires
        case createdAtMs
        case matchedAny
    }

    init(
        task: Task,
        rawTaskJsonString: String,
        notificationConfigJsonString: String?,
        remainingDependencyIds: [String],
        startAfterRequires: Int?,
        createdAtMs: Int64,
        matchedAny: Bool = false
    ) {
        self.task = task
        self.rawTaskJsonString = rawTaskJsonString
        self.notificationConfigJsonString = notificationConfigJsonString
        self.remainingDependencyIds = remainingDependencyIds
        self.startAfterRequires = startAfterRequires
        self.createdAtMs = createdAtMs
        self.matchedAny = matchedAny
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(Task.self, forKey: .task)
        rawTaskJsonString = try container.decode(String.self, forKey: .rawTaskJsonString)
        notificationConfigJsonString = try container.decodeIfPresent(String.self, forKey: .notificationConfigJsonString)
        remainingDependencyIds = try container.decode([String].self, forKey: .remainingDependencyIds)
        startAfterRequires = try container.decodeIfPresent(Int.self, forKey: .startAfterRequires)
        createdAtMs = try container.decode(Int64.self, forKey: .createdAtMs)
        matchedAny = try container.decodeIfPresent(Bool.self, forKey: .matchedAny) ?? false
    }
}

/// Persisted record of a recently finished task's final status (within 10s window).
struct RecentCompletion: Codable {
    let taskId: String
    let statusRawValue: Int
    let finishedAtMs: Int64
}

enum EnqueueDependencyDecision {
    case startImmediately
    case wait([String], Bool)
    case discard
}

/// Manages dependency waiting, 10-second recent-completion matching, 24-hour modulo-100
/// expiration purging, and completion-triggered handoff on iOS.
enum NativeDependent {
    static let recentCompletionWindowMs: Int64 = 10_000
    static let expirationWindowMs: Int64 = 24 * 60 * 60 * 1000
    static let purgeEveryNAccesses: Int = 100

    private static let depLock = NSLock()
    private static var accessCount: Int = 0

    private static func isAnyMatchMode(status: TaskStatus?) -> Bool {
        guard let status else { return false }
        return status != .complete
    }

    private static func isAnyMatchMode(rawValue: Int?) -> Bool {
        guard let rawValue, let status = TaskStatus(rawValue: rawValue) else {
            return false
        }
        return status != .complete
    }

    private static func currentTimeMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    static func get(taskId: String) -> DependentItem? {
        depLock.withLock {
            decodeItem(NativeStore.shared.get(namespace: .dependentTasks, key: taskId))
        }
    }

    static func has(taskId: String) -> Bool {
        depLock.withLock {
            NativeStore.shared.get(namespace: .dependentTasks, key: taskId) != nil
        }
    }

    static func allTaskIds() -> Set<String> {
        depLock.withLock {
            NativeStore.shared.keys(namespace: .dependentTasks)
        }
    }

    static func allTaskJsonStrings(group: String? = nil) -> [String] {
        maybePurgeExpired()
        let items = depLock.withLock { allItemsLocked() }
        return items
            .filter { group == nil || $0.task.group == group }
            .compactMap { item in
                item.rawTaskJsonString.isEmpty ? jsonStringFor(task: item.task) : item.rawTaskJsonString
            }
    }

    static func taskJsonString(forId taskId: String) -> String? {
        maybePurgeExpired()
        guard let item = get(taskId: taskId) else {
            return nil
        }
        return item.rawTaskJsonString.isEmpty ? jsonStringFor(task: item.task) : item.rawTaskJsonString
    }

    static func taskForId(_ taskId: String) -> Task? {
        maybePurgeExpired()
        return get(taskId: taskId)?.task
    }

    /// Evaluates [task.options?.startAfterTaskIds] against active tasks and the 10-second
    /// recent-completions cache.
    static func evaluateDependencies(task: Task, nowMs: Int64 = currentTimeMs()) async -> EnqueueDependencyDecision {
        maybePurgeExpired(nowMs: nowMs)
        guard let rawDeps = task.options?.startAfterTaskIds, !rawDeps.isEmpty else {
            return .startImmediately
        }
        var seen = Set<String>()
        let deps = rawDeps.filter { !$0.isEmpty && seen.insert($0).inserted }
        if deps.isEmpty {
            return .startImmediately
        }

        let requiredStatus: TaskStatus?
        if let rawReq = task.options?.startAfterRequires {
            guard let status = TaskStatus(rawValue: rawReq), isFinalState(status: status) else {
                os_log("Invalid startAfterRequires %d for taskId %@", log: log, type: .info, rawReq, task.taskId)
                return .discard
            }
            requiredStatus = status
        } else {
            requiredStatus = nil
        }

        let cycleDetected = depLock.withLock {
            hasCycleLocked(taskId: task.taskId, dependencyIds: deps)
        }
        if cycleDetected {
            os_log("Dependency cycle detected for taskId %@", log: log, type: .info, task.taskId)
            return .discard
        }

        let anyMatchMode = isAnyMatchMode(status: requiredStatus)
        var matchedAny = false
        var remaining = [String]()
        for depId in deps {
            if await isTaskActive(taskId: depId) {
                remaining.append(depId)
                continue
            }
            if let recentStatus = recentCompletionStatus(taskId: depId, nowMs: nowMs) {
                if anyMatchMode {
                    if recentStatus == requiredStatus {
                        matchedAny = true
                    }
                } else if let requiredStatus, recentStatus != requiredStatus {
                    os_log(
                        "Prerequisite %@ finished with %d (required %d); discarding taskId %@",
                        log: log,
                        type: .info,
                        depId,
                        recentStatus.rawValue,
                        requiredStatus.rawValue,
                        task.taskId
                    )
                    return .discard
                }
                // Satisfied within 10s window
                continue
            }
            os_log(
                "Prerequisite %@ for taskId %@ is neither active nor recently finished; discarding",
                log: log,
                type: .info,
                depId,
                task.taskId
            )
            return .discard
        }
        if remaining.isEmpty {
            if anyMatchMode && !matchedAny {
                return .discard
            }
            return .startImmediately
        }
        return .wait(remaining, matchedAny)
    }

    /// Validates and persists [task] in `dependent_tasks`, emitting `TaskStatus.enqueued`.
    static func enqueueDependent(
        task: Task,
        rawTaskJsonString: String,
        notificationConfigJsonString: String?,
        remainingIds: [String],
        initialMatchedAny: Bool = false,
        nowMs: Int64 = currentTimeMs()
    ) async -> Bool {
        if isLogicalTask(task: task) {
            guard let protocolName = task.protocolName,
                  !protocolName.isEmpty,
                  LogicalTaskManager.shared.hasHandler(for: protocolName)
            else {
                os_log(
                    "Cannot enqueue dependent LogicalTask %@: missing protocol or unregistered handler",
                    log: log,
                    type: .error,
                    task.taskId
                )
                return false
            }
        } else if validateUrl(task) == nil {
            os_log("Invalid url for dependent task %@: %@", log: log, type: .info, task.taskId, task.url)
            return false
        }

        let item = DependentItem(
            task: task,
            rawTaskJsonString: rawTaskJsonString,
            notificationConfigJsonString: notificationConfigJsonString,
            remainingDependencyIds: remainingIds,
            startAfterRequires: task.options?.startAfterRequires,
            createdAtMs: nowMs,
            matchedAny: initialMatchedAny
        )
        guard let itemData = try? JSONEncoder().encode(item),
              let itemJson = String(data: itemData, encoding: .utf8)
        else {
            os_log("NativeDependent: failed to serialize dependent item for %@", log: log, type: .error, task.taskId)
            return false
        }

        // Re-check under depLock whether any prerequisite finished during async isTaskActive checks
        enum ReconcileOutcome {
            case wait
            case launchNow(DependentItem)
            case discardMismatch
        }
        let outcome = depLock.withLock { () -> ReconcileOutcome in
            var mutableItem = item
            let anyMatchMode = isAnyMatchMode(rawValue: mutableItem.startAfterRequires)
            var stillRemaining = [String]()
            for depId in mutableItem.remainingDependencyIds {
                if let recentStatus = recentCompletionStatusLocked(taskId: depId, nowMs: nowMs) {
                    if anyMatchMode {
                        if let reqRaw = mutableItem.startAfterRequires, reqRaw == recentStatus.rawValue {
                            mutableItem.matchedAny = true
                        }
                    } else if let reqRaw = mutableItem.startAfterRequires, reqRaw != recentStatus.rawValue {
                        return .discardMismatch
                    }
                } else {
                    stillRemaining.append(depId)
                }
            }
            if stillRemaining.isEmpty {
                if anyMatchMode && !mutableItem.matchedAny {
                    return .discardMismatch
                }
                return .launchNow(mutableItem)
            }
            mutableItem.remainingDependencyIds = stillRemaining
            let finalJson: String
            if stillRemaining.count != item.remainingDependencyIds.count || mutableItem.matchedAny != item.matchedAny,
               let updatedData = try? JSONEncoder().encode(mutableItem),
               let updatedJson = String(data: updatedData, encoding: .utf8) {
                finalJson = updatedJson
            } else {
                finalJson = itemJson
            }
            NativeStore.shared.put(namespace: .dependentTasks, key: task.taskId, payload: finalJson)
            return .wait
        }

        switch outcome {
        case .discardMismatch:
            return false
        case .launchNow(let readyItem):
            await launchDependentItem(readyItem, skipEnqueuedStatusUpdate: false)
            return true
        case .wait:
            if let notificationConfigJsonString {
                BDPlugin.propertyLock.withLock {
                    BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
                }
            }
            processStatusUpdate(task: task, status: .enqueued)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
            return true
        }
    }

    /// Records final status for [taskId] in the 10-second recent-completions store and
    /// releases or cancels any waiting dependent tasks.
    static func onTaskFinalStatus(taskId: String, status: TaskStatus, nowMs: Int64 = currentTimeMs()) {
        guard isFinalState(status: status) else {
            return
        }
        var toCancel = [DependentItem]()
        var toLaunch = [DependentItem]()
        var toPurge = [DependentItem]()

        depLock.withLock {
            recordRecentCompletionLocked(taskId: taskId, status: status, nowMs: nowMs)
            accessCount += 1
            if accessCount % purgeEveryNAccesses == 0 {
                toPurge = popExpiredLocked(nowMs: nowMs)
            }
            let items = allItemsLocked()
            for var item in items where item.remainingDependencyIds.contains(taskId) {
                if isAnyMatchMode(rawValue: item.startAfterRequires) {
                    if let requiredRaw = item.startAfterRequires, requiredRaw == status.rawValue {
                        item.matchedAny = true
                    }
                    item.remainingDependencyIds.removeAll { $0 == taskId }
                    if item.remainingDependencyIds.isEmpty {
                        NativeStore.shared.delete(namespace: .dependentTasks, key: item.task.taskId)
                        if item.matchedAny {
                            toLaunch.append(item)
                        } else {
                            toCancel.append(item)
                        }
                    } else if let data = try? JSONEncoder().encode(item),
                              let json = String(data: data, encoding: .utf8) {
                        NativeStore.shared.put(namespace: .dependentTasks, key: item.task.taskId, payload: json)
                    }
                    continue
                }
                if let requiredRaw = item.startAfterRequires, requiredRaw != status.rawValue {
                    NativeStore.shared.delete(namespace: .dependentTasks, key: item.task.taskId)
                    toCancel.append(item)
                    continue
                }
                item.remainingDependencyIds.removeAll { $0 == taskId }
                if item.remainingDependencyIds.isEmpty {
                    NativeStore.shared.delete(namespace: .dependentTasks, key: item.task.taskId)
                    toLaunch.append(item)
                } else if let data = try? JSONEncoder().encode(item),
                          let json = String(data: data, encoding: .utf8) {
                    NativeStore.shared.put(namespace: .dependentTasks, key: item.task.taskId, payload: json)
                }
            }
        }

        for purged in toPurge {
            emitCanceledForItem(purged)
        }
        if toCancel.isEmpty && toLaunch.isEmpty {
            return
        }
        UrlSessionDelegate.enterPendingBackgroundCallback()
        _Concurrency.Task {
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            for item in toCancel {
                emitCanceledForItem(item)
            }
            for item in toLaunch {
                await launchDependentItem(item)
            }
        }
    }

    static func cancelDependent(taskId: String, emitCanceled: Bool) -> Bool {
        let popped = depLock.withLock {
            decodeItem(NativeStore.shared.pop(namespace: .dependentTasks, key: taskId))
        }
        guard let item = popped else {
            return false
        }
        if emitCanceled {
            emitCanceledForItem(item)
        }
        return true
    }

    static func pauseDependent(taskId: String) -> Bool {
        let popped = depLock.withLock { () -> DependentItem? in
            guard let existing = decodeItem(NativeStore.shared.get(namespace: .dependentTasks, key: taskId)),
                  !isLogicalTask(task: existing.task),
                  existing.task.allowPause,
                  isDownloadTask(task: existing.task),
                  existing.task.post == nil
            else {
                return nil
            }
            return decodeItem(NativeStore.shared.pop(namespace: .dependentTasks, key: taskId))
        }
        guard let item = popped else {
            return false
        }
        _ = processResumeData(task: item.task, resumeData: Data())
        processStatusUpdate(task: item.task, status: .paused)
        os_log("Paused dependent task with id %@", log: log, type: .info, taskId)
        return true
    }

    static func resetGroup(_ group: String) -> Int {
        let removed = depLock.withLock { () -> [DependentItem] in
            let all = allItemsLocked()
            var matching = [DependentItem]()
            for item in all where item.task.group == group {
                NativeStore.shared.delete(namespace: .dependentTasks, key: item.task.taskId)
                matching.append(item)
            }
            return matching
        }
        for item in removed {
            emitCanceledForItem(item)
        }
        return removed.count
    }

    // MARK: - Helpers

    private static func maybePurgeExpired(nowMs: Int64 = currentTimeMs()) {
        let purged = depLock.withLock { () -> [DependentItem] in
            accessCount += 1
            guard accessCount % purgeEveryNAccesses == 0 else {
                return []
            }
            return popExpiredLocked(nowMs: nowMs)
        }
        for item in purged {
            emitCanceledForItem(item)
        }
    }

    private static func popExpiredLocked(nowMs: Int64) -> [DependentItem] {
        var expired = [DependentItem]()
        for item in allItemsLocked() where nowMs - item.createdAtMs >= expirationWindowMs {
            NativeStore.shared.delete(namespace: .dependentTasks, key: item.task.taskId)
            expired.append(item)
        }
        return expired
    }

    private static func recordRecentCompletionLocked(taskId: String, status: TaskStatus, nowMs: Int64) {
        let entry = RecentCompletion(taskId: taskId, statusRawValue: status.rawValue, finishedAtMs: nowMs)
        if let data = try? JSONEncoder().encode(entry),
           let json = String(data: data, encoding: .utf8) {
            NativeStore.shared.put(namespace: .recentCompletions, key: taskId, payload: json)
        }
        let decoder = JSONDecoder()
        for (key, raw) in NativeStore.shared.getAll(namespace: .recentCompletions) {
            guard let data = raw.data(using: .utf8),
                  let existing = try? decoder.decode(RecentCompletion.self, from: data)
            else {
                NativeStore.shared.delete(namespace: .recentCompletions, key: key)
                continue
            }
            if nowMs - existing.finishedAtMs > recentCompletionWindowMs {
                NativeStore.shared.delete(namespace: .recentCompletions, key: key)
            }
        }
    }

    private static func recentCompletionStatus(taskId: String, nowMs: Int64) -> TaskStatus? {
        depLock.withLock {
            recentCompletionStatusLocked(taskId: taskId, nowMs: nowMs)
        }
    }

    private static func recentCompletionStatusLocked(taskId: String, nowMs: Int64) -> TaskStatus? {
        guard let raw = NativeStore.shared.get(namespace: .recentCompletions, key: taskId),
              let data = raw.data(using: .utf8),
              let entry = try? JSONDecoder().decode(RecentCompletion.self, from: data)
        else {
            return nil
        }
        if nowMs - entry.finishedAtMs > recentCompletionWindowMs {
            NativeStore.shared.delete(namespace: .recentCompletions, key: taskId)
            return nil
        }
        return TaskStatus(rawValue: entry.statusRawValue)
    }

    private static func isTaskActive(taskId: String) async -> Bool {
        if LogicalTaskManager.shared.hasTask(taskId: taskId) { return true }
        if has(taskId: taskId) { return true }
        if NativeScheduled.has(taskId: taskId) { return true }
        if NativeRetry.has(taskId: taskId) { return true }
        if await BDPlugin.currentHoldingQueue()?.taskForId(taskId) != nil { return true }
        if await UrlSessionDelegate.getTaskWithId(taskId: taskId) != nil { return true }
        if ParallelDownloader.getDownload(for: taskId) != nil { return true }
        return false
    }

    private static func hasCycleLocked(taskId: String, dependencyIds: [String]) -> Bool {
        var visited = Set<String>()
        var stack = dependencyIds
        while let current = stack.popLast() {
            if current == taskId {
                return true
            }
            guard visited.insert(current).inserted else { continue }
            if let raw = NativeStore.shared.get(namespace: .dependentTasks, key: current),
               let item = decodeItem(raw) {
                stack.append(contentsOf: item.remainingDependencyIds)
            }
        }
        return false
    }

    private static func launchDependentItem(_ item: DependentItem, skipEnqueuedStatusUpdate: Bool = true) async {
        let taskJson = item.rawTaskJsonString.isEmpty
            ? (jsonStringFor(task: item.task) ?? "")
            : item.rawTaskJsonString
        if let earliestDate = NativeScheduled.shouldSchedule(task: item.task) {
            let ok = await NativeScheduled.schedule(
                task: item.task,
                rawTaskJsonString: taskJson,
                notificationConfigJsonString: item.notificationConfigJsonString,
                earliestStartDate: earliestDate,
                skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
            )
            if !ok {
                emitLaunchFailure(item: item)
            }
            return
        }
        if isLogicalTask(task: item.task) {
            let ok = await LogicalTaskManager.shared.enqueue(
                taskJsonString: taskJson,
                notificationConfigJsonString: item.notificationConfigJsonString,
                skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
            )
            if !ok {
                emitLaunchFailure(item: item)
            }
            return
        }
        if let hq = BDPlugin.currentHoldingQueue() {
            await hq.add(
                item: EnqueueItem(
                    task: item.task,
                    notificationConfigJsonString: item.notificationConfigJsonString,
                    resumeDataAsBase64String: ""
                ),
                beforeAdvance: skipEnqueuedStatusUpdate ? nil : {
                    processStatusUpdate(task: item.task, status: .enqueued)
                }
            )
            return
        }
        let ok = await BDPlugin.instance.doEnqueue(
            taskJsonString: taskJson,
            notificationConfigJsonString: item.notificationConfigJsonString,
            resumeDataAsBase64String: "",
            skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
        )
        if !ok {
            emitLaunchFailure(item: item)
        }
    }

    private static func decodeItem(_ raw: String?) -> DependentItem? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DependentItem.self, from: data)
    }

    private static func allItemsLocked() -> [DependentItem] {
        let rawMap = NativeStore.shared.getAll(namespace: .dependentTasks)
        let decoder = JSONDecoder()
        return rawMap.compactMap { (_, raw) in
            guard let data = raw.data(using: .utf8) else { return nil }
            return try? decoder.decode(DependentItem.self, from: data)
        }
    }

    private static func emitCanceledForItem(_ item: DependentItem) {
        processStatusUpdate(task: item.task, status: .canceled)
        let configString = item.notificationConfigJsonString
            ?? BDPlugin.propertyLock.withLock { BDPlugin.notificationConfigJsonStrings[item.task.taskId] }
        let config = configString.flatMap { notificationConfigFrom(jsonString: $0) }
        updateNotification(task: item.task, notificationType: .canceled, notificationConfig: config)
        BDPlugin.propertyLock.withLock {
            _ = BDPlugin.notificationConfigJsonStrings.removeValue(forKey: item.task.taskId)
        }
    }

    private static func emitLaunchFailure(item: DependentItem) {
        let exception = TaskException(
            type: .general,
            httpResponseCode: -1,
            description: "Could not start dependent taskId \(item.task.taskId)"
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
        BDPlugin.propertyLock.withLock {
            _ = BDPlugin.notificationConfigJsonStrings.removeValue(forKey: item.task.taskId)
        }
    }
}
