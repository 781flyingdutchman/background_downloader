//
//  TaskCoordinator.swift
//  background_downloader
//
//  Single native orchestration owner on iOS consolidating HoldingQueue,
//  NativeRetry, NativeScheduled, NativeDependent, WiFi reconciliation,
//  per-task transient state, and URLSession task description codec.
//

import Foundation
import UserNotifications
import os.log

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
        if let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) {
            unarchiver.requiresSecureCoding = false
            if let dict = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? [String: Any],
               let bytes = dict["NSURLSessionResumeBytesReceived"] as? NSNumber {
                return bytes.int64Value
            }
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

// MARK: - SlotScheduler (Pure)

struct HoldingQueueConfig: Equatable {
    var isActive: Bool
    var maxConcurrent: Int
    var maxConcurrentByHost: Int
    var maxConcurrentByGroup: Int

    static let inactive = HoldingQueueConfig(
        isActive: false,
        maxConcurrent: 1_000_000,
        maxConcurrentByHost: 1_000_000,
        maxConcurrentByGroup: 1_000_000
    )

    static func loadFromUserDefaults(_ defaults: UserDefaults = .standard) -> HoldingQueueConfig {
        guard defaults.bool(forKey: BDPlugin.keyConfigHoldingQueueActive) else {
            return .inactive
        }
        return HoldingQueueConfig(
            isActive: true,
            maxConcurrent: defaults.object(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent) as? Int ?? 1_000_000,
            maxConcurrentByHost: defaults.object(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost) as? Int ?? 1_000_000,
            maxConcurrentByGroup: defaults.object(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup) as? Int ?? 1_000_000
        )
    }

    func saveToUserDefaults(_ defaults: UserDefaults = .standard) {
        if isActive {
            defaults.set(true, forKey: BDPlugin.keyConfigHoldingQueueActive)
            defaults.set(maxConcurrent, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent)
            defaults.set(maxConcurrentByHost, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
            defaults.set(maxConcurrentByGroup, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
        } else {
            defaults.set(false, forKey: BDPlugin.keyConfigHoldingQueueActive)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
        }
    }
}

enum SlotScheduler {
    /// Selects task IDs from [queued] (assumed pre-sorted by priority ASC, creationTime ASC, taskId ASC)
    /// that fit within [config] capacity given currently [running] tasks.
    static func selectNextToStart(
        config: HoldingQueueConfig,
        queued: [QueuedTaskMeta],
        running: [StoredTaskRow]
    ) -> [String] {
        guard !queued.isEmpty else { return [] }
        if !config.isActive {
            return queued.map { $0.taskId }
        }
        var total = 0
        var byHost = [String: Int]()
        var byGroup = [String: Int]()
        var runningIds = Set<String>()
        for row in running where row.parentTaskId == nil && row.taskType != "LogicalTask" {
            runningIds.insert(row.taskId)
            total += 1
            byHost[row.host, default: 0] += 1
            byGroup[row.group, default: 0] += 1
        }
        if total >= config.maxConcurrent {
            return []
        }
        var selected = [String]()
        for item in queued {
            if total >= config.maxConcurrent {
                break
            }
            if runningIds.contains(item.taskId) {
                continue
            }
            if byHost[item.host, default: 0] < config.maxConcurrentByHost &&
                byGroup[item.group, default: 0] < config.maxConcurrentByGroup {
                selected.append(item.taskId)
                runningIds.insert(item.taskId)
                total += 1
                byHost[item.host, default: 0] += 1
                byGroup[item.group, default: 0] += 1
            }
        }
        return selected
    }

    static func canStartImmediately(
        config: HoldingQueueConfig,
        host: String,
        group: String,
        queuedCount: Int,
        running: [StoredTaskRow]
    ) -> Bool {
        guard config.isActive else { return true }
        guard queuedCount == 0 else { return false }
        var total = 0
        var hostCount = 0
        var groupCount = 0
        for row in running where row.parentTaskId == nil && row.taskType != "LogicalTask" {
            total += 1
            if row.host == host {
                hostCount += 1
            }
            if row.group == group {
                groupCount += 1
            }
        }
        return total < config.maxConcurrent &&
            hostCount < config.maxConcurrentByHost &&
            groupCount < config.maxConcurrentByGroup
    }
}

// MARK: - DependencyEvaluator

enum EnqueueDependencyDecision: Equatable {
    case startImmediately
    case wait([String], Bool)
    case discard
}

struct DependencyResolutionResult {
    let toLaunch: [StoredTaskRow]
    let toCancel: [StoredTaskRow]
    let expired: [StoredTaskRow]
}

final class DependencyEvaluator {
    static let recentCompletionWindowMs: Int64 = 10_000
    static let expirationWindowMs: Int64 = 24 * 60 * 60 * 1000
    static let purgeEveryNAccesses: Int = 100

    private let taskStore: TaskStore
    private let lock = NSLock()
    private var accessCount = 0

    init(taskStore: TaskStore) {
        self.taskStore = taskStore
    }

    static func isAnyMatchMode(status: TaskStatus?) -> Bool {
        guard let status else { return false }
        return status != .complete
    }

    static func isAnyMatchMode(rawValue: Int?) -> Bool {
        guard let rawValue, let status = TaskStatus(rawValue: rawValue) else {
            return false
        }
        return status != .complete
    }

    func evaluateDependencies(
        task: Task,
        nowMs: Int64,
        externalActiveCheck: (String) -> Bool
    ) -> EnqueueDependencyDecision {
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

        if taskStore.hasDependencyCycle(taskId: task.taskId, dependsOnIds: deps) {
            os_log("Dependency cycle detected for taskId %@", log: log, type: .info, task.taskId)
            return .discard
        }

        let anyMatchMode = Self.isAnyMatchMode(status: requiredStatus)
        var matchedAny = false
        var remaining = [String]()
        let minRecentMs = nowMs - Self.recentCompletionWindowMs

        for depId in deps {
            if let existing = taskStore.getTask(taskId: depId),
               TaskStoreConstants.activeStates.contains(existing.state) {
                remaining.append(depId)
                continue
            }
            if externalActiveCheck(depId) {
                remaining.append(depId)
                continue
            }
            if let recent = taskStore.getRecentCompletion(taskId: depId, minFinishedAtMs: minRecentMs),
               let recentStatus = TaskStatus(rawValue: recent.statusOrdinal) {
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

    /// Reconciles inside a transaction whether any remaining dependencies finished while async checks ran,
    /// and if still waiting, persists [row] with `state = .dependent` and its `task_dependencies`.
    /// Returns:
    /// - `.wait(remaining, matchedAny)` if persisted as waiting
    /// - `.startImmediately` if all dependencies satisfied cleanly during reconciliation
    /// - `.discard` if a prerequisite finished with a mismatched status
    func commitDependentIfStillWaiting(
        row: StoredTaskRow,
        remainingIds: [String],
        initialMatchedAny: Bool,
        nowMs: Int64
    ) -> EnqueueDependencyDecision {
        do {
            return try taskStore.inTransaction {
                let anyMatchMode = Self.isAnyMatchMode(rawValue: row.depRequiresStatus)
                var matchedAny = initialMatchedAny
                var stillRemaining = [String]()
                let minRecentMs = nowMs - Self.recentCompletionWindowMs

                for depId in remainingIds {
                    if let recent = taskStore.getRecentCompletion(taskId: depId, minFinishedAtMs: minRecentMs),
                       let recentStatus = TaskStatus(rawValue: recent.statusOrdinal) {
                        if anyMatchMode {
                            if row.depRequiresStatus == recentStatus.rawValue {
                                matchedAny = true
                            }
                        } else if let reqRaw = row.depRequiresStatus, reqRaw != recentStatus.rawValue {
                            return .discard
                        }
                    } else {
                        stillRemaining.append(depId)
                    }
                }

                if stillRemaining.isEmpty {
                    if anyMatchMode && !matchedAny {
                        return .discard
                    }
                    return .startImmediately
                }

                var updatedRow = row
                updatedRow.state = .dependent
                updatedRow.depMatchedAny = matchedAny
                updatedRow.updatedAtMs = nowMs
                taskStore.upsertTask(updatedRow)
                taskStore.setDependencies(taskId: row.taskId, dependsOnIds: stillRemaining)
                return .wait(stillRemaining, matchedAny)
            }
        } catch {
            os_log("DependencyEvaluator commit error: %@", log: log, type: .error, error.localizedDescription)
            return .discard
        }
    }

    func collectExpiredDependentsIfDue(nowMs: Int64) -> [StoredTaskRow] {
        let shouldPurge: Bool = lock.withLock {
            accessCount += 1
            return accessCount % Self.purgeEveryNAccesses == 0
        }
        guard shouldPurge else { return [] }
        return popExpiredDependents(nowMs: nowMs)
    }

    func popExpiredDependents(nowMs: Int64) -> [StoredTaskRow] {
        do {
            return try taskStore.inTransaction {
                let expiredIds = taskStore.queryTasks(states: [.dependent], includeChildren: true)
                    .filter { nowMs - $0.createdAtMs >= Self.expirationWindowMs }
                    .map { $0.taskId }
                guard !expiredIds.isEmpty else { return [] }
                return taskStore.deleteTasksByIds(expiredIds, states: [.dependent])
            }
        } catch {
            os_log("DependencyEvaluator popExpired error: %@", log: log, type: .error, error.localizedDescription)
            return []
        }
    }

    func onTaskFinalStatus(taskId: String, status: TaskStatus, nowMs: Int64) -> DependencyResolutionResult {
        guard isFinalState(status: status) else {
            return DependencyResolutionResult(toLaunch: [], toCancel: [], expired: [])
        }
        let shouldPurge: Bool = lock.withLock {
            accessCount += 1
            return accessCount % Self.purgeEveryNAccesses == 0
        }

        do {
            return try taskStore.inTransaction {
                taskStore.putRecentCompletion(
                    RecentCompletionRow(
                        taskId: taskId,
                        statusOrdinal: status.rawValue,
                        finishedAtMs: nowMs
                    )
                )
                taskStore.pruneRecentCompletions(beforeMs: nowMs - Self.recentCompletionWindowMs)

                var expired = [StoredTaskRow]()
                if shouldPurge {
                    let expiredIds = taskStore.queryTasks(states: [.dependent], includeChildren: true)
                        .filter { nowMs - $0.createdAtMs >= Self.expirationWindowMs }
                        .map { $0.taskId }
                    if !expiredIds.isEmpty {
                        expired = taskStore.deleteTasksByIds(expiredIds, states: [.dependent])
                    }
                }

                let dependentIds = taskStore.findDependentTaskIds(dependsOnId: taskId)
                guard !dependentIds.isEmpty else {
                    return DependencyResolutionResult(toLaunch: [], toCancel: [], expired: expired)
                }

                let dependentRows = taskStore.queryTasksByIds(dependentIds)
                var toLaunch = [StoredTaskRow]()
                var toCancel = [StoredTaskRow]()

                for var row in dependentRows where row.state == .dependent {
                    if Self.isAnyMatchMode(rawValue: row.depRequiresStatus) {
                        if let reqRaw = row.depRequiresStatus, reqRaw == status.rawValue {
                            row.depMatchedAny = true
                        }
                        taskStore.removeDependency(taskId: row.taskId, dependsOnId: taskId)
                        let remaining = taskStore.getDependencies(taskId: row.taskId)
                        if remaining.isEmpty {
                            if row.depMatchedAny {
                                var updated = row
                                updated.depMatchedAny = true
                                updated.updatedAtMs = nowMs
                                taskStore.upsertTask(updated)
                                toLaunch.append(updated)
                            } else {
                                if let deleted = taskStore.deleteTask(taskId: row.taskId) {
                                    toCancel.append(deleted)
                                }
                            }
                        } else {
                            row.updatedAtMs = nowMs
                            taskStore.upsertTask(row)
                        }
                        continue
                    }

                    // All-match mode (nil or .complete)
                    if let reqRaw = row.depRequiresStatus, reqRaw != status.rawValue {
                        if let deleted = taskStore.deleteTask(taskId: row.taskId) {
                            toCancel.append(deleted)
                        }
                        continue
                    }

                    taskStore.removeDependency(taskId: row.taskId, dependsOnId: taskId)
                    let remaining = taskStore.getDependencies(taskId: row.taskId)
                    if remaining.isEmpty {
                        toLaunch.append(row)
                    }
                }

                return DependencyResolutionResult(toLaunch: toLaunch, toCancel: toCancel, expired: expired)
            }
        } catch {
            os_log("DependencyEvaluator onTaskFinalStatus error: %@", log: log, type: .error, error.localizedDescription)
            return DependencyResolutionResult(toLaunch: [], toCancel: [], expired: [])
        }
    }
}

// MARK: - ActiveTransferRegistry

struct ActiveTransferState {
    var generation: Int64?
    var hasStarted: Bool = false
    var lastProgressUpdateTime: TimeInterval = 0.0
    var lastProgressValue: Double = 0.0
    var lastTotalBytesDone: Int64 = 0
    var lastNetworkSpeed: Double = -1.0
    var initialResponseDataProcessed: Bool = false
    var remainingBytesToDownload: Int64? = nil
    var contentLengthOverride: Int64? = nil
    var mimeType: String? = nil
    var charSet: String? = nil
    var responseBodyChunks: [Data] = []
    var responseBodyTotalBytes: Int = 0
    var modifiedTask: Task? = nil
    var notificationConfigJson: String? = nil
}

/// Thread-safe registry for ephemeral in-flight transfer state (replaces 15+ static BDPlugin maps).
final class ActiveTransferRegistry {
    static let shared = ActiveTransferRegistry()

    private let lock = NSLock()
    private var states = [String: ActiveTransferState]()
    private var canResumeByTaskId = [String: Bool]()
    private var canResumeWaiters = [String: [CheckedContinuation<Bool, Never>]]()
    private var uploaderBySessionTaskId = [Int: Uploader]()
    private var sessionTaskCompletionCallbacks = [Int: [() -> Void]]()

    private func state(for taskId: String, generation: Int64?) -> ActiveTransferState {
        if let existing = states[taskId], existing.generation == generation {
            return existing
        }
        return ActiveTransferState(generation: generation)
    }

    func withState<T>(
        taskId: String,
        generation: Int64?,
        _ body: (inout ActiveTransferState) -> T
    ) -> T {
        lock.withLock {
            var current = state(for: taskId, generation: generation)
            let result = body(&current)
            states[taskId] = current
            return result
        }
    }

    func readState<T>(
        taskId: String,
        generation: Int64?,
        _ body: (ActiveTransferState?) -> T
    ) -> T {
        lock.withLock {
            let current = states[taskId]
            if let current, current.generation == generation {
                return body(current)
            }
            return body(nil)
        }
    }

    func resetProgressOnly(taskId: String, generation: Int64?) {
        lock.withLock {
            guard var current = states[taskId], current.generation == generation else { return }
            current.hasStarted = false
            current.lastProgressUpdateTime = 0.0
            current.lastProgressValue = 0.0
            current.lastTotalBytesDone = 0
            current.lastNetworkSpeed = -1.0
            current.initialResponseDataProcessed = false
            states[taskId] = current
        }
    }

    func removeState(taskId: String, expectedGeneration: Int64? = nil) {
        lock.withLock {
            if let expectedGeneration, let current = states[taskId], current.generation != expectedGeneration {
                return
            }
            states.removeValue(forKey: taskId)
        }
    }

    func clearAllStates() {
        lock.withLock {
            states.removeAll()
        }
    }

    func modifiedTask(taskId: String, generation: Int64?) -> Task? {
        lock.withLock {
            guard let current = states[taskId], current.generation == generation else { return nil }
            return current.modifiedTask
        }
    }

    func setModifiedTask(_ task: Task, generation: Int64?) {
        withState(taskId: task.taskId, generation: generation) { state in
            state.modifiedTask = task
        }
    }

    func hasStarted(taskId: String, generation: Int64?) -> Bool {
        readState(taskId: taskId, generation: generation) { $0?.hasStarted == true }
    }

    /// Atomically checks whether this `(taskId, generation)` has started; if not, marks `hasStarted = true`
    /// and returns `true`.
    func markStartedIfNeeded(taskId: String, generation: Int64?) -> Bool {
        withState(taskId: taskId, generation: generation) { state in
            if state.hasStarted {
                return false
            }
            state.hasStarted = true
            return true
        }
    }

    func totalRemainingBytesToDownload() -> Int64 {
        lock.withLock {
            states.values.reduce(0) { $0 + ($1.remainingBytesToDownload ?? 0) }
        }
    }

    func setMimeType(_ mimeType: String?, charSet: String?, taskId: String, generation: Int64?) {
        withState(taskId: taskId, generation: generation) { state in
            state.mimeType = mimeType
            state.charSet = charSet
        }
    }

    func takeMimeAndCharSet(taskId: String, generation: Int64?) -> (String?, String?) {
        withState(taskId: taskId, generation: generation) { state in
            let pair = (state.mimeType, state.charSet)
            state.mimeType = nil
            state.charSet = nil
            return pair
        }
    }

    func mimeAndCharSet(taskId: String, generation: Int64?) -> (String?, String?) {
        readState(taskId: taskId, generation: generation) { ($0?.mimeType, $0?.charSet) }
    }

    func appendResponseBodyData(taskId: String, generation: Int64?, data: Data, maxBytes: Int) {
        withState(taskId: taskId, generation: generation) { state in
            let remaining = maxBytes - state.responseBodyTotalBytes
            guard remaining > 0 else { return }
            if data.count <= remaining {
                state.responseBodyChunks.append(data)
                state.responseBodyTotalBytes += data.count
            } else {
                state.responseBodyChunks.append(data.prefix(remaining))
                state.responseBodyTotalBytes += remaining
            }
        }
    }

    func takeResponseBodyString(taskId: String, generation: Int64?) -> String? {
        withState(taskId: taskId, generation: generation) { state in
            guard !state.responseBodyChunks.isEmpty else { return nil }
            var allData = Data()
            for chunk in state.responseBodyChunks {
                allData.append(chunk)
            }
            state.responseBodyChunks.removeAll()
            state.responseBodyTotalBytes = 0
            return String(decoding: allData, as: UTF8.self)
        }
    }

    func setCanResume(taskId: String, canResume: Bool) {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            canResumeByTaskId[taskId] = canResume
            return canResumeWaiters.removeValue(forKey: taskId) ?? []
        }
        for waiter in waiters {
            waiter.resume(returning: canResume)
        }
    }

    func getCanResume(taskId: String) -> Bool? {
        lock.withLock { canResumeByTaskId[taskId] }
    }

    func clearCanResume(taskId: String, completeWaitersWith value: Bool) {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            canResumeByTaskId.removeValue(forKey: taskId)
            return canResumeWaiters.removeValue(forKey: taskId) ?? []
        }
        for waiter in waiters {
            waiter.resume(returning: value)
        }
    }

    func awaitCanResumeWaiter(
        taskId: String,
        precheck: () -> Bool?,
        afterRegister: @escaping () async -> Void
    ) async -> Bool {
        return await withCheckedContinuation { continuation in
            let immediate: Bool? = lock.withLock {
                if let existing = canResumeByTaskId[taskId] {
                    return existing
                }
                if let direct = precheck() {
                    return direct
                }
                canResumeWaiters[taskId, default: []].append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return
            }
            _Concurrency.Task {
                await afterRegister()
            }
        }
    }

    func registerUploader(_ uploader: Uploader, forSessionTaskId taskId: Int) {
        lock.withLock {
            uploaderBySessionTaskId[taskId] = uploader
        }
    }

    func takeUploader(forSessionTaskId taskId: Int) -> Uploader? {
        lock.withLock {
            uploaderBySessionTaskId.removeValue(forKey: taskId)
        }
    }

    func notifySessionTaskCompleted(taskIdentifier: Int) {
        let callbacks: [() -> Void] = lock.withLock {
            sessionTaskCompletionCallbacks.removeValue(forKey: taskIdentifier) ?? []
        }
        for callback in callbacks {
            callback()
        }
    }

    /// Registers a completion callback under [taskIdentifier], invokes [cancelAction], and waits until
    /// either `notifySessionTaskCompleted(taskIdentifier:)` fires or [timeoutSeconds] elapses.
    func cancelAndWaitForSessionTaskCompletion(
        taskIdentifier: Int,
        timeoutSeconds: TimeInterval,
        cancelAction: () -> Void
    ) async {
        let waitLock = NSLock()
        var completed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finishOnce: () -> Void = {
                let shouldResume = waitLock.withLock { () -> Bool in
                    if completed { return false }
                    completed = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000.0)
            let timeoutTask = _Concurrency.Task.detached { [weak self] in
                try? await _Concurrency.Task.sleep(nanoseconds: timeoutNs)
                _ = self?.lock.withLock {
                    self?.sessionTaskCompletionCallbacks.removeValue(forKey: taskIdentifier)
                }
                finishOnce()
            }

            let onDone: () -> Void = {
                timeoutTask.cancel()
                finishOnce()
            }

            lock.withLock {
                sessionTaskCompletionCallbacks[taskIdentifier, default: []].append(onDone)
            }
            cancelAction()
        }
    }
}

// MARK: - TaskDescriptionCodec

enum ParsedTaskDescription: Equatable {
    case v2(taskId: String, generation: Int64, isSentinel: Bool)
    case legacySentinel(taskId: String)
    case legacyTask(task: Task, notificationConfigJson: String?)
}

struct ResolvedSessionTask {
    let task: Task
    let generation: Int64?
    let notificationConfigJson: String?
    let isSentinel: Bool
    let isLegacy: Bool
    let row: StoredTaskRow?
}

enum TaskDescriptionCodec {
    static let v2Prefix = "bd2:"
    static let v2SentinelPrefix = "bd2:sentinel:"
    static let legacySentinelPrefix = "__bd_logical_schedule__:"

    static func encode(taskId: String, generation: Int64) -> String {
        "\(v2Prefix)\(generation):\(taskId)"
    }

    static func encodeSentinel(taskId: String, generation: Int64) -> String {
        "\(v2SentinelPrefix)\(generation):\(taskId)"
    }

    static func parse(_ description: String?) -> ParsedTaskDescription? {
        guard let description, !description.isEmpty else {
            return nil
        }
        if description.hasPrefix(v2SentinelPrefix) {
            let remainder = description.dropFirst(v2SentinelPrefix.count)
            guard let colonIndex = remainder.firstIndex(of: ":"),
                  let gen = Int64(remainder[..<colonIndex]) else {
                return nil
            }
            let taskId = String(remainder[remainder.index(after: colonIndex)...])
            guard !taskId.isEmpty else { return nil }
            return .v2(taskId: taskId, generation: gen, isSentinel: true)
        }
        if description.hasPrefix(v2Prefix) {
            let remainder = description.dropFirst(v2Prefix.count)
            guard let colonIndex = remainder.firstIndex(of: ":"),
                  let gen = Int64(remainder[..<colonIndex]) else {
                return nil
            }
            let taskId = String(remainder[remainder.index(after: colonIndex)...])
            guard !taskId.isEmpty else { return nil }
            return .v2(taskId: taskId, generation: gen, isSentinel: false)
        }
        if description.hasPrefix(legacySentinelPrefix) {
            let taskId = String(description.dropFirst(legacySentinelPrefix.count))
            guard !taskId.isEmpty else { return nil }
            return .legacySentinel(taskId: taskId)
        }
        let taskJson: String
        let notifJson: String?
        if description.contains(separatorString) {
            let parts = description.components(separatedBy: separatorString)
            taskJson = parts[0]
            notifJson = parts.count > 1 ? parts[1] : nil
        } else {
            taskJson = description
            notifJson = nil
        }
        guard let task = taskFrom(jsonString: taskJson) else {
            return nil
        }
        return .legacyTask(task: task, notificationConfigJson: notifJson)
    }

    static func resolve(
        urlSessionTask: URLSessionTask,
        taskStore: TaskStore = .shared,
        registry: ActiveTransferRegistry = .shared
    ) -> ResolvedSessionTask? {
        resolve(taskDescription: urlSessionTask.taskDescription, taskStore: taskStore, registry: registry)
    }

    static func resolve(
        taskDescription: String?,
        taskStore: TaskStore = .shared,
        registry: ActiveTransferRegistry = .shared
    ) -> ResolvedSessionTask? {
        guard let parsed = parse(taskDescription) else {
            return nil
        }
        switch parsed {
        case .v2(let taskId, let generation, let isSentinel):
            guard let row = taskStore.getTask(taskId: taskId),
                  row.generation == generation,
                  let decoded = registry.modifiedTask(taskId: taskId, generation: generation) ?? taskFrom(jsonString: row.taskJson) else {
                return nil
            }
            return ResolvedSessionTask(
                task: decoded,
                generation: generation,
                notificationConfigJson: row.notificationConfigJson,
                isSentinel: isSentinel,
                isLegacy: false,
                row: row
            )

        case .legacySentinel(let taskId):
            // Migrated v1 scheduled LogicalTask always starts at generation 1.
            guard let row = taskStore.getTask(taskId: taskId),
                  row.generation == 1,
                  row.state == .scheduled,
                  let decoded = taskFrom(jsonString: row.taskJson) else {
                return nil
            }
            return ResolvedSessionTask(
                task: decoded,
                generation: row.generation,
                notificationConfigJson: row.notificationConfigJson,
                isSentinel: true,
                isLegacy: false,
                row: row
            )

        case .legacyTask(let task, let notificationConfigJson):
            if let row = taskStore.getTask(taskId: task.taskId) {
                // If migrated from v1 scheduled/retrying at generation == 1, adopt the row.
                if row.generation == 1 && (row.state == .retrying || row.state == .scheduled) {
                    let effective = registry.modifiedTask(taskId: task.taskId, generation: row.generation)
                        ?? taskFrom(jsonString: row.taskJson)
                        ?? task
                    return ResolvedSessionTask(
                        task: effective,
                        generation: row.generation,
                        notificationConfigJson: row.notificationConfigJson ?? notificationConfigJson,
                        isSentinel: false,
                        isLegacy: false,
                        row: row
                    )
                }
                // Otherwise a v2 operation owns this taskId; fence out legacy completion.
                return nil
            }
            let effective = registry.modifiedTask(taskId: task.taskId, generation: nil) ?? task
            return ResolvedSessionTask(
                task: effective,
                generation: nil,
                notificationConfigJson: notificationConfigJson,
                isSentinel: false,
                isLegacy: true,
                row: nil
            )
        }
    }
}

// MARK: - TransferDispatching

struct DispatchResult {
    let success: Bool
    let updatedTask: Task?

    init(success: Bool, updatedTask: Task? = nil) {
        self.success = success
        self.updatedTask = updatedTask
    }
}

protocol TransferDispatching {
    func dispatch(
        task: Task,
        generation: Int64,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool
    ) async -> DispatchResult

    func dispatchLogicalSentinel(
        task: Task,
        generation: Int64,
        earliestBeginDate: Date
    ) async -> Bool

    func allSessionTasks() async -> [URLSessionTask]
    func sessionTasks(group: String?) async -> [URLSessionTask]
    func externalActiveCheck(taskId: String) async -> Bool
}

final class URLSessionTransferDispatcher: TransferDispatching {
    private static let fallbackSentinelUrl = URL(string: "https://example.invalid")!

    func dispatch(
        task: Task,
        generation: Int64,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool
    ) async -> DispatchResult {
        UrlSessionDelegate.createUrlSession()
        guard let url = validateUrl(task) else {
            os_log("Invalid url: %@", log: log, type: .info, task.url)
            return DispatchResult(success: false)
        }
        let taskDescription = TaskDescriptionCodec.encode(taskId: task.taskId, generation: generation)
        var baseRequest = URLRequest(url: url)
        baseRequest.httpMethod = task.httpRequestMethod
        for (key, value) in task.headers {
            if !isUploadTask(task: task) ||
                (key.lowercased() != "range" && key.lowercased() != "content-disposition") {
                baseRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        if taskRequiresWiFi(task: task) {
            baseRequest.allowsCellularAccess = false
        }

        if isParallelDownloadTask(task: task) {
            baseRequest.httpMethod = "HEAD"
            let ok = await scheduleParallelDownload(
                task: task,
                taskDescription: taskDescription,
                baseRequest: baseRequest,
                resumeData: resumeDataAsBase64String,
                skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
            )
            return DispatchResult(success: ok)
        }

        if isDownloadTask(task: task) || isDataTask(task: task) {
            let resumeData = resumeDataAsBase64String.isEmpty ? nil : Data(base64Encoded: resumeDataAsBase64String)
            guard let urlSession = UrlSessionDelegate.urlSession else {
                return DispatchResult(success: false)
            }
            var request = baseRequest
            if task.post != nil {
                request.httpBody = (task.post ?? "").data(using: task.postIsBinary == true ? .isoLatin1 : .utf8)
            }
            let urlSessionDownloadTask = resumeData == nil
                ? urlSession.downloadTask(with: request)
                : urlSession.downloadTask(withResumeData: resumeData!)
            urlSessionDownloadTask.taskDescription = taskDescription
            urlSessionDownloadTask.priority = 1 - Float(task.priority) / 10
            if let earliestBeginDate {
                urlSessionDownloadTask.earliestBeginDate = earliestBeginDate
            } else if task.options?.hasBeforeStartCallback() == true ||
                task.options?.hasOnStartCallback() == true ||
                task.options?.auth != nil {
                urlSessionDownloadTask.earliestBeginDate = Date()
            }
            urlSessionDownloadTask.resume()
            return DispatchResult(success: true)
        }

        // UploadTask
        return await dispatchUpload(
            task: task,
            generation: generation,
            taskDescription: taskDescription,
            baseRequest: baseRequest,
            earliestBeginDate: earliestBeginDate
        )
    }

    private func dispatchUpload(
        task: Task,
        generation: Int64,
        taskDescription: String,
        baseRequest: URLRequest,
        earliestBeginDate: Date?
    ) async -> DispatchResult {
        guard let urlSession = UrlSessionDelegate.urlSession else {
            return DispatchResult(success: false)
        }
        var request = baseRequest
        var updatedTask: Task? = nil

        if isBinaryUploadTask(task: task) {
            os_log("Binary file upload", log: log, type: .debug)
            let fileUrl: URL
            let unpackedFilename = unpack(packedString: task.filename)
            var maybeFileUrl = unpackedFilename.uri
            var filename = unpackedFilename.filename
            if maybeFileUrl == nil {
                guard let directory = try? directoryForTask(task: task) else {
                    os_log("Could not find directory for taskId %@", log: log, type: .info, task.taskId)
                    return DispatchResult(success: false)
                }
                fileUrl = directory.appendingPath(task.filename)
            } else {
                maybeFileUrl = decodeToFileUrl(uri: maybeFileUrl!)
                guard let validFileUrl = maybeFileUrl else {
                    os_log("Could not convert uri to file url for taskId %@", log: log, type: .info, task.taskId)
                    return DispatchResult(success: false)
                }
                guard validFileUrl.scheme == "file" else {
                    os_log("File uri must be file scheme %@", log: log, type: .info, task.taskId)
                    return DispatchResult(success: false)
                }
                if filename == nil {
                    let derivedFilename = URL(fileURLWithPath: validFileUrl.path).lastPathComponent
                    let newTask = task.copyWith(filename: pack(filename: derivedFilename, uri: validFileUrl))
                    ActiveTransferRegistry.shared.setModifiedTask(newTask, generation: generation)
                    updatedTask = newTask
                    filename = derivedFilename
                }
                fileUrl = validFileUrl
            }

            let startedBinaryUploadAccess = fileUrl.startAccessingSecurityScopedResource()
            defer {
                if startedBinaryUploadAccess {
                    fileUrl.stopAccessingSecurityScopedResource()
                }
            }
            guard FileManager.default.fileExists(atPath: fileUrl.path) else {
                os_log("Could not find file %@ for taskId %@", log: log, type: .info, fileUrl.path, task.taskId)
                return DispatchResult(success: false)
            }
            let rawMimeType = task.mimeType?.isEmpty == true
                ? getMimeType(fromFilename: fileUrl.path)
                : task.mimeType ?? "application/octet-stream"
            let sanitizedMimeType = sanitizeHeaderValue(rawMimeType)
            let resolvedMimeType = sanitizedMimeType.isEmpty ? "application/octet-stream" : sanitizedMimeType
            request.setValue(resolvedMimeType, forHTTPHeaderField: "Content-Type")
            let taskContentDisposition = task.headers["Content-Disposition"] ?? task.headers["content-disposition"]
            if taskContentDisposition != "" {
                if taskContentDisposition == nil {
                    if let encodedFilename = filename?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                        request.setValue("attachment; filename=\"\(encodedFilename)\"", forHTTPHeaderField: "Content-Disposition")
                    } else {
                        os_log("Could not encode task.fileName %@", log: log, type: .info, task.filename)
                        return DispatchResult(success: false)
                    }
                } else {
                    request.setValue(sanitizeHeaderValue(taskContentDisposition!), forHTTPHeaderField: "Content-Disposition")
                }
            }
            var uploadFileUrl = fileUrl
            if let rangeHeader = task.headers["Range"] {
                let regex = try? NSRegularExpression(pattern: #"bytes=(\d+)-(\d*)"#)
                let range = NSRange(rangeHeader.startIndex..<rangeHeader.endIndex, in: rangeHeader)
                guard let match = regex?.firstMatch(in: rangeHeader, options: [], range: range),
                      let startRange = Range(match.range(at: 1), in: rangeHeader),
                      let start = UInt64(rangeHeader[startRange]) else {
                    os_log("Invalid Range header %@", log: log, type: .info, rangeHeader)
                    return DispatchResult(success: false)
                }
                let fileSize: UInt64
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: fileUrl.path)
                    guard let size = attributes[.size] as? UInt64 else {
                        os_log("Could not get file size", log: log, type: .info)
                        return DispatchResult(success: false)
                    }
                    fileSize = size
                } catch {
                    os_log("Could not get file size", log: log, type: .info)
                    return DispatchResult(success: false)
                }
                let contentLength: UInt64
                if let endRange = Range(match.range(at: 2), in: rangeHeader),
                   let end = UInt64(rangeHeader[endRange]) {
                    guard start <= end && end < fileSize else {
                        os_log("Invalid Range header bounds %@ for file size %llu", log: log, type: .info, rangeHeader, fileSize)
                        return DispatchResult(success: false)
                    }
                    contentLength = end - start + 1
                } else {
                    guard start < fileSize else {
                        os_log("Invalid Range start %@ for file size %llu", log: log, type: .info, rangeHeader, fileSize)
                        return DispatchResult(success: false)
                    }
                    contentLength = fileSize - start
                }
                guard let tempFileUrl = createTempFileWithRange(from: fileUrl, start: start, contentLength: contentLength) else {
                    os_log("Could not create temp file for partial upload", log: log, type: .info)
                    return DispatchResult(success: false)
                }
                BDPlugin.registerTempUploadFile(taskId: task.taskId, url: tempFileUrl)
                uploadFileUrl = tempFileUrl
            }
            let urlSessionUploadTask = urlSession.uploadTask(with: request, fromFile: uploadFileUrl)
            urlSessionUploadTask.taskDescription = taskDescription
            urlSessionUploadTask.priority = 1 - Float(task.priority) / 10
            if let earliestBeginDate {
                urlSessionUploadTask.earliestBeginDate = earliestBeginDate
            } else if task.options?.hasBeforeStartCallback() == true ||
                task.options?.hasOnStartCallback() == true ||
                task.options?.auth != nil {
                urlSessionUploadTask.earliestBeginDate = Date()
            }
            urlSessionUploadTask.resume()
            return DispatchResult(success: true, updatedTask: updatedTask)
        } else {
            os_log("Multipart file upload", log: log, type: .debug)
            let uploader = Uploader(task: task)
            guard uploader.createMultipartFile() else {
                return DispatchResult(success: false)
            }
            request.setValue("multipart/form-data; boundary=\(uploader.boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue("UTF-8", forHTTPHeaderField: "Accept-Charset")
            request.setValue("Keep-Alive", forHTTPHeaderField: "Connection")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let urlSessionUploadTask = urlSession.uploadTask(with: request, fromFile: uploader.outputFileUrl())
            urlSessionUploadTask.taskDescription = taskDescription
            urlSessionUploadTask.priority = 1 - Float(task.priority) / 10
            if let earliestBeginDate {
                urlSessionUploadTask.earliestBeginDate = earliestBeginDate
            } else if task.options?.hasBeforeStartCallback() == true ||
                task.options?.hasOnStartCallback() == true ||
                task.options?.auth != nil {
                urlSessionUploadTask.earliestBeginDate = Date()
            }
            ActiveTransferRegistry.shared.registerUploader(uploader, forSessionTaskId: urlSessionUploadTask.taskIdentifier)
            BDPlugin.registerTempUploadFile(taskId: task.taskId, url: uploader.outputFileUrl())
            urlSessionUploadTask.resume()
            return DispatchResult(success: true)
        }
    }

    func dispatchLogicalSentinel(
        task: Task,
        generation: Int64,
        earliestBeginDate: Date
    ) async -> Bool {
        UrlSessionDelegate.createUrlSession()
        guard let urlSession = UrlSessionDelegate.urlSession else {
            return false
        }
        let sentinelUrl = validateUrl(task) ?? Self.fallbackSentinelUrl
        var request = URLRequest(url: sentinelUrl)
        if taskRequiresWiFi(task: task) {
            request.allowsCellularAccess = false
        }
        let sentinelTask = urlSession.downloadTask(with: request)
        sentinelTask.taskDescription = TaskDescriptionCodec.encodeSentinel(taskId: task.taskId, generation: generation)
        sentinelTask.priority = 1 - Float(task.priority) / 10
        sentinelTask.earliestBeginDate = earliestBeginDate
        sentinelTask.resume()
        return true
    }

    func allSessionTasks() async -> [URLSessionTask] {
        UrlSessionDelegate.createUrlSession()
        return await UrlSessionDelegate.urlSession?.allTasks ?? []
    }

    func sessionTasks(group: String?) async -> [URLSessionTask] {
        let all = await allSessionTasks()
        guard let group else { return all }
        return all.filter { urlTask in
            guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask) else { return false }
            return resolved.task.group == group
        }
    }

    func externalActiveCheck(taskId: String) async -> Bool {
        if ParallelDownloader.getDownload(for: taskId) != nil { return true }
        let tasks = await allSessionTasks()
        return tasks.contains { urlTask in
            (urlTask.state == .running || urlTask.state == .suspended) &&
                TaskDescriptionCodec.resolve(urlSessionTask: urlTask)?.task.taskId == taskId
        }
    }
}

// MARK: - TaskCoordinator

actor TaskCoordinator {
    static let shared = TaskCoordinator()

    private nonisolated let taskStore: TaskStore
    private nonisolated let registry: ActiveTransferRegistry
    private nonisolated let outbox: EventOutbox
    private nonisolated let dispatcher: TransferDispatching
    private nonisolated let dependencyEvaluator: DependencyEvaluator
    private let enableWatchdog: Bool

    private var holdingQueueConfig: HoldingQueueConfig
    private var isAdvancingQueue = false
    private var needsAnotherAdvance = false
    private var watchdogTask: _Concurrency.Task<Void, Never>? = nil

    init(
        taskStore: TaskStore = .shared,
        registry: ActiveTransferRegistry = .shared,
        outbox: EventOutbox = .shared,
        dispatcher: TransferDispatching = URLSessionTransferDispatcher(),
        holdingQueueConfig: HoldingQueueConfig? = nil,
        enableWatchdog: Bool = true
    ) {
        self.taskStore = taskStore
        self.registry = registry
        self.outbox = outbox
        self.dispatcher = dispatcher
        self.dependencyEvaluator = DependencyEvaluator(taskStore: taskStore)
        self.holdingQueueConfig = holdingQueueConfig ?? HoldingQueueConfig.loadFromUserDefaults()
        self.enableWatchdog = enableWatchdog
    }

    private nonisolated static func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    // MARK: - Enqueue & Resume

    func enqueue(
        taskJsonString: String,
        decodedTask: Task,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String = "",
        isResume: Bool = false,
        bypassHoldingQueue: Bool = false,
        earliestBeginDateOverride: Date? = nil,
        skipEnqueuedStatusUpdate: Bool = false
    ) async -> Bool {
        let nowMs = Self.nowMs()

        // Cancel any pre-existing retrying, scheduled, or dependent entry for the same taskId cleanly.
        await bumpOrRemoveExistingInactiveRow(taskId: decodedTask.taskId)

        if !isResume {
            let activeDeps = await collectExternalActiveIds(for: decodedTask)
            let decision = dependencyEvaluator.evaluateDependencies(
                task: decodedTask,
                nowMs: nowMs,
                externalActiveCheck: { activeDeps.contains($0) }
            )
            switch decision {
            case .discard:
                let expired = dependencyEvaluator.collectExpiredDependentsIfDue(nowMs: nowMs)
                for row in expired {
                    Self.emitCanceledForRemovedRow(row, registry: registry, outbox: outbox)
                }
                return false

            case .wait(let remainingIds, let matchedAny):
                if isLogicalTask(task: decodedTask) {
                    guard let protocolName = decodedTask.protocolName,
                          !protocolName.isEmpty,
                          LogicalTaskManager.shared.hasHandler(for: protocolName) else {
                        os_log("Cannot enqueue dependent LogicalTask %@: missing protocol or unregistered handler", log: log, type: .error, decodedTask.taskId)
                        return false
                    }
                } else if validateUrl(decodedTask) == nil {
                    os_log("Invalid url for dependent task %@: %@", log: log, type: .info, decodedTask.taskId, decodedTask.url)
                    return false
                }
                let nextGen = nextGeneration(for: decodedTask.taskId)
                let pendingRow = StoredTaskRow(
                    taskId: decodedTask.taskId,
                    group: decodedTask.group,
                    host: getHost(decodedTask),
                    taskType: decodedTask.taskType,
                    parentTaskId: compositeParentId(task: decodedTask),
                    priority: decodedTask.priority,
                    creationTime: decodedTask.creationTime,
                    state: .dependent,
                    generation: nextGen,
                    taskJson: taskJsonString,
                    notificationConfigJson: notificationConfigJsonString,
                    depRequiresStatus: decodedTask.options?.startAfterRequires,
                    depMatchedAny: matchedAny,
                    createdAtMs: nowMs,
                    updatedAtMs: nowMs
                )
                let commitOutcome = dependencyEvaluator.commitDependentIfStillWaiting(
                    row: pendingRow,
                    remainingIds: remainingIds,
                    initialMatchedAny: matchedAny,
                    nowMs: nowMs
                )
                let expired = dependencyEvaluator.collectExpiredDependentsIfDue(nowMs: nowMs)
                for expRow in expired {
                    Self.emitCanceledForRemovedRow(expRow, registry: registry, outbox: outbox)
                }
                switch commitOutcome {
                case .discard:
                    return false
                case .wait:
                    if !skipEnqueuedStatusUpdate {
                        emitEnqueuedStatus(task: decodedTask, notificationConfigJsonString: notificationConfigJsonString, notifyGroup: true)
                        await registerEnqueue(task: decodedTask, notificationConfigJsonString: notificationConfigJsonString, success: true)
                    }
                    return true
                case .startImmediately:
                    break
                }

            case .startImmediately:
                let expired = dependencyEvaluator.collectExpiredDependentsIfDue(nowMs: nowMs)
                for row in expired {
                    Self.emitCanceledForRemovedRow(row, registry: registry, outbox: outbox)
                }
            }
        }

        // Scheduled tasks (`TaskOptions.earliestStartTime` in the future, excluding ParallelDownloadTask)
        if !isResume && earliestBeginDateOverride == nil,
           let earliestDate = shouldSchedule(task: decodedTask, nowMs: nowMs) {
            return await enqueueScheduled(
                task: decodedTask,
                taskJsonString: taskJsonString,
                notificationConfigJsonString: notificationConfigJsonString,
                earliestDate: earliestDate,
                skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate,
                nowMs: nowMs
            )
        }

        if isLogicalTask(task: decodedTask) {
            if isResume {
                return await LogicalTaskManager.shared.resume(
                    taskJsonString: taskJsonString,
                    notificationConfigJsonString: notificationConfigJsonString
                )
            } else {
                _ = taskStore.deleteTask(taskId: decodedTask.taskId)
                return await LogicalTaskManager.shared.enqueue(
                    taskJsonString: taskJsonString,
                    notificationConfigJsonString: notificationConfigJsonString,
                    skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
                )
            }
        }

        // Skip-existing-files optimization (downloads only, known filename, not resume)
        if !isResume && isDownloadTask(task: decodedTask) {
            if shouldSkipExistingFile(task: decodedTask) {
                emitStatus(
                    task: decodedTask,
                    status: .complete,
                    responseStatusCode: 304,
                    notificationConfigJson: notificationConfigJsonString
                )
                return true
            }
        }

        guard validateUrl(decodedTask) != nil else {
            os_log("Invalid url: %@", log: log, type: .info, decodedTask.url)
            return false
        }

        // Holding queue path
        if !bypassHoldingQueue && holdingQueueConfig.isActive {
            os_log("Enqueueing task with id %@ to the HoldingQueue", log: log, type: .info, decodedTask.taskId)
            registry.clearCanResume(taskId: decodedTask.taskId, completeWaitersWith: false)
            NativeStore.shared.deletePausedTask(taskId: decodedTask.taskId)
            NativeStore.shared.deleteResumeData(taskId: decodedTask.taskId)

            let existingRow = taskStore.getTask(taskId: decodedTask.taskId)
            let generation = (existingRow?.generation ?? 0) + 1
            let resumeJson = encodeResumeDataJson(task: decodedTask, base64: resumeDataAsBase64String)
            let queuedRow = StoredTaskRow(
                taskId: decodedTask.taskId,
                group: decodedTask.group,
                host: getHost(decodedTask),
                taskType: decodedTask.taskType,
                parentTaskId: compositeParentId(task: decodedTask),
                priority: decodedTask.priority,
                creationTime: decodedTask.creationTime,
                state: .queued,
                generation: generation,
                taskJson: taskJsonString,
                notificationConfigJson: notificationConfigJsonString,
                resumeDataJson: resumeJson,
                retryHighWaterBytes: existingRow?.retryHighWaterBytes ?? 0,
                retryTotalUsed: existingRow?.retryTotalUsed ?? 0,
                tempFilePath: existingRow?.tempFilePath,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
            taskStore.upsertTask(queuedRow)
            if !skipEnqueuedStatusUpdate {
                emitEnqueuedStatus(task: decodedTask, notificationConfigJsonString: notificationConfigJsonString, notifyGroup: false)
                await registerEnqueue(task: decodedTask, notificationConfigJsonString: notificationConfigJsonString, success: true)
            }
            scheduleAdvanceQueue()
            return true
        }

        // Direct dispatch path
        return await commitAndDispatchImmediate(
            task: decodedTask,
            taskJsonString: taskJsonString,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: resumeDataAsBase64String,
            isResume: isResume,
            earliestBeginDate: earliestBeginDateOverride,
            skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate,
            nowMs: nowMs
        )
    }

    func resume(task: Task, taskJsonString: String, notificationConfigJsonString: String?) async -> Bool {
        if isLogicalTask(task: task) || LogicalTaskManager.shared.hasTask(taskId: task.taskId) {
            registry.clearCanResume(taskId: task.taskId, completeWaitersWith: false)
            return await LogicalTaskManager.shared.resume(
                taskJsonString: taskJsonString,
                notificationConfigJsonString: notificationConfigJsonString
            )
        }
        guard let storedResume = getResumeData(taskId: task.taskId) else {
            return false
        }
        guard isDownloadTask(task: storedResume.task) || isDownloadTask(task: task) else {
            return false
        }
        return await enqueue(
            taskJsonString: taskJsonString,
            decodedTask: task,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: storedResume.data,
            isResume: true
        )
    }

    // MARK: - Holding Queue Configuration & Drain

    func configureHoldingQueue(
        maxConcurrent: Int,
        maxConcurrentByHost: Int,
        maxConcurrentByGroup: Int
    ) async {
        holdingQueueConfig = HoldingQueueConfig(
            isActive: true,
            maxConcurrent: maxConcurrent,
            maxConcurrentByHost: maxConcurrentByHost,
            maxConcurrentByGroup: maxConcurrentByGroup
        )
        holdingQueueConfig.saveToUserDefaults()
        scheduleWatchdogIfNeeded()
        await advanceQueue()
    }

    func disableHoldingQueue() async {
        holdingQueueConfig = .inactive
        holdingQueueConfig.saveToUserDefaults()
        watchdogTask?.cancel()
        watchdogTask = nil

        let queuedRows = taskStore.queryTasks(states: [.queued], includeChildren: true)
        for row in queuedRows {
            let bumped = taskStore.transitionTask(
                taskId: row.taskId,
                expectedState: .queued,
                expectedGeneration: row.generation
            ) { existing in
                var copy = existing
                copy.state = .running
                copy.generation += 1
                copy.resumeDataJson = nil
                copy.updatedAtMs = Self.nowMs()
                return copy
            }
            guard let activeRow = bumped,
                  let task = taskFrom(jsonString: activeRow.taskJson) else {
                continue
            }
            let resumeBase64 = Self.extractBase64(fromResumeDataJson: row.resumeDataJson)
            let result = await dispatcher.dispatch(
                task: task,
                generation: activeRow.generation,
                notificationConfigJsonString: activeRow.notificationConfigJson,
                resumeDataAsBase64String: resumeBase64,
                earliestBeginDate: nil,
                skipEnqueuedStatusUpdate: true
            )
            if !result.success {
                handlePromotedDispatchFailure(row: activeRow, task: task)
            } else {
                await registerEnqueue(task: task, notificationConfigJsonString: activeRow.notificationConfigJson, success: true)
            }
        }
    }

    func getHoldingQueueConfig() -> HoldingQueueConfig {
        holdingQueueConfig
    }

    // MARK: - URLSession Delegate Lifecycle Entrypoints

    func onWillBeginDelayedRequest(
        urlSessionTask: URLSessionTask,
        request: URLRequest
    ) async -> (URLSession.DelayedRequestDisposition, URLRequest?) {
        guard let resolved = TaskDescriptionCodec.resolve(
            urlSessionTask: urlSessionTask,
            taskStore: taskStore,
            registry: registry
        ) else {
            // Stale generation or removed task; cancel silently.
            if case .v2 = TaskDescriptionCodec.parse(urlSessionTask.taskDescription) {
                return (.cancel, nil)
            }
            if case .legacySentinel = TaskDescriptionCodec.parse(urlSessionTask.taskDescription) {
                return (.cancel, nil)
            }
            if case .legacyTask = TaskDescriptionCodec.parse(urlSessionTask.taskDescription) {
                return (.cancel, nil)
            }
            return (.continueLoading, nil)
        }

        if resolved.isSentinel {
            let removed = taskStore.deleteTask(taskId: resolved.task.taskId)
            guard let row = removed ?? resolved.row else {
                return (.cancel, nil)
            }
            UrlSessionDelegate.enterPendingBackgroundCallback()
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            let ok = await LogicalTaskManager.shared.enqueue(
                taskJsonString: row.taskJson,
                notificationConfigJsonString: row.notificationConfigJson,
                skipEnqueuedStatusUpdate: true
            )
            if !ok {
                let exception = TaskException(
                    type: .general,
                    httpResponseCode: -1,
                    description: "Could not start scheduled LogicalTask \(resolved.task.taskId)"
                )
                completeTransferSync(
                    task: resolved.task,
                    generation: nil,
                    status: .failed,
                    taskException: exception,
                    notificationConfigJson: row.notificationConfigJson,
                    suppressRetry: true
                )
            }
            return (.cancel, nil)
        }

        var bgdTask = resolved.task
        if let row = resolved.row, let gen = resolved.generation,
           row.state == .retrying || row.state == .scheduled {
            let wasRetrying = (row.state == .retrying)
            let host = getHost(bgdTask)
            let group = bgdTask.group
            let queuedCount = taskStore.countTasks(state: .queued)
            let runningRows = taskStore.queryTasks(states: [.running], includeChildren: true)

            if holdingQueueConfig.isActive &&
                !SlotScheduler.canStartImmediately(
                    config: holdingQueueConfig,
                    host: host,
                    group: group,
                    queuedCount: queuedCount,
                    running: runningRows
                ) {
                // Move into .queued and bump generation so the canceled URLSessionTask is fenced out.
                let moved = taskStore.transitionTask(
                    taskId: row.taskId,
                    expectedGeneration: gen
                ) { existing in
                    var copy = existing
                    copy.state = .queued
                    copy.generation += 1
                    copy.updatedAtMs = Self.nowMs()
                    return copy
                }
                if moved != nil {
                    if wasRetrying {
                        emitEnqueuedStatus(task: bgdTask, notificationConfigJsonString: row.notificationConfigJson, notifyGroup: false)
                        await registerEnqueue(task: bgdTask, notificationConfigJsonString: row.notificationConfigJson, success: true)
                    }
                    scheduleAdvanceQueue()
                }
                return (.cancel, nil)
            }

            // Transition .retrying / .scheduled -> .running keeping the same generation so this URLSessionTask runs.
            let started = taskStore.transitionTask(
                taskId: row.taskId,
                expectedGeneration: gen
            ) { existing in
                var copy = existing
                copy.state = .running
                copy.resumeDataJson = nil
                copy.updatedAtMs = Self.nowMs()
                return copy
            }
            guard started != nil else {
                return (.cancel, nil)
            }
            if wasRetrying {
                emitEnqueuedStatus(task: bgdTask, notificationConfigJsonString: row.notificationConfigJson, notifyGroup: false)
                await registerEnqueue(task: bgdTask, notificationConfigJsonString: row.notificationConfigJson, success: true)
            }
        }

        // check & process beforeTaskStartCallback
        if bgdTask.options?.hasBeforeStartCallback() == true {
            if let statusUpdate = await invokeBeforeTaskStartCallback(task: bgdTask) {
                os_log("TaskId %@ interrupted by beforeTaskStart callback", log: log, type: .info, bgdTask.taskId)
                // Re-check generation before deleting and emitting
                let deleted: Bool = {
                    guard let gen = resolved.generation else { return true }
                    return deleteTaskIfGenerationMatches(taskId: bgdTask.taskId, expectedGeneration: gen) != nil
                }()
                if deleted {
                    registry.removeState(taskId: bgdTask.taskId, expectedGeneration: resolved.generation)
                    completeTransferSync(
                        task: bgdTask,
                        generation: nil,
                        status: statusUpdate.taskStatus,
                        taskException: statusUpdate.exception,
                        responseBody: statusUpdate.responseBody,
                        responseHeaders: statusUpdate.responseHeaders,
                        responseStatusCode: statusUpdate.responseStatusCode,
                        notificationConfigJson: resolved.notificationConfigJson,
                        suppressRetry: true
                    )
                    scheduleAdvanceQueue()
                }
                return (.cancel, nil)
            }
        }

        let expectedAllowsCellular = !taskRequiresWiFi(task: bgdTask)
        let wifiChanged = request.allowsCellularAccess != expectedAllowsCellular

        guard bgdTask.options?.hasOnStartCallback() == true || bgdTask.options?.auth != nil else {
            if wifiChanged {
                var updatedRequest = request
                updatedRequest.allowsCellularAccess = expectedAllowsCellular
                return (.useNewRequest, updatedRequest)
            }
            return (.continueLoading, nil)
        }

        let (newTask, taskWasModified) = await UrlSessionDelegate.instance.getModifiedTask(task: bgdTask)
        if !taskWasModified {
            if wifiChanged {
                var updatedRequest = request
                updatedRequest.allowsCellularAccess = expectedAllowsCellular
                return (.useNewRequest, updatedRequest)
            }
            return (.continueLoading, nil)
        }

        bgdTask = newTask
        updateModifiedTaskSync(newTask, generation: resolved.generation)

        guard let url = validateUrl(newTask) else {
            os_log("Invalid url in modified task", log: log, type: .info)
            return (.continueLoading, nil)
        }
        var newRequest = URLRequest(url: url)
        let originalTaskHeaderKeys = Set(resolved.task.headers.keys.map { $0.lowercased() })
        if let existingHeaders = request.allHTTPHeaderFields {
            for (key, value) in existingHeaders where !originalTaskHeaderKeys.contains(key.lowercased()) {
                newRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        for (key, value) in newTask.headers {
            if !isUploadTask(task: newTask) ||
                (key.lowercased() != "range" && key.lowercased() != "content-disposition") {
                newRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        newRequest.httpMethod = request.httpMethod
        newRequest.httpBody = request.httpBody
        newRequest.allowsCellularAccess = !taskRequiresWiFi(task: newTask)
        return (.useNewRequest, newRequest)
    }

    /// Synchronous start fallback + `.running` emission called from `didWriteData` / `didSendBodyData` /
    /// `didFinishDownloadingTo` / `didCompleteWithError`.
    nonisolated func handleTransferStartedSync(
        resolved: ResolvedSessionTask,
        emitRunningEvents: Bool
    ) {
        let task = resolved.task
        let gen = resolved.generation
        let firstMark = registry.markStartedIfNeeded(taskId: task.taskId, generation: gen)

        if let gen, let row = resolved.row, row.state == .retrying || row.state == .scheduled {
            let wasRetrying = (row.state == .retrying)
            let transitioned = taskStore.transitionTask(
                taskId: row.taskId,
                expectedGeneration: gen
            ) { existing in
                guard existing.state == .retrying || existing.state == .scheduled else {
                    return existing
                }
                var copy = existing
                copy.state = .running
                copy.resumeDataJson = nil
                copy.updatedAtMs = Self.nowMs()
                return copy
            }
            if transitioned != nil && wasRetrying && chunkParentId(task: task) == nil {
                if providesStatusUpdates(downloadTask: task) {
                    let enqueuedUpdate = TaskStatusUpdate(task: task, taskStatus: .enqueued)
                    if let nativeChange = BDPlugin.onNativeTaskStatusChange {
                        nativeChange(task, enqueuedUpdate)
                    }
                    outbox.enqueueStatusUpdate(task: task, statusUpdate: enqueuedUpdate)
                } else if let nativeChange = BDPlugin.onNativeTaskStatusChange {
                    nativeChange(task, TaskStatusUpdate(task: task, taskStatus: .enqueued))
                }
                if let notifJson = resolved.notificationConfigJson {
                    UrlSessionDelegate.enterPendingBackgroundCallback()
                    _Concurrency.Task {
                        defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
                        await registerEnqueue(task: task, notificationConfigJsonString: notifJson, success: true)
                    }
                }
            }
        }

        if emitRunningEvents && firstMark {
            os_log("Starting/resuming taskId %@", log: log, type: .info, task.taskId)
            emitRunningStatusAndInitialProgress(
                task: task,
                notificationConfigJson: resolved.notificationConfigJson
            )
        }
    }

    nonisolated func updateModifiedTaskSync(_ newTask: Task, generation: Int64?) {
        let resolvedGen = generation ?? taskStore.getTask(taskId: newTask.taskId)?.generation
        registry.setModifiedTask(newTask, generation: resolvedGen)
        if let gen = resolvedGen, let json = jsonStringFor(task: newTask) {
            _ = taskStore.transitionTask(taskId: newTask.taskId, expectedGeneration: gen) { existing in
                var copy = existing
                copy.taskJson = json
                copy.updatedAtMs = Self.nowMs()
                return copy
            }
        }
    }

    nonisolated func handleInsufficientSpaceSync(
        task: Task,
        generation: Int64?,
        notificationConfigJson: String?,
        downloadTask: URLSessionDownloadTask
    ) {
        let deleted: Bool = {
            if let gen = generation {
                return deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen) != nil
            }
            return true
        }()
        guard deleted else { return }
        downloadTask.cancel()
        os_log("Error for taskId %@: Insufficient space to store the file to be downloaded", log: log, type: .error, task.taskId)
        completeTransferSync(
            task: task,
            generation: nil,
            status: .failed,
            taskException: TaskException(
                type: .fileSystem,
                httpResponseCode: -1,
                description: "Insufficient space to store the file to be downloaded for taskId \(task.taskId)"
            ),
            notificationConfigJson: notificationConfigJson,
            suppressRetry: true
        )
        schedulePostCompletionFollowups(taskId: task.taskId, finalStatus: .failed, launchDependents: [], cancelDependents: [], expiredDependents: [])
    }

    /// Synchronous commit + event emission when a transfer finishes or errors out.
    ///
    /// When `generation` is non-nil (normal URLSession task or coordinated task), the TaskStore row MUST still
    /// match `generation`; otherwise this callback is from a superseded `URLSessionTask` and is ignored.
    /// When `generation` is nil (e.g. `LogicalTask`, `ParallelDownloadTask` parent, or pre-upgrade legacy v1 task),
    /// any stored row (if present) is cleaned up and completion proceeds cleanly.
    nonisolated func completeTransferSync(
        task: Task,
        generation: Int64?,
        status: TaskStatus,
        taskException: TaskException? = nil,
        responseBody: String? = nil,
        responseHeaders: [AnyHashable: Any]? = nil,
        responseStatusCode: Int? = nil,
        mimeType: String? = nil,
        charSet: String? = nil,
        notificationConfigJson: String? = nil,
        resumeData: Data? = nil,
        suppressRetry: Bool = false
    ) {
        // 1. Validate generation fencing (for coordinated tasks) and fetch current row.
        let currentRow: StoredTaskRow?
        if let gen = generation {
            guard let row = taskStore.getTask(taskId: task.taskId), row.generation == gen else {
                registry.removeState(taskId: task.taskId, expectedGeneration: gen)
                return
            }
            currentRow = row
        } else {
            currentRow = taskStore.getTask(taskId: task.taskId)
        }

        let effectiveNotifConfig = notificationConfigJson
            ?? currentRow?.notificationConfigJson
            ?? registry.readState(taskId: task.taskId, generation: generation ?? currentRow?.generation) { $0?.notificationConfigJson }

        // 2. Logical sub-task routing (migrated in Phase 3)
        if logicalParentId(task: task) != nil {
            if isFinalState(status: status) {
                if let gen = generation {
                    _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen)
                } else {
                    _ = taskStore.deleteTask(taskId: task.taskId)
                }
                registry.removeState(taskId: task.taskId, expectedGeneration: generation)
                cleanTempUploadFile(taskId: task.taskId, storedPath: currentRow?.tempFilePath)
                if status == .failed && task.retriesRemaining > 0, let resumeData, !resumeData.isEmpty {
                    let resumeBase64 = resumeData.base64EncodedString()
                    saveResumeDataSync(task: task, base64: resumeBase64)
                } else if status != .failed || task.retriesRemaining == 0 {
                    deleteResumeDataSync(taskId: task.taskId)
                }
            }
            LogicalTaskManager.shared.onSubTaskStatusUpdate(
                subTask: task,
                status: status,
                taskException: taskException,
                responseBody: responseBody,
                responseStatusCode: responseStatusCode,
                responseHeaders: responseHeaders,
                mimeType: mimeType,
                charSet: charSet
            )
            scheduleAdvanceQueue()
            return
        }

        // 3. Evaluate automatic native retry on failure
        if status == .failed && !suppressRetry {
            let durableBytes = RetryPolicy.extractResumeBytes(from: resumeData) ?? 0
            let decision = RetryPolicy.evaluateRetry(
                task: task,
                durableBytes: durableBytes,
                highWaterBytes: currentRow?.retryHighWaterBytes ?? 0,
                totalRetriesUsed: currentRow?.retryTotalUsed ?? 0
            )
            if decision.willRetry {
                scheduleRetryAfterFailureSync(
                    task: task,
                    currentRow: currentRow,
                    expectedGeneration: generation,
                    decision: decision,
                    notificationConfigJson: effectiveNotifConfig,
                    resumeData: resumeData
                )
                return
            }
        }

        // 3b. Parallel chunk routing (native child interception after RetryPolicy)
        if let chunkParent = chunkParentId(task: task) {
            let nowMs = Self.nowMs()
            if status == .paused {
                let resolvedResumeJson: String? = {
                    if let resumeData {
                        return encodeResumeDataJson(
                            task: task,
                            base64: resumeData.base64EncodedString(),
                            allowEmpty: true
                        )
                    }
                    return currentRow?.resumeDataJson
                }()
                let newGen = (currentRow?.generation ?? 0) + 1
                let pausedRow = StoredTaskRow(
                    taskId: task.taskId,
                    group: task.group,
                    host: getHost(task),
                    taskType: task.taskType,
                    parentTaskId: chunkParent,
                    priority: task.priority,
                    creationTime: task.creationTime,
                    state: .paused,
                    generation: newGen,
                    taskJson: jsonStringFor(task: task) ?? currentRow?.taskJson ?? "{}",
                    notificationConfigJson: nil,
                    resumeDataJson: resolvedResumeJson,
                    canResume: resolvedResumeJson != nil,
                    retryHighWaterBytes: currentRow?.retryHighWaterBytes ?? 0,
                    retryTotalUsed: currentRow?.retryTotalUsed ?? 0,
                    createdAtMs: currentRow?.createdAtMs ?? nowMs,
                    updatedAtMs: nowMs
                )
                taskStore.upsertTask(pausedRow)
            } else if isFinalState(status: status) {
                if let gen = generation {
                    _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen)
                } else {
                    _ = taskStore.deleteTask(taskId: task.taskId)
                }
                deleteResumeDataSync(taskId: task.taskId)
            }
            cleanTempUploadFile(taskId: task.taskId, storedPath: currentRow?.tempFilePath)
            registry.removeState(taskId: task.taskId, expectedGeneration: generation)
            ParallelDownloader.getDownload(for: chunkParent)?.chunkStatusUpdate(
                chunkTaskId: task.taskId,
                status: status,
                taskException: taskException,
                responseBody: responseBody
            )
            scheduleAdvanceQueue()
            return
        }

        // 4. Handle unexpected `.paused` with resumeData from URLSession cancellation
        let nowMs = Self.nowMs()
        if status == .paused {
            if task.group != chunkGroup {
                let resolvedResumeJson: String? = {
                    if let resumeData {
                        return encodeResumeDataJson(
                            task: task,
                            base64: resumeData.base64EncodedString(),
                            allowEmpty: true
                        )
                    }
                    if let existingResume = currentRow?.resumeDataJson {
                        return existingResume
                    }
                    if isLogicalTask(task: task), (registry.getCanResume(taskId: task.taskId) ?? task.allowPause) {
                        return encodeResumeDataJson(task: task, base64: "", allowEmpty: true)
                    }
                    return nil
                }()
                let canResume: Bool = isLogicalTask(task: task)
                    ? (registry.getCanResume(taskId: task.taskId) ?? task.allowPause)
                    : (resolvedResumeJson != nil)
                let newGen = (currentRow?.generation ?? 0) + 1
                let pausedRow = StoredTaskRow(
                    taskId: task.taskId,
                    group: task.group,
                    host: getHost(task),
                    taskType: task.taskType,
                    parentTaskId: nil,
                    priority: task.priority,
                    creationTime: task.creationTime,
                    state: .paused,
                    generation: newGen,
                    taskJson: jsonStringFor(task: task) ?? currentRow?.taskJson ?? "{}",
                    notificationConfigJson: effectiveNotifConfig,
                    resumeDataJson: resolvedResumeJson,
                    canResume: canResume,
                    retryHighWaterBytes: currentRow?.retryHighWaterBytes ?? 0,
                    retryTotalUsed: currentRow?.retryTotalUsed ?? 0,
                    compositeStateJson: currentRow?.compositeStateJson,
                    createdAtMs: currentRow?.createdAtMs ?? nowMs,
                    updatedAtMs: nowMs
                )
                taskStore.upsertTask(pausedRow)
                if canResume {
                    registry.clearCanResume(taskId: task.taskId, completeWaitersWith: true)
                } else {
                    registry.setCanResume(taskId: task.taskId, canResume: false)
                }
            }
            registry.removeState(taskId: task.taskId, expectedGeneration: generation)
            emitFinalProgress(task: task, status: .paused)
            emitStatus(task: task, status: .paused, notificationConfigJson: effectiveNotifConfig)
            if isDownloadTask(task: task) && effectiveNotifConfig != nil,
               let notifConfig = notificationConfigFrom(jsonString: effectiveNotifConfig!) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    updateNotification(task: task, notificationType: .paused, notificationConfig: notifConfig)
                }
            }
            scheduleAdvanceQueue()
            return
        }

        // 5. Final state (.complete, .failed, .canceled, .notFound)
        guard isFinalState(status: status) else {
            // Non-final, non-paused status pass-through (e.g. .running from ParallelDownloader)
            emitStatus(task: task, status: status, notificationConfigJson: effectiveNotifConfig)
            return
        }

        // Delete row or keep as .failedResumable if failed download produced resumeData
        let resumeBase64 = resumeData?.base64EncodedString() ?? ""
        let existingResumeJson: String? = (status == .failed && !resumeBase64.isEmpty)
            ? encodeResumeDataJson(task: task, base64: resumeBase64)
            : (status == .failed ? currentRow?.resumeDataJson : nil)
        let keepResumable = status == .failed && existingResumeJson != nil

        if keepResumable, let taskJson = jsonStringFor(task: task) ?? currentRow?.taskJson {
            let newGen = (currentRow?.generation ?? 0) + 1
            let failedRow = StoredTaskRow(
                taskId: task.taskId,
                group: task.group,
                host: getHost(task),
                taskType: task.taskType,
                parentTaskId: nil,
                priority: task.priority,
                creationTime: task.creationTime,
                state: .failedResumable,
                generation: newGen,
                taskJson: taskJson,
                notificationConfigJson: effectiveNotifConfig,
                resumeDataJson: existingResumeJson,
                canResume: true,
                retryHighWaterBytes: currentRow?.retryHighWaterBytes ?? 0,
                retryTotalUsed: currentRow?.retryTotalUsed ?? 0,
                createdAtMs: currentRow?.createdAtMs ?? nowMs,
                updatedAtMs: nowMs
            )
            taskStore.upsertTask(failedRow)
            registry.clearCanResume(taskId: task.taskId, completeWaitersWith: true)
        } else {
            if let gen = generation {
                _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen)
            } else {
                _ = taskStore.deleteTask(taskId: task.taskId)
            }
            NativeStore.shared.deletePausedTask(taskId: task.taskId)
            NativeStore.shared.deleteResumeData(taskId: task.taskId)
            registry.setCanResume(taskId: task.taskId, canResume: false)
        }

        cleanTempUploadFile(taskId: task.taskId, storedPath: currentRow?.tempFilePath)
        registry.removeState(taskId: task.taskId, expectedGeneration: generation)

        emitFinalProgress(task: task, status: status)

        let statusUpdate = emitStatus(
            task: task,
            status: status,
            taskException: taskException,
            responseBody: responseBody,
            responseHeaders: responseHeaders,
            responseStatusCode: responseStatusCode,
            mimeType: mimeType,
            charSet: charSet,
            notificationConfigJson: effectiveNotifConfig
        )

        if let notifJson = effectiveNotifConfig,
           let notifConfig = notificationConfigFrom(jsonString: notifJson) {
            let notifType = notificationTypeForTaskStatus(status: status)
            updateNotification(task: task, notificationType: notifType, notificationConfig: notifConfig)
        }

        let depResult = dependencyEvaluator.onTaskFinalStatus(taskId: task.taskId, status: status, nowMs: nowMs)
        schedulePostCompletionFollowups(
            taskId: task.taskId,
            finalStatus: status,
            statusUpdateForCallback: statusUpdate,
            launchDependents: depResult.toLaunch,
            cancelDependents: depResult.toCancel,
            expiredDependents: depResult.expired
        )
    }

    private nonisolated func scheduleRetryAfterFailureSync(
        task: Task,
        currentRow: StoredTaskRow?,
        expectedGeneration: Int64?,
        decision: RetryDecision,
        notificationConfigJson: String?,
        resumeData: Data?
    ) {
        let nowMs = Self.nowMs()
        let retryTask = task.copyWith(retriesRemaining: decision.nextRetriesRemaining)
        guard let retryJson = jsonStringFor(task: retryTask) else {
            os_log("TaskCoordinator: failed to serialize retry task %@", log: log, type: .error, task.taskId)
            return
        }
        let resumeBase64: String
        if let resumeData, !resumeData.isEmpty {
            resumeBase64 = resumeData.base64EncodedString()
        } else {
            resumeBase64 = Self.extractBase64(fromResumeDataJson: currentRow?.resumeDataJson)
        }
        let resumeJson = encodeResumeDataJson(task: retryTask, base64: resumeBase64)
        let newGen = (currentRow?.generation ?? expectedGeneration ?? 0) + 1
        let retryAtMs = nowMs + Int64((decision.delaySeconds * 1000.0).rounded())
        let retryAtDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0 + decision.delaySeconds)

        let retryRow = StoredTaskRow(
            taskId: retryTask.taskId,
            group: retryTask.group,
            host: getHost(retryTask),
            taskType: retryTask.taskType,
            parentTaskId: compositeParentId(task: retryTask),
            priority: retryTask.priority,
            creationTime: retryTask.creationTime,
            state: .retrying,
            generation: newGen,
            taskJson: retryJson,
            notificationConfigJson: notificationConfigJson,
            resumeDataJson: resumeJson,
            nextRunAtMs: retryAtMs,
            retryHighWaterBytes: decision.highWaterMarkBytes,
            retryTotalUsed: decision.totalRetriesUsed,
            tempFilePath: currentRow?.tempFilePath,
            createdAtMs: currentRow?.createdAtMs ?? nowMs,
            updatedAtMs: nowMs
        )
        taskStore.upsertTask(retryRow)
        registry.clearCanResume(taskId: task.taskId, completeWaitersWith: false)
        registry.removeState(taskId: task.taskId, expectedGeneration: expectedGeneration)

        os_log(
            "TaskId %@ failed, waiting %.0f seconds before retrying. %d retries remaining",
            log: log,
            type: .info,
            retryTask.taskId,
            decision.delaySeconds,
            decision.nextRetriesRemaining
        )

        if chunkParentId(task: retryTask) == nil {
            emitStatus(task: retryTask, status: .waitingToRetry, notificationConfigJson: notificationConfigJson)
            if providesProgressUpdates(task: retryTask) {
                outbox.enqueueProgressUpdate(
                    task: retryTask,
                    progress: -4.0,
                    expectedFileSize: -1,
                    networkSpeed: -1.0,
                    timeRemainingMillis: -1000
                )
            }
        }

        UrlSessionDelegate.enterPendingBackgroundCallback()
        _Concurrency.Task { [weak self] in
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let self else { return }
            await self.dispatchScheduledRetry(
                retryTask: retryTask,
                expectedGeneration: newGen,
                notificationConfigJson: notificationConfigJson,
                resumeBase64: resumeBase64,
                retryAtDate: retryAtDate
            )
            await self.advanceQueue()
        }
    }

    private func dispatchScheduledRetry(
        retryTask: Task,
        expectedGeneration: Int64,
        notificationConfigJson: String?,
        resumeBase64: String,
        retryAtDate: Date
    ) async {
        // Re-check task was not canceled/superseded before dispatching delayed retry
        guard let current = taskStore.getTask(taskId: retryTask.taskId),
              current.state == .retrying,
              current.generation == expectedGeneration else {
            return
        }
        let result = await dispatcher.dispatch(
            task: retryTask,
            generation: expectedGeneration,
            notificationConfigJsonString: notificationConfigJson,
            resumeDataAsBase64String: resumeBase64,
            earliestBeginDate: retryAtDate,
            skipEnqueuedStatusUpdate: true
        )
        if let updatedTask = result.updatedTask {
            updateModifiedTaskSync(updatedTask, generation: expectedGeneration)
        }
        if !result.success {
            guard let deleted = deleteTaskIfGenerationMatches(taskId: retryTask.taskId, expectedGeneration: expectedGeneration) else {
                return
            }
            cleanTempUploadFile(taskId: retryTask.taskId, storedPath: deleted.tempFilePath)
            os_log("Could not re-enqueue taskId %@ after retry timeout", log: log, type: .info, retryTask.taskId)
            let exception = TaskException(
                type: .general,
                httpResponseCode: -1,
                description: "Could not enqueue taskId \(retryTask.taskId) after retry timeout"
            )
            completeTransferSync(
                task: retryTask,
                generation: nil,
                status: .failed,
                taskException: exception,
                notificationConfigJson: notificationConfigJson,
                suppressRetry: true
            )
        }
    }

    // MARK: - Pause / Cancel / Reset

    func pause(taskId: String) async -> Bool {
        if LogicalTaskManager.shared.hasTask(taskId: taskId) {
            return await LogicalTaskManager.shared.pause(taskId: taskId)
        }

        if let row = taskStore.getTask(taskId: taskId) {
            switch row.state {
            case .retrying, .paused, .failedResumable:
                return false

            case .dependent, .scheduled, .queued:
                guard let task = taskFrom(jsonString: row.taskJson),
                      !isLogicalTask(task: task),
                      task.allowPause,
                      isDownloadTask(task: task),
                      task.post == nil else {
                    return false
                }
                let wasScheduled = row.state == .scheduled
                let base64 = Self.extractBase64(fromResumeDataJson: row.resumeDataJson)
                let resumeJson = encodeResumeDataJson(task: task, base64: base64, allowEmpty: true)
                let paused = taskStore.transitionTask(
                    taskId: taskId,
                    expectedState: row.state,
                    expectedGeneration: row.generation
                ) { existing in
                    var copy = existing
                    copy.state = .paused
                    copy.generation += 1
                    copy.nextRunAtMs = nil
                    copy.resumeDataJson = resumeJson
                    copy.canResume = true
                    copy.updatedAtMs = Self.nowMs()
                    return copy
                }
                guard paused != nil else { return false }
                taskStore.removeAllDependenciesForTask(taskId: taskId)
                if wasScheduled {
                    await cancelMatchingSessionTasks(taskIds: [taskId])
                }
                registry.clearCanResume(taskId: taskId, completeWaitersWith: true)
                registry.removeState(taskId: taskId)
                if let chunkParent = chunkParentId(task: task) {
                    ParallelDownloader.getDownload(for: chunkParent)?.chunkStatusUpdate(
                        chunkTaskId: taskId,
                        status: .paused,
                        taskException: nil,
                        responseBody: nil
                    )
                    await advanceQueue()
                    return true
                }
                emitFinalProgress(task: task, status: .paused)
                emitStatus(task: task, status: .paused, notificationConfigJson: row.notificationConfigJson)
                os_log("Paused inactive task with id %@", log: log, type: .info, taskId)
                await advanceQueue()
                return true

            case .running:
                if let parallelDownload = ParallelDownloader.getDownload(for: taskId) {
                    if await parallelDownload.pauseTask() {
                        os_log("Paused task with taskId %@", log: log, type: .info, taskId)
                        return true
                    }
                    os_log("Could not pause taskId %@", log: log, type: .info, taskId)
                    return false
                }

                let matchingSessionTask = await findSessionDownloadTask(taskId: taskId, expectedGeneration: row.generation)
                guard let urlSessionTask = matchingSessionTask,
                      let task = taskFrom(jsonString: row.taskJson) else {
                    os_log("Could not pause task %@, or task not found", log: log, type: .info, taskId)
                    return false
                }

                // Bump generation BEFORE cancelByProducingResumeData so URLSession's NSURLErrorCancelled
                // delegate callback is fenced cleanly without suppressor sets.
                let bumped = taskStore.transitionTask(
                    taskId: taskId,
                    expectedState: .running,
                    expectedGeneration: row.generation
                ) { existing in
                    var copy = existing
                    copy.generation += 1
                    copy.updatedAtMs = Self.nowMs()
                    return copy
                }
                guard let pausedFenceRow = bumped else {
                    return false
                }
                let newGen = pausedFenceRow.generation

                guard let resumeData = await urlSessionTask.cancelByProducingResumeData() else {
                    os_log("Could not pause task %@ (cannot produce resume data)", log: log, type: .info, taskId)
                    if let deleted = deleteTaskIfGenerationMatches(taskId: taskId, expectedGeneration: newGen) {
                        cleanTempUploadFile(taskId: taskId, storedPath: deleted.tempFilePath)
                        registry.removeState(taskId: taskId)
                        registry.setCanResume(taskId: taskId, canResume: false)
                        if let chunkParent = chunkParentId(task: task) {
                            ParallelDownloader.getDownload(for: chunkParent)?.chunkStatusUpdate(
                                chunkTaskId: taskId,
                                status: .failed,
                                taskException: TaskException(type: .resume, description: "Task was paused but cannot resume"),
                                responseBody: nil
                            )
                            await advanceQueue()
                        } else if logicalParentId(task: task) == nil {
                            let exception = TaskException(type: .resume, description: "Task was paused but cannot resume")
                            emitFinalProgress(task: task, status: .failed)
                            let statusUpdate = emitStatus(task: task, status: .failed, taskException: exception, notificationConfigJson: row.notificationConfigJson)
                            if let notifJson = row.notificationConfigJson,
                               let notifConfig = notificationConfigFrom(jsonString: notifJson) {
                                updateNotification(task: task, notificationType: .error, notificationConfig: notifConfig)
                            }
                            let depResult = dependencyEvaluator.onTaskFinalStatus(taskId: taskId, status: .failed, nowMs: Self.nowMs())
                            schedulePostCompletionFollowups(
                                taskId: taskId,
                                finalStatus: .failed,
                                statusUpdateForCallback: statusUpdate,
                                launchDependents: depResult.toLaunch,
                                cancelDependents: depResult.toCancel,
                                expiredDependents: depResult.expired
                            )
                        } else {
                            LogicalTaskManager.shared.onSubTaskStatusUpdate(
                                subTask: task,
                                status: .failed,
                                taskException: TaskException(type: .resume, description: "Task was paused but cannot resume"),
                                responseBody: nil,
                                responseStatusCode: nil,
                                responseHeaders: nil,
                                mimeType: nil,
                                charSet: nil
                            )
                            await advanceQueue()
                        }
                    }
                    return false
                }

                if logicalParentId(task: task) != nil {
                    _ = deleteTaskIfGenerationMatches(taskId: taskId, expectedGeneration: newGen)
                    registry.removeState(taskId: taskId)
                    LogicalTaskManager.shared.onSubTaskResumeData(subTask: task, resumeDataBase64: resumeData.base64EncodedString())
                    return true
                }

                let resumeJson = encodeResumeDataJson(task: task, base64: resumeData.base64EncodedString())
                let updatedToPaused = taskStore.transitionTask(
                    taskId: taskId,
                    expectedState: .running,
                    expectedGeneration: newGen
                ) { existing in
                    var copy = existing
                    copy.state = .paused
                    copy.resumeDataJson = resumeJson
                    copy.canResume = true
                    copy.updatedAtMs = Self.nowMs()
                    return copy
                }
                guard updatedToPaused != nil else {
                    // Task was concurrently canceled or overwritten while producing resume data.
                    return false
                }

                registry.clearCanResume(taskId: taskId, completeWaitersWith: true)
                registry.removeState(taskId: taskId)
                if let chunkParent = chunkParentId(task: task) {
                    ParallelDownloader.getDownload(for: chunkParent)?.chunkStatusUpdate(
                        chunkTaskId: taskId,
                        status: .paused,
                        taskException: nil,
                        responseBody: nil
                    )
                    await advanceQueue()
                    return true
                }
                emitFinalProgress(task: task, status: .paused)
                emitStatus(task: task, status: .paused, notificationConfigJson: row.notificationConfigJson)
                os_log("Paused task with taskId %@", log: log, type: .info, taskId)
                if let notifJson = row.notificationConfigJson,
                   let notifConfig = notificationConfigFrom(jsonString: notifJson) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        updateNotification(task: task, notificationType: .paused, notificationConfig: notifConfig)
                    }
                }
                await advanceQueue()
                return true
            }
        }

        // Legacy fallback if a pre-upgrade task is running without a TaskStore row
        if let legacySessionTask = await findSessionDownloadTask(taskId: taskId, expectedGeneration: nil),
           let resolved = TaskDescriptionCodec.resolve(urlSessionTask: legacySessionTask, taskStore: taskStore, registry: registry) {
            let task = resolved.task
            guard let resumeData = await legacySessionTask.cancelByProducingResumeData() else {
                completeTransferSync(
                    task: task,
                    generation: nil,
                    status: .failed,
                    taskException: TaskException(type: .resume, description: "Task was paused but cannot resume"),
                    notificationConfigJson: resolved.notificationConfigJson,
                    suppressRetry: true
                )
                return false
            }
            completeTransferSync(
                task: task,
                generation: nil,
                status: .paused,
                notificationConfigJson: resolved.notificationConfigJson,
                resumeData: resumeData
            )
            return true
        }

        if let parallelDownload = ParallelDownloader.getDownload(for: taskId) {
            return await parallelDownload.pauseTask()
        }
        return false
    }

    func cancel(taskIds: [String]) async -> Bool {
        os_log("Canceling taskIds %@", log: log, type: .info, taskIds)
        var remainingIds = [String]()
        for id in taskIds {
            if await LogicalTaskManager.shared.cancel(taskId: id) {
                _ = taskStore.deleteTask(taskId: id)
                registry.clearCanResume(taskId: id, completeWaitersWith: false)
                continue
            }
            remainingIds.append(id)
        }
        guard !remainingIds.isEmpty else { return true }

        let nowMs = Self.nowMs()
        let removedRows = taskStore.deleteTasksByIds(remainingIds, states: TaskStoreConstants.taskForIdStates)
        let removedById = Dictionary(uniqueKeysWithValues: removedRows.map { ($0.taskId, $0) })

        var removedChildRows = [StoredTaskRow]()
        for row in removedRows where row.parentTaskId == nil && row.taskType == "ParallelDownloadTask" {
            let children = taskStore.queryTasks(includeChildren: true, parentTaskId: row.taskId)
            if !children.isEmpty {
                removedChildRows.append(contentsOf: taskStore.deleteTasksByIds(children.map { $0.taskId }))
            }
        }
        var childTaskIdsToCancel = Set<String>()
        for childRow in removedChildRows {
            cleanTempUploadFile(taskId: childRow.taskId, storedPath: childRow.tempFilePath)
            registry.removeState(taskId: childRow.taskId)
            registry.clearCanResume(taskId: childRow.taskId, completeWaitersWith: false)
            childTaskIdsToCancel.insert(childRow.taskId)
            if let childTask = taskFrom(jsonString: childRow.taskJson) {
                let storedResume: ResumeData? = childRow.resumeDataJson
                    .flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONDecoder().decode(ResumeData.self, from: $0) }
                if let dataStr = storedResume?.data, !dataStr.isEmpty {
                    try? FileManager.default.removeItem(atPath: dataStr)
                }
                if childTask.group == chunkGroup, let path = getFilePath(for: childTask) {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }

        for row in removedRows {
            let task = taskFrom(jsonString: row.taskJson)
            cleanTempUploadFile(taskId: row.taskId, storedPath: row.tempFilePath)
            registry.removeState(taskId: row.taskId)
            registry.clearCanResume(taskId: row.taskId, completeWaitersWith: false)
            NativeStore.shared.deletePausedTask(taskId: row.taskId)
            NativeStore.shared.deleteResumeData(taskId: row.taskId)

            if let task {
                let storedResume: ResumeData? = row.resumeDataJson
                    .flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONDecoder().decode(ResumeData.self, from: $0) }
                BDPlugin.instance.deleteChunkFilesIfParallel(task: task, resumeData: storedResume)
                if row.parentTaskId == nil {
                    if row.state == .paused {
                        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [task.taskId])
                    } else if let notifJson = row.notificationConfigJson,
                              let notifConfig = notificationConfigFrom(jsonString: notifJson) {
                        updateNotification(task: task, notificationType: .canceled, notificationConfig: notifConfig)
                    }
                    emitFinalProgress(task: task, status: .canceled)
                    let statusUpdate = emitStatus(task: task, status: .canceled, notificationConfigJson: row.notificationConfigJson)
                    let depResult = dependencyEvaluator.onTaskFinalStatus(taskId: task.taskId, status: .canceled, nowMs: nowMs)
                    schedulePostCompletionFollowups(
                        taskId: task.taskId,
                        finalStatus: .canceled,
                        statusUpdateForCallback: statusUpdate,
                        launchDependents: depResult.toLaunch,
                        cancelDependents: depResult.toCancel,
                        expiredDependents: depResult.expired,
                        triggerQueueAdvance: false
                    )
                } else if task.group == chunkGroup, let path = getFilePath(for: task) {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }

        // Cancel underlying ParallelDownloaders and URLSessionTasks (whose generations are now deleted)
        for id in remainingIds {
            if let pd = ParallelDownloader.getDownload(for: id) {
                if removedById[id] != nil {
                    pd.cancelChunksOnly()
                } else {
                    pd.cancelTask()
                }
            }
        }
        await cancelMatchingSessionTasks(taskIds: Set(remainingIds).union(childTaskIdsToCancel))

        // Handle any pre-upgrade legacy running tasks that had no TaskStore row
        for id in remainingIds where removedById[id] == nil {
            if let pd = ParallelDownloader.getDownload(for: id) {
                pd.cancelTask()
            }
        }

        await advanceQueue()
        return true
    }

    func reset(group: String) async -> Int {
        var counter = await LogicalTaskManager.shared.reset(group: group)
        let nowMs = Self.nowMs()

        // Delete active + paused rows in group (logical & chunk children cascade cleanly by parent_task_id)
        let deletedRows = taskStore.deleteTasksByGroup(
            group,
            states: TaskStoreConstants.taskForIdStates.union([.failedResumable]),
            includeChildren: true
        )
        var deletedChildRows = [StoredTaskRow]()
        for row in deletedRows where row.parentTaskId == nil && row.taskType == "ParallelDownloadTask" {
            let children = taskStore.queryTasks(includeChildren: true, parentTaskId: row.taskId)
            if !children.isEmpty {
                deletedChildRows.append(contentsOf: taskStore.deleteTasksByIds(children.map { $0.taskId }))
            }
        }
        var childDeletedIds = Set<String>()
        for childRow in deletedChildRows {
            childDeletedIds.insert(childRow.taskId)
            cleanTempUploadFile(taskId: childRow.taskId, storedPath: childRow.tempFilePath)
            registry.removeState(taskId: childRow.taskId)
            registry.clearCanResume(taskId: childRow.taskId, completeWaitersWith: false)
            if let childTask = taskFrom(jsonString: childRow.taskJson),
               childTask.group == chunkGroup,
               let path = getFilePath(for: childTask) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        for row in deletedRows {
            let task = taskFrom(jsonString: row.taskJson)
            cleanTempUploadFile(taskId: row.taskId, storedPath: row.tempFilePath)
            registry.removeState(taskId: row.taskId)
            registry.clearCanResume(taskId: row.taskId, completeWaitersWith: false)
            NativeStore.shared.deletePausedTask(taskId: row.taskId)
            NativeStore.shared.deleteResumeData(taskId: row.taskId)

            let storedResume: ResumeData? = row.resumeDataJson
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode(ResumeData.self, from: $0) }
            if let task {
                BDPlugin.instance.deleteChunkFilesIfParallel(task: task, resumeData: storedResume)
            }

            if row.state == .failedResumable {
                // Match v1: failedResumable entries weren't counted as unfinished tasks or canceled.
                continue
            }
            if row.parentTaskId == nil {
                counter += 1
            }
            if let task {
                if row.parentTaskId == nil {
                    if row.state == .paused {
                        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [task.taskId])
                    } else if let notifJson = row.notificationConfigJson,
                              let notifConfig = notificationConfigFrom(jsonString: notifJson) {
                        updateNotification(task: task, notificationType: .canceled, notificationConfig: notifConfig)
                    }
                    emitFinalProgress(task: task, status: .canceled)
                    _ = emitStatus(task: task, status: .canceled, notificationConfigJson: row.notificationConfigJson)
                    let depResult = dependencyEvaluator.onTaskFinalStatus(taskId: task.taskId, status: .canceled, nowMs: nowMs)
                    schedulePostCompletionFollowups(
                        taskId: task.taskId,
                        finalStatus: .canceled,
                        launchDependents: depResult.toLaunch,
                        cancelDependents: depResult.toCancel,
                        expiredDependents: depResult.expired,
                        triggerQueueAdvance: false
                    )
                } else if task.group == chunkGroup, let path = getFilePath(for: task) {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }

        // Clean any legacy resumeData in NativeStore for this group
        for rd in NativeStore.shared.deleteResumeDataForGroup(group) {
            BDPlugin.instance.deleteChunkFilesIfParallel(task: rd.task, resumeData: rd)
        }
        NativeStore.shared.deletePausedTasksForGroup(group)

        // Cancel matching URLSessionTasks in group (and count any legacy pre-upgrade ones without TaskStore rows)
        let deletedIds = Set(deletedRows.map { $0.taskId }).union(childDeletedIds)
        for urlTask in await dispatcher.allSessionTasks() {
            if case .legacyTask(let legacyTask, _) = TaskDescriptionCodec.parse(urlTask.taskDescription),
               legacyTask.group == group,
               !deletedIds.contains(legacyTask.taskId) {
                cleanTempUploadFile(taskId: legacyTask.taskId, storedPath: nil)
                if compositeParentId(task: legacyTask) == nil {
                    counter += 1
                }
                urlTask.cancel()
            } else if let parsed = TaskDescriptionCodec.parse(urlTask.taskDescription) {
                switch parsed {
                case .v2(let taskId, _, _), .legacySentinel(let taskId):
                    if deletedIds.contains(taskId) {
                        urlTask.cancel()
                    }
                case .legacyTask:
                    break
                }
            }
        }

        for download in ParallelDownloader.allDownloads(group: group) {
            if deletedIds.contains(download.parentTask.taskId) {
                download.cancelChunksOnly()
            } else {
                download.cancelTask()
                if compositeParentId(task: download.parentTask) == nil {
                    counter += 1
                }
            }
        }

        await advanceQueue()
        os_log("reset removed %d unfinished tasks", log: log, type: .debug, counter)
        return counter
    }

    // MARK: - Queries & ResumeData

    func allTasksJsonStrings(group: String?, includeWaitingToRetry: Bool) async -> [String] {
        var seenTaskIds = Set<String>()
        var result = [String]()

        let targetStates = includeWaitingToRetry
            ? TaskStoreConstants.activeStates
            : TaskStoreConstants.activeStatesWithoutRetry
        for row in taskStore.queryTasks(group: group, states: targetStates, includeChildren: false) {
            if seenTaskIds.insert(row.taskId).inserted {
                result.append(row.taskJson)
            }
        }

        // Legacy pre-upgrade URLSessionTasks without a TaskStore row
        for urlTask in await dispatcher.allSessionTasks() where urlTask.state == .running || urlTask.state == .suspended {
            if let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry),
               resolved.isLegacy,
               compositeParentId(task: resolved.task) == nil,
               group == nil || resolved.task.group == group,
               seenTaskIds.insert(resolved.task.taskId).inserted,
               let json = jsonStringFor(task: resolved.task) {
                result.append(json)
            }
        }

        for task in ParallelDownloader.allTasks(group: group) where compositeParentId(task: task) == nil {
            if seenTaskIds.insert(task.taskId).inserted, let json = jsonStringFor(task: task) {
                result.append(json)
            }
        }

        os_log("Returning %d unfinished tasks", log: log, type: .debug, result.count)
        return result
    }

    func taskJsonString(forId taskId: String) async -> String? {
        if let row = taskStore.getTask(taskId: taskId),
           row.parentTaskId == nil,
           TaskStoreConstants.taskForIdStates.contains(row.state) {
            return row.taskJson
        }
        if let pd = ParallelDownloader.getDownload(for: taskId),
           compositeParentId(task: pd.parentTask) == nil,
           let json = jsonStringFor(task: pd.parentTask) {
            return json
        }
        for urlTask in await dispatcher.allSessionTasks() where urlTask.state != .canceling {
            if let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry),
               resolved.task.taskId == taskId,
               compositeParentId(task: resolved.task) == nil {
                return jsonStringFor(task: resolved.task)
            }
        }
        return nil
    }

    nonisolated func pausedTasksJsonStrings(group: String?) -> [String] {
        var seenIds = Set<String>()
        var result = [String]()
        for row in taskStore.queryTasks(group: group, states: [.paused], includeChildren: false) {
            if seenIds.insert(row.taskId).inserted {
                result.append(row.taskJson)
            }
        }
        for legacyPaused in NativeStore.shared.getAllPausedTasks(group: group) where legacyPaused.group != chunkGroup {
            if seenIds.insert(legacyPaused.taskId).inserted,
               let json = jsonStringFor(task: legacyPaused) {
                result.append(json)
            }
        }
        return result
    }

    nonisolated func getResumeData(taskId: String) -> ResumeData? {
        if let row = taskStore.getTask(taskId: taskId),
           let raw = row.resumeDataJson,
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ResumeData.self, from: data) {
            return decoded
        }
        return NativeStore.shared.getResumeData(taskId: taskId)
    }

    nonisolated func popResumeData(taskId: String) -> ResumeData? {
        if let row = taskStore.getTask(taskId: taskId),
           let raw = row.resumeDataJson,
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ResumeData.self, from: data) {
            if row.state == .failedResumable {
                _ = taskStore.deleteTask(taskId: taskId)
            } else {
                _ = taskStore.transitionTask(taskId: taskId, expectedGeneration: row.generation) { existing in
                    var copy = existing
                    copy.resumeDataJson = nil
                    copy.canResume = false
                    copy.updatedAtMs = Self.nowMs()
                    return copy
                }
            }
            return decoded
        }
        return NativeStore.shared.popResumeData(taskId: taskId)
    }

    nonisolated func saveResumeDataSync(task: Task, base64: String) {
        let resumeData = ResumeData(task: task, data: base64)
        saveResumeData(resumeData)
    }

    nonisolated func saveResumeData(_ resumeData: ResumeData) {
        guard let encoded = try? JSONEncoder().encode(resumeData),
              let raw = String(data: encoded, encoding: .utf8) else {
            return
        }
        let nowMs = Self.nowMs()
        let task = resumeData.task
        if let existing = taskStore.getTask(taskId: task.taskId) {
            _ = taskStore.transitionTask(taskId: task.taskId, expectedGeneration: existing.generation) { row in
                var copy = row
                copy.resumeDataJson = raw
                copy.canResume = true
                copy.updatedAtMs = nowMs
                return copy
            }
        } else if !isLogicalTask(task: task), let taskJson = jsonStringFor(task: task) {
            taskStore.upsertTask(
                StoredTaskRow(
                    taskId: task.taskId,
                    group: task.group,
                    host: getHost(task),
                    taskType: task.taskType,
                    parentTaskId: compositeParentId(task: task),
                    priority: task.priority,
                    creationTime: task.creationTime,
                    state: .failedResumable,
                    generation: 1,
                    taskJson: taskJson,
                    resumeDataJson: raw,
                    canResume: true,
                    createdAtMs: nowMs,
                    updatedAtMs: nowMs
                )
            )
        } else {
            NativeStore.shared.putResumeData(resumeData)
        }
    }

    nonisolated func deleteResumeDataSync(taskId: String?) {
        if let taskId {
            if let existing = taskStore.getTask(taskId: taskId) {
                if existing.state == .failedResumable || existing.group == chunkGroup {
                    _ = taskStore.deleteTask(taskId: taskId)
                } else {
                    _ = taskStore.transitionTask(taskId: taskId, expectedGeneration: existing.generation) { row in
                        var copy = row
                        copy.resumeDataJson = nil
                        copy.canResume = false
                        copy.updatedAtMs = Self.nowMs()
                        return copy
                    }
                }
            }
            NativeStore.shared.deleteResumeData(taskId: taskId)
        } else {
            let resumableIds = taskStore.queryTasks(states: [.failedResumable], includeChildren: true).map { $0.taskId }
            _ = taskStore.deleteTasksByIds(resumableIds, states: [.failedResumable])
            for row in taskStore.queryTasks(includeChildren: true) where row.resumeDataJson != nil {
                if row.group == chunkGroup && row.state == .paused {
                    _ = taskStore.deleteTask(taskId: row.taskId)
                } else {
                    _ = taskStore.transitionTask(taskId: row.taskId, expectedGeneration: row.generation) { existing in
                        var copy = existing
                        copy.resumeDataJson = nil
                        copy.canResume = false
                        copy.updatedAtMs = Self.nowMs()
                        return copy
                    }
                }
            }
            NativeStore.shared.clearResumeData()
        }
    }

    func taskCanResume(task: Task) async -> Bool {
        let taskId = task.taskId
        if getResumeData(taskId: taskId) != nil {
            return true
        }
        if let row = taskStore.getTask(taskId: taskId), let rowCanResume = row.canResume {
            return rowCanResume
        }
        if let cached = registry.getCanResume(taskId: taskId) {
            return cached
        }
        if !task.allowPause {
            return false
        }
        for urlTask in await dispatcher.allSessionTasks() where urlTask.state == .running || urlTask.state == .suspended {
            if let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry),
               resolved.task.taskId == taskId,
               let downloadTask = urlTask as? URLSessionDownloadTask,
               let httpResponse = downloadTask.response as? HTTPURLResponse {
                let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges")
                let canResume = acceptRanges?.lowercased() == "bytes" || httpResponse.statusCode == 206
                registry.setCanResume(taskId: taskId, canResume: canResume)
                return canResume
            }
        }
        let activeBeforeWait = await isTaskKnownOrActive(taskId: taskId)
        if !activeBeforeWait {
            return registry.getCanResume(taskId: taskId) ?? (getResumeData(taskId: taskId) != nil)
        }
        return await registry.awaitCanResumeWaiter(
            taskId: taskId,
            precheck: { [weak self] in
                if self?.getResumeData(taskId: taskId) != nil {
                    return true
                }
                return nil
            },
            afterRegister: { [weak self] in
                guard let self else { return }
                if self.getResumeData(taskId: taskId) != nil {
                    self.registry.clearCanResume(taskId: taskId, completeWaitersWith: true)
                    return
                }
                if let resolved = self.registry.getCanResume(taskId: taskId) {
                    self.registry.setCanResume(taskId: taskId, canResume: resolved)
                    return
                }
                let stillActive = await self.isTaskKnownOrActive(taskId: taskId)
                if !stillActive && self.registry.getCanResume(taskId: taskId) == nil {
                    let finalCanResume = self.getResumeData(taskId: taskId) != nil
                    self.registry.clearCanResume(taskId: taskId, completeWaitersWith: finalCanResume)
                }
            }
        )
    }

    func isTaskKnownOrActive(taskId: String) async -> Bool {
        if let row = taskStore.getTask(taskId: taskId),
           TaskStoreConstants.activeStates.contains(row.state) {
            return true
        }
        if ParallelDownloader.getDownload(for: taskId) != nil { return true }
        for urlTask in await dispatcher.allSessionTasks() where urlTask.state == .running || urlTask.state == .suspended {
            if TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry)?.task.taskId == taskId {
                return true
            }
        }
        return false
    }

    nonisolated func isTaskQueuedOrRunning(_ taskId: String) -> Bool {
        guard let row = taskStore.getTask(taskId: taskId) else { return false }
        return row.state == .queued || row.state == .running
    }

    // MARK: - WiFi Reconciliation

    func reconcileWiFiChange(
        requireWiFi: RequireWiFi,
        rescheduleRunningTasks: Bool,
        alsoRestartUploads: Bool
    ) async {
        UserDefaults.standard.setValue(requireWiFi.rawValue, forKey: BDPlugin.keyRequireWiFi)
        BDPlugin.propertyLock.withLock {
            BDPlugin.requireWiFi = requireWiFi
        }

        let sessionTasks = await dispatcher.allSessionTasks()
        struct Candidate {
            let urlSessionTask: URLSessionTask
            let task: Task
            let row: StoredTaskRow?
            let notificationConfigJson: String?
            let generation: Int64?
        }

        var candidates = [Candidate]()
        for urlTask in sessionTasks {
            guard (urlTask is URLSessionDownloadTask || urlTask is URLSessionUploadTask),
                  (urlTask.state == .running || urlTask.state == .suspended),
                  let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry),
                  !resolved.isSentinel else {
                continue
            }
            if let row = resolved.row, row.state == .retrying || row.state == .scheduled {
                continue
            }
            let task = resolved.task
            let urlTaskRequiresWiFi = urlTask.originalRequest?.allowsCellularAccess == false
            if taskRequiresWiFi(task: task) != urlTaskRequiresWiFi {
                let hasStarted = registry.hasStarted(taskId: task.taskId, generation: resolved.generation)
                let shouldReEnqueue = !hasStarted ||
                    (rescheduleRunningTasks && isDownloadTask(task: task)) ||
                    (alsoRestartUploads && isUploadTask(task: task))
                if shouldReEnqueue {
                    candidates.append(
                        Candidate(
                            urlSessionTask: urlTask,
                            task: task,
                            row: resolved.row,
                            notificationConfigJson: resolved.notificationConfigJson,
                            generation: resolved.generation
                        )
                    )
                }
            }
        }

        guard !candidates.isEmpty else { return }

        for candidate in candidates {
            let task = candidate.task
            // Bump generation FIRST so the canceled URLSessionTask completion callback is fenced.
            var newGeneration: Int64 = 1
            if let gen = candidate.generation {
                guard let bumped = taskStore.transitionTask(
                    taskId: task.taskId,
                    expectedState: .running,
                    expectedGeneration: gen,
                    transform: { existing in
                        var copy = existing
                        copy.generation += 1
                        copy.updatedAtMs = Self.nowMs()
                        return copy
                    }
                ) else {
                    continue
                }
                newGeneration = bumped.generation
                registry.removeState(taskId: task.taskId, expectedGeneration: gen)
            } else {
                registry.removeState(taskId: task.taskId, expectedGeneration: nil)
            }

            var resumeDataBase64 = ""
            if let downloadTask = candidate.urlSessionTask as? URLSessionDownloadTask {
                if let produced = await downloadTask.cancelByProducingResumeData(), !produced.isEmpty {
                    resumeDataBase64 = produced.base64EncodedString()
                }
            } else {
                // Wait for upload's didCompleteWithError (up to 2s) so server connection closes
                // before any replacement upload starts (required for maxConcurrent server checks).
                let urlTaskId = candidate.urlSessionTask.taskIdentifier
                await registry.cancelAndWaitForSessionTaskCompletion(
                    taskIdentifier: urlTaskId,
                    timeoutSeconds: 2.0
                ) {
                    candidate.urlSessionTask.cancel()
                }
            }

            // Ensure task was not concurrently canceled while awaiting cancellation
            if let existing = taskStore.getTask(taskId: task.taskId), existing.generation != newGeneration {
                continue
            }

            let nowMs = Self.nowMs()
            let taskJson = jsonStringFor(task: task) ?? candidate.row?.taskJson ?? "{}"
            let notifJson = candidate.notificationConfigJson ?? candidate.row?.notificationConfigJson

            if holdingQueueConfig.isActive {
                let resumeJson = encodeResumeDataJson(task: task, base64: resumeDataBase64)
                let queuedRow = StoredTaskRow(
                    taskId: task.taskId,
                    group: task.group,
                    host: getHost(task),
                    taskType: task.taskType,
                    parentTaskId: compositeParentId(task: task),
                    priority: task.priority,
                    creationTime: task.creationTime,
                    state: .queued,
                    generation: newGeneration,
                    taskJson: taskJson,
                    notificationConfigJson: notifJson,
                    resumeDataJson: resumeJson,
                    retryHighWaterBytes: candidate.row?.retryHighWaterBytes ?? 0,
                    retryTotalUsed: candidate.row?.retryTotalUsed ?? 0,
                    tempFilePath: candidate.row?.tempFilePath,
                    createdAtMs: nowMs,
                    updatedAtMs: nowMs
                )
                taskStore.upsertTask(queuedRow)
                if providesStatusUpdates(downloadTask: task) {
                    emitStatus(task: task, status: .enqueued, notificationConfigJson: notifJson)
                }
            } else {
                let runningRow = StoredTaskRow(
                    taskId: task.taskId,
                    group: task.group,
                    host: getHost(task),
                    taskType: task.taskType,
                    parentTaskId: compositeParentId(task: task),
                    priority: task.priority,
                    creationTime: task.creationTime,
                    state: .running,
                    generation: newGeneration,
                    taskJson: taskJson,
                    notificationConfigJson: notifJson,
                    resumeDataJson: nil,
                    retryHighWaterBytes: candidate.row?.retryHighWaterBytes ?? 0,
                    retryTotalUsed: candidate.row?.retryTotalUsed ?? 0,
                    tempFilePath: candidate.row?.tempFilePath,
                    createdAtMs: candidate.row?.createdAtMs ?? nowMs,
                    updatedAtMs: nowMs
                )
                taskStore.upsertTask(runningRow)
                // If resuming a download with resumeData, set earliestBeginDate = Date() so
                // willBeginDelayedRequest applies the new allowsCellularAccess setting.
                let earliestDate: Date? = !resumeDataBase64.isEmpty ? Date() : nil
                let result = await dispatcher.dispatch(
                    task: task,
                    generation: newGeneration,
                    notificationConfigJsonString: notifJson,
                    resumeDataAsBase64String: resumeDataBase64,
                    earliestBeginDate: earliestDate,
                    skipEnqueuedStatusUpdate: false
                )
                if let updatedTask = result.updatedTask {
                    updateModifiedTaskSync(updatedTask, generation: newGeneration)
                }
                if !result.success {
                    _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: newGeneration)
                    emitStatus(
                        task: task,
                        status: .failed,
                        taskException: TaskException(type: .general, description: "WiFi re-enqueue failed"),
                        notificationConfigJson: notifJson
                    )
                } else {
                    emitEnqueuedStatus(task: task, notificationConfigJsonString: notifJson, notifyGroup: false)
                    await registerEnqueue(task: task, notificationConfigJsonString: notifJson, success: true)
                }
            }
        }

        if holdingQueueConfig.isActive {
            await advanceQueue()
        }
    }

    // MARK: - Queue Advancement & Watchdog

    nonisolated func scheduleAdvanceQueue() {
        _Concurrency.Task {
            await self.advanceQueue()
        }
    }

    func advanceQueue() async {
        needsAnotherAdvance = true
        scheduleWatchdogIfNeeded()
        if isAdvancingQueue {
            return
        }
        isAdvancingQueue = true
        defer {
            isAdvancingQueue = false
            scheduleWatchdogIfNeeded()
        }

        while needsAnotherAdvance {
            needsAnotherAdvance = false
            let queued = taskStore.queryQueuedMeta()
            guard !queued.isEmpty else { break }
            let running = taskStore.queryTasks(states: [.running], includeChildren: true)
            let selectedIds = SlotScheduler.selectNextToStart(
                config: holdingQueueConfig,
                queued: queued,
                running: running
            )
            if selectedIds.isEmpty {
                break
            }
            for taskId in selectedIds {
                guard let prevRow = taskStore.getTask(taskId: taskId),
                      prevRow.state == .queued,
                      let bumped = taskStore.transitionTask(
                        taskId: taskId,
                        expectedState: .queued,
                        expectedGeneration: prevRow.generation,
                        transform: { existing in
                            var copy = existing
                            copy.state = .running
                            copy.generation += 1
                            copy.resumeDataJson = nil
                            copy.updatedAtMs = Self.nowMs()
                            return copy
                        }
                      ),
                      let task = taskFrom(jsonString: bumped.taskJson) else {
                    continue
                }
                let resumeBase64 = Self.extractBase64(fromResumeDataJson: prevRow.resumeDataJson)
                let result = await dispatcher.dispatch(
                    task: task,
                    generation: bumped.generation,
                    notificationConfigJsonString: bumped.notificationConfigJson,
                    resumeDataAsBase64String: resumeBase64,
                    earliestBeginDate: nil,
                    skipEnqueuedStatusUpdate: true
                )
                if let updatedTask = result.updatedTask {
                    updateModifiedTaskSync(updatedTask, generation: bumped.generation)
                }
                if result.success {
                    await registerEnqueue(
                        task: task,
                        notificationConfigJsonString: bumped.notificationConfigJson,
                        success: true
                    )
                } else {
                    handlePromotedDispatchFailure(row: bumped, task: task)
                    needsAnotherAdvance = true
                }
            }
        }
    }

    private func handlePromotedDispatchFailure(row: StoredTaskRow, task: Task) {
        guard let deleted = deleteTaskIfGenerationMatches(taskId: row.taskId, expectedGeneration: row.generation) else {
            return
        }
        cleanTempUploadFile(taskId: row.taskId, storedPath: deleted.tempFilePath)
        registry.removeState(taskId: row.taskId)
        registry.setCanResume(taskId: row.taskId, canResume: false)
        let exception = TaskException(type: .general, description: "Delayed or retried enqueue failed")
        emitFinalProgress(task: task, status: .failed)
        let statusUpdate = emitStatus(
            task: task,
            status: .failed,
            taskException: exception,
            notificationConfigJson: row.notificationConfigJson
        )
        let depResult = dependencyEvaluator.onTaskFinalStatus(taskId: row.taskId, status: .failed, nowMs: Self.nowMs())
        schedulePostCompletionFollowups(
            taskId: row.taskId,
            finalStatus: .failed,
            statusUpdateForCallback: statusUpdate,
            launchDependents: depResult.toLaunch,
            cancelDependents: depResult.toCancel,
            expiredDependents: depResult.expired,
            triggerQueueAdvance: false
        )
        _Concurrency.Task {
            await registerEnqueue(task: task, notificationConfigJsonString: row.notificationConfigJson, success: false)
        }
    }

    private func scheduleWatchdogIfNeeded() {
        guard enableWatchdog else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        guard holdingQueueConfig.isActive && taskStore.countTasks(state: .queued) > 0 else {
            return
        }
        watchdogTask = _Concurrency.Task { [weak self] in
            do {
                try await _Concurrency.Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            if _Concurrency.Task.isCancelled { return }
            await self?.onWatchdogFired()
        }
    }

    private func onWatchdogFired() async {
        guard holdingQueueConfig.isActive else { return }
        let queuedCount = taskStore.countTasks(state: .queued)
        guard queuedCount > 0 else { return }

        // Clean up any stale .running rows whose URLSessionTask & ParallelDownloader vanished
        let runningRows = taskStore.queryTasks(states: [.running], includeChildren: false)
        if !runningRows.isEmpty {
            let liveTasks = await dispatcher.allSessionTasks()
            let liveSessionIds = Set(liveTasks.compactMap { urlTask -> String? in
                guard urlTask.state != .completed else { return nil }
                return TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry)?.task.taskId
            })
            for row in runningRows where row.taskType != "LogicalTask" {
                let hasParallel = ParallelDownloader.getDownload(for: row.taskId) != nil
                if !hasParallel && !liveSessionIds.contains(row.taskId) {
                    _ = deleteTaskIfGenerationMatches(taskId: row.taskId, expectedGeneration: row.generation)
                }
            }
        }
        await advanceQueue()
    }

    // MARK: - Notification & External Hooks

    nonisolated func updateTempFilePath(taskId: String, path: String) {
        if let existing = taskStore.getTask(taskId: taskId) {
            _ = taskStore.transitionTask(taskId: taskId, expectedGeneration: existing.generation) { row in
                var copy = row
                copy.tempFilePath = path
                copy.updatedAtMs = Self.nowMs()
                return copy
            }
        } else {
            NativeStore.shared.put(namespace: .tempUploadFiles, key: taskId, payload: path)
        }
    }

    nonisolated func removeTempUploadFile(taskId: String) {
        let rowPath = taskStore.getTask(taskId: taskId)?.tempFilePath
        let legacyPath = NativeStore.shared.delete(namespace: .tempUploadFiles, key: taskId)
        cleanTempUploadFile(taskId: taskId, storedPath: rowPath ?? legacyPath)
    }

    nonisolated func onParallelTaskFinished() {
        scheduleAdvanceQueue()
    }

    func onExternalStatusUpdate(
        task: Task,
        status: TaskStatus,
        taskException: TaskException? = nil,
        responseBody: String? = nil,
        responseHeaders: [AnyHashable: Any]? = nil,
        responseStatusCode: Int? = nil,
        mimeType: String? = nil,
        charSet: String? = nil
    ) {
        completeTransferSync(
            task: task,
            generation: nil,
            status: status,
            taskException: taskException,
            responseBody: responseBody,
            responseHeaders: responseHeaders,
            responseStatusCode: responseStatusCode,
            mimeType: mimeType,
            charSet: charSet
        )
    }

    // MARK: - Private Helpers

    private func enqueueScheduled(
        task: Task,
        taskJsonString: String,
        notificationConfigJsonString: String?,
        earliestDate: Date,
        skipEnqueuedStatusUpdate: Bool,
        nowMs: Int64
    ) async -> Bool {
        let isLogical = isLogicalTask(task: task)
        if isLogical {
            guard let protocolName = task.protocolName,
                  !protocolName.isEmpty,
                  LogicalTaskManager.shared.hasHandler(for: protocolName) else {
                os_log("Cannot schedule LogicalTask %@: missing protocol or unregistered handler", log: log, type: .error, task.taskId)
                return false
            }
        } else if validateUrl(task) == nil {
            os_log("Invalid url for scheduled task %@: %@", log: log, type: .info, task.taskId, task.url)
            return false
        }

        let earliestMs = Int64((earliestDate.timeIntervalSince1970 * 1000.0).rounded())
        let gen = nextGeneration(for: task.taskId)
        let row = StoredTaskRow(
            taskId: task.taskId,
            group: task.group,
            host: getHost(task),
            taskType: task.taskType,
            parentTaskId: compositeParentId(task: task),
            priority: task.priority,
            creationTime: task.creationTime,
            state: .scheduled,
            generation: gen,
            taskJson: taskJsonString,
            notificationConfigJson: notificationConfigJsonString,
            nextRunAtMs: earliestMs,
            createdAtMs: nowMs,
            updatedAtMs: nowMs
        )
        taskStore.upsertTask(row)

        if !skipEnqueuedStatusUpdate {
            emitEnqueuedStatus(task: task, notificationConfigJsonString: notificationConfigJsonString, notifyGroup: true)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
        }

        let dispatched: Bool
        if isLogical {
            dispatched = await dispatcher.dispatchLogicalSentinel(
                task: task,
                generation: gen,
                earliestBeginDate: earliestDate
            )
        } else {
            let result = await dispatcher.dispatch(
                task: task,
                generation: gen,
                notificationConfigJsonString: notificationConfigJsonString,
                resumeDataAsBase64String: "",
                earliestBeginDate: earliestDate,
                skipEnqueuedStatusUpdate: true
            )
            if let updated = result.updatedTask {
                updateModifiedTaskSync(updated, generation: gen)
            }
            dispatched = result.success
        }

        if !dispatched {
            _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen)
            return false
        }
        return true
    }

    private func commitAndDispatchImmediate(
        task: Task,
        taskJsonString: String,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        isResume: Bool,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool,
        nowMs: Int64
    ) async -> Bool {
        let previousRow = taskStore.getTask(taskId: task.taskId)
        let generation = (previousRow?.generation ?? 0) + 1
        let isEffectiveResume = isParallelDownloadTask(task: task)
            ? !resumeDataAsBase64String.isEmpty
            : (!resumeDataAsBase64String.isEmpty && Data(base64Encoded: resumeDataAsBase64String) != nil)
        let verb = isEffectiveResume ? "Enqueueing (to resume)" : "Enqueueing"
        os_log("%@ task with id %@", log: log, type: .info, verb, task.taskId)

        registry.clearCanResume(taskId: task.taskId, completeWaitersWith: false)
        NativeStore.shared.deletePausedTask(taskId: task.taskId)
        NativeStore.shared.deleteResumeData(taskId: task.taskId)

        let row = StoredTaskRow(
            taskId: task.taskId,
            group: task.group,
            host: getHost(task),
            taskType: task.taskType,
            parentTaskId: compositeParentId(task: task),
            priority: task.priority,
            creationTime: task.creationTime,
            state: .running,
            generation: generation,
            taskJson: taskJsonString,
            notificationConfigJson: notificationConfigJsonString,
            resumeDataJson: nil,
            retryHighWaterBytes: previousRow?.retryHighWaterBytes ?? 0,
            retryTotalUsed: previousRow?.retryTotalUsed ?? 0,
            tempFilePath: previousRow?.tempFilePath,
            createdAtMs: previousRow?.createdAtMs ?? nowMs,
            updatedAtMs: nowMs
        )
        taskStore.upsertTask(row)

        let result = await dispatcher.dispatch(
            task: task,
            generation: generation,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: resumeDataAsBase64String,
            earliestBeginDate: earliestBeginDate,
            skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
        )
        if let updatedTask = result.updatedTask {
            updateModifiedTaskSync(updatedTask, generation: generation)
        }
        if !result.success {
            // Rollback: restore previous paused/failedResumable row if applicable, otherwise delete row
            if let previousRow,
               (previousRow.state == .paused || previousRow.state == .failedResumable) {
                var restored = previousRow
                restored.generation = generation + 1
                if isEffectiveResume && restored.resumeDataJson == nil {
                    restored.resumeDataJson = encodeResumeDataJson(task: task, base64: resumeDataAsBase64String)
                }
                taskStore.upsertTask(restored)
            } else if isEffectiveResume && !resumeDataAsBase64String.isEmpty {
                saveResumeDataSync(task: task, base64: resumeDataAsBase64String)
            } else {
                _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: generation)
            }
            return false
        }

        if !skipEnqueuedStatusUpdate && !isParallelDownloadTask(task: task) {
            emitEnqueuedStatus(task: task, notificationConfigJsonString: notificationConfigJsonString, notifyGroup: false)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
        } else if !skipEnqueuedStatusUpdate && isParallelDownloadTask(task: task) {
            // ParallelDownloadTask emits .enqueued after its HEAD probe succeeds inside scheduleParallelDownload,
            // or if it returns true, registerEnqueue is called here.
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
        }
        return true
    }

    private func bumpOrRemoveExistingInactiveRow(taskId: String) async {
        guard let existing = taskStore.getTask(taskId: taskId) else { return }
        switch existing.state {
        case .retrying, .scheduled, .dependent, .paused, .failedResumable:
            let wasScheduledOrRetrying = (existing.state == .retrying || existing.state == .scheduled)
            _ = taskStore.deleteTask(taskId: taskId)
            cleanTempUploadFile(taskId: taskId, storedPath: existing.tempFilePath)
            registry.removeState(taskId: taskId)
            if wasScheduledOrRetrying {
                await cancelMatchingSessionTasks(taskIds: [taskId])
            }
        case .queued, .running:
            break
        }
    }

    private func collectExternalActiveIds(for task: Task) async -> Set<String> {
        guard let rawDeps = task.options?.startAfterTaskIds, !rawDeps.isEmpty else {
            return []
        }
        var active = Set<String>()
        for depId in rawDeps where !depId.isEmpty {
            if let existing = taskStore.getTask(taskId: depId),
               (TaskStoreConstants.activeStates.contains(existing.state) ||
                (existing.state == .paused && existing.taskType == "LogicalTask")) {
                active.insert(depId)
            } else if await dispatcher.externalActiveCheck(taskId: depId) {
                active.insert(depId)
            }
        }
        return active
    }

    private func cancelMatchingSessionTasks(taskIds: Set<String>) async {
        guard !taskIds.isEmpty else { return }
        for urlTask in await dispatcher.allSessionTasks() {
            guard let parsed = TaskDescriptionCodec.parse(urlTask.taskDescription) else { continue }
            switch parsed {
            case .v2(let taskId, _, _), .legacySentinel(let taskId):
                if taskIds.contains(taskId) {
                    urlTask.cancel()
                }
            case .legacyTask(let legacyTask, _):
                if taskIds.contains(legacyTask.taskId) {
                    urlTask.cancel()
                }
            }
        }
    }

    private func findSessionDownloadTask(taskId: String, expectedGeneration: Int64?) async -> URLSessionDownloadTask? {
        for urlTask in await dispatcher.allSessionTasks() where (urlTask.state == .running || urlTask.state == .suspended) {
            if let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry),
               resolved.task.taskId == taskId,
               expectedGeneration == nil || resolved.generation == expectedGeneration {
                return urlTask as? URLSessionDownloadTask
            }
        }
        return nil
    }

    private nonisolated func shouldSchedule(task: Task, nowMs: Int64) -> Date? {
        guard let earliestMs = task.options?.earliestStartTime else { return nil }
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
        guard earliestMs > nowMs else { return nil }
        return Date(timeIntervalSince1970: Double(earliestMs) / 1000.0)
    }

    private func shouldSkipExistingFile(task: Task) -> Bool {
        let skipThreshold = UserDefaults.standard.object(forKey: BDPlugin.keyConfigSkipExistingFiles) as? Int ?? -1
        guard skipThreshold != -1 && task.filename != "?" else { return false }
        guard let path = getFilePath(for: task), FileManager.default.fileExists(atPath: path) else {
            return false
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let fileSize = attributes[.size] as? Int64 {
            return skipThreshold == 0 || fileSize > Int64(skipThreshold) * 1024 * 1024
        }
        return false
    }

    private nonisolated func nextGeneration(for taskId: String) -> Int64 {
        (taskStore.getTask(taskId: taskId)?.generation ?? 0) + 1
    }

    @discardableResult
    private nonisolated func deleteTaskIfGenerationMatches(taskId: String, expectedGeneration: Int64) -> StoredTaskRow? {
        do {
            return try taskStore.inTransaction {
                guard let existing = taskStore.getTask(taskId: taskId),
                      existing.generation == expectedGeneration else {
                    return nil
                }
                return taskStore.deleteTask(taskId: taskId)
            }
        } catch {
            os_log("TaskCoordinator deleteTaskIfGenerationMatches error: %@", log: log, type: .error, error.localizedDescription)
            return nil
        }
    }

    private nonisolated func encodeResumeDataJson(
        task: Task,
        base64: String,
        allowEmpty: Bool = false
    ) -> String? {
        guard allowEmpty || !base64.isEmpty else { return nil }
        let resumeData = ResumeData(task: task, data: base64)
        guard let data = try? JSONEncoder().encode(resumeData) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func extractBase64(fromResumeDataJson json: String?) -> String {
        guard let json,
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ResumeData.self, from: data) else {
            return ""
        }
        return decoded.data
    }

    private nonisolated func cleanTempUploadFile(taskId: String, storedPath: String?) {
        let legacyPath = NativeStore.shared.delete(namespace: .tempUploadFiles, key: taskId)
        for path in Set([storedPath, legacyPath].compactMap { $0 }) where !path.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private nonisolated func emitEnqueuedStatus(
        task: Task,
        notificationConfigJsonString: String?,
        notifyGroup: Bool
    ) {
        if chunkParentId(task: task) != nil {
            return
        }
        _ = notifyGroup
        emitStatus(task: task, status: .enqueued, notificationConfigJson: notificationConfigJsonString)
    }

    private nonisolated func emitRunningStatusAndInitialProgress(
        task: Task,
        notificationConfigJson: String?
    ) {
        if let chunkParent = chunkParentId(task: task) {
            ParallelDownloader.getDownload(for: chunkParent)?.chunkStatusUpdate(
                chunkTaskId: task.taskId,
                status: .running,
                taskException: nil,
                responseBody: nil
            )
            return
        }
        emitStatus(task: task, status: .running, notificationConfigJson: notificationConfigJson)
        if providesProgressUpdates(task: task) {
            if let nativeProgress = BDPlugin.onNativeTaskProgressChange {
                nativeProgress(task, 0.0)
            }
            outbox.enqueueProgressUpdate(
                task: task,
                progress: 0.0,
                expectedFileSize: -1,
                networkSpeed: -1.0,
                timeRemainingMillis: -1000
            )
        }
        if let notifJson = notificationConfigJson,
           let notifConfig = notificationConfigFrom(jsonString: notifJson) {
            updateNotification(task: task, notificationType: .running, notificationConfig: notifConfig)
        }
    }

    private nonisolated func emitFinalProgress(task: Task, status: TaskStatus) {
        let sentinel: Double? = switch status {
        case .complete: 1.0
        case .failed: -1.0
        case .canceled: -2.0
        case .notFound: -3.0
        case .paused: -5.0
        default: nil
        }
        guard let progress = sentinel else { return }
        if let nativeProgress = BDPlugin.onNativeTaskProgressChange {
            nativeProgress(task, progress)
        }
        if providesProgressUpdates(task: task) {
            outbox.enqueueProgressUpdate(
                task: task,
                progress: progress,
                expectedFileSize: -1,
                networkSpeed: -1.0,
                timeRemainingMillis: -1000
            )
        }
    }

    @discardableResult
    private nonisolated func emitStatus(
        task: Task,
        status: TaskStatus,
        taskException: TaskException? = nil,
        responseBody: String? = nil,
        responseHeaders: [AnyHashable: Any]? = nil,
        responseStatusCode: Int? = nil,
        mimeType: String? = nil,
        charSet: String? = nil,
        notificationConfigJson: String? = nil
    ) -> TaskStatusUpdate {
        _ = notificationConfigJson
        let finalResponseStatusCode = (status == .complete || status == .notFound) ? responseStatusCode : nil
        let finalTaskException = taskException ?? TaskException(type: .general, httpResponseCode: -1, description: "")
        let statusUpdate: TaskStatusUpdate = isFinalState(status: status)
            ? TaskStatusUpdate(
                task: task,
                taskStatus: status,
                exception: status == .failed ? finalTaskException : nil,
                responseBody: responseBody,
                responseStatusCode: finalResponseStatusCode,
                responseHeaders: lowerCasedStringStringMap(responseHeaders),
                mimeType: mimeType,
                charSet: charSet
            )
            : TaskStatusUpdate(task: task, taskStatus: status)
        if let nativeStatus = BDPlugin.onNativeTaskStatusChange {
            nativeStatus(task, statusUpdate)
        }
        if providesStatusUpdates(downloadTask: task) {
            outbox.enqueueStatusUpdate(task: task, statusUpdate: statusUpdate)
        }
        return statusUpdate
    }

    private nonisolated static func emitCanceledForRemovedRow(
        _ row: StoredTaskRow,
        registry: ActiveTransferRegistry,
        outbox: EventOutbox
    ) {
        guard let task = taskFrom(jsonString: row.taskJson) else { return }
        registry.clearCanResume(taskId: task.taskId, completeWaitersWith: false)
        registry.removeState(taskId: task.taskId)
        if providesProgressUpdates(task: task) {
            outbox.enqueueProgressUpdate(
                task: task,
                progress: -2.0,
                expectedFileSize: -1,
                networkSpeed: -1.0,
                timeRemainingMillis: -1000
            )
        }
        let statusUpdate = TaskStatusUpdate(
            task: task,
            taskStatus: .canceled,
            exception: nil,
            responseBody: nil,
            responseStatusCode: nil,
            responseHeaders: nil,
            mimeType: nil,
            charSet: nil
        )
        if let nativeStatus = BDPlugin.onNativeTaskStatusChange {
            nativeStatus(task, statusUpdate)
        }
        if providesStatusUpdates(downloadTask: task) {
            outbox.enqueueStatusUpdate(task: task, statusUpdate: statusUpdate)
        }
        if let notifJson = row.notificationConfigJson,
           let config = notificationConfigFrom(jsonString: notifJson) {
            updateNotification(task: task, notificationType: .canceled, notificationConfig: config)
        }
    }

    private nonisolated func schedulePostCompletionFollowups(
        taskId: String,
        finalStatus: TaskStatus,
        statusUpdateForCallback: TaskStatusUpdate? = nil,
        launchDependents: [StoredTaskRow],
        cancelDependents: [StoredTaskRow],
        expiredDependents: [StoredTaskRow],
        triggerQueueAdvance: Bool = true
    ) {
        for expired in expiredDependents {
            Self.emitCanceledForRemovedRow(expired, registry: registry, outbox: outbox)
        }
        for canceledDep in cancelDependents {
            Self.emitCanceledForRemovedRow(canceledDep, registry: registry, outbox: outbox)
        }

        let hasFinishedCallback = statusUpdateForCallback?.task.options?.hasOnFinishedCallback() == true
        let needsAsyncWork = hasFinishedCallback || !launchDependents.isEmpty || triggerQueueAdvance
        guard needsAsyncWork else { return }

        UrlSessionDelegate.enterPendingBackgroundCallback()
        _Concurrency.Task { [weak self] in
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let self else { return }

            if let update = statusUpdateForCallback, update.task.options?.hasOnFinishedCallback() == true {
                if !(await invokeOnTaskFinishedCallback(taskStatusUpdate: update)) {
                    os_log("Could not invoke onTaskFinishedCallback", log: log, type: .error)
                }
            }

            for readyRow in launchDependents {
                await self.launchDependentRow(readyRow)
            }

            if triggerQueueAdvance {
                await self.advanceQueue()
            }
        }
    }

    private func launchDependentRow(_ row: StoredTaskRow) async {
        // Re-check row wasn't canceled while queued for launch
        guard let current = taskStore.getTask(taskId: row.taskId),
              current.state == .dependent,
              current.generation == row.generation,
              let task = taskFrom(jsonString: current.taskJson) else {
            return
        }

        let nowMs = Self.nowMs()
        if let earliestDate = shouldSchedule(task: task, nowMs: nowMs) {
            let ok = await enqueueScheduled(
                task: task,
                taskJsonString: current.taskJson,
                notificationConfigJsonString: current.notificationConfigJson,
                earliestDate: earliestDate,
                skipEnqueuedStatusUpdate: true,
                nowMs: nowMs
            )
            if !ok {
                emitDependentLaunchFailure(row: current, task: task)
            }
            return
        }

        if isLogicalTask(task: task) {
            _ = deleteTaskIfGenerationMatches(taskId: current.taskId, expectedGeneration: current.generation)
            let ok = await LogicalTaskManager.shared.enqueue(
                taskJsonString: current.taskJson,
                notificationConfigJsonString: current.notificationConfigJson,
                skipEnqueuedStatusUpdate: true
            )
            if !ok {
                emitDependentLaunchFailure(row: current, task: task)
            }
            return
        }

        if holdingQueueConfig.isActive {
            let moved = taskStore.transitionTask(
                taskId: current.taskId,
                expectedState: .dependent,
                expectedGeneration: current.generation
            ) { existing in
                var copy = existing
                copy.state = .queued
                copy.generation += 1
                copy.depRequiresStatus = nil
                copy.depMatchedAny = false
                copy.updatedAtMs = nowMs
                return copy
            }
            if moved != nil {
                await advanceQueue()
            }
            return
        }

        let ok = await commitAndDispatchImmediate(
            task: task,
            taskJsonString: current.taskJson,
            notificationConfigJsonString: current.notificationConfigJson,
            resumeDataAsBase64String: "",
            isResume: false,
            earliestBeginDate: nil,
            skipEnqueuedStatusUpdate: true,
            nowMs: nowMs
        )
        if !ok {
            _ = deleteTaskIfGenerationMatches(taskId: current.taskId, expectedGeneration: current.generation)
            emitDependentLaunchFailure(row: current, task: task)
        }
    }

    private func emitDependentLaunchFailure(row: StoredTaskRow, task: Task) {
        let exception = TaskException(
            type: .general,
            httpResponseCode: -1,
            description: "Could not start dependent taskId \(task.taskId)"
        )
        completeTransferSync(
            task: task,
            generation: nil,
            status: .failed,
            taskException: exception,
            notificationConfigJson: row.notificationConfigJson,
            suppressRetry: true
        )
    }
}

