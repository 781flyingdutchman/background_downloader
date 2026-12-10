//
//  HoldingQueue.swift
//  background_downloader
//
//  Created by Bram on 3/16/24.
//

import Foundation
import os.log

/**
 * Queue that holds [EnqueueItem] items in persistent SQLite storage before they are
 * actually enqueued as a URLSessionTask.
 *
 * Configure [maxConcurrent], [maxConcurrentByHost] and [maxConcurrentByGroup] to limit which items
 * can be enqueued simultaneously.
 */
actor HoldingQueue {
    var maxConcurrent: Int
    var maxConcurrentByHost: Int
    var maxConcurrentByGroup: Int

    private let store = NativeStore.shared
    private var enqueuedTaskIds = Set<String>()
    private var taskIdsHoldingSlot = Set<String>()
    private var inFlightEnqueueMeta = [String: (host: String, group: String)]()
    private var canceledInFlightIds = Set<String>()

    private var concurrent = 0
    private var concurrentByHost = [String: Int]()
    private var concurrentByGroup = [String: Int]()

    private var hasInitializedState = false
    private var isClosed = false
    private var isProcessingQueue = false
    private var needsAnotherPass = false
    private var timerTask: _Concurrency.Task<Void, Never>? = nil

    init(
        maxConcurrent: Int = 1_000_000,
        maxConcurrentByHost: Int = 1_000_000,
        maxConcurrentByGroup: Int = 1_000_000
    ) {
        self.maxConcurrent = maxConcurrent
        self.maxConcurrentByHost = maxConcurrentByHost
        self.maxConcurrentByGroup = maxConcurrentByGroup
    }

    func configure(maxConcurrent: Int, maxConcurrentByHost: Int, maxConcurrentByGroup: Int) async {
        self.maxConcurrent = maxConcurrent
        self.maxConcurrentByHost = maxConcurrentByHost
        self.maxConcurrentByGroup = maxConcurrentByGroup
        if !hasInitializedState {
            hasInitializedState = true
            await calculateState()
        }
        advanceQueue()
    }

    func shutdown() {
        isClosed = true
        timerTask?.cancel()
        timerTask = nil
    }

    /// Stops background processing and immediately flushes all remaining held items
    /// directly to URLSession, skipping duplicate `.enqueued` status emissions.
    func shutdownAndDrain() async {
        shutdown()
        let remaining = store.allOrdered()
        if !remaining.isEmpty {
            _ = store.deleteAll(remaining.map { $0.task.taskId })
        }
        for item in remaining {
            enqueuedTaskIds.remove(item.task.taskId)
        }
        for item in remaining {
            await item.enqueue(skipEnqueuedStatusUpdate: true)
        }
    }

    func isEnqueued(_ taskId: String) -> Bool {
        return enqueuedTaskIds.contains(taskId)
    }

    /// Attempts to claim a concurrency slot immediately without queueing; if capacity or
    /// queue fairness prevents immediate execution, enqueues [item] instead and returns `false`.
    func tryAcquireSlotOrEnqueue(item: EnqueueItem, beforeAdvance: (() -> Void)? = nil) async -> Bool {
        guard !isClosed else { return true }
        if !hasInitializedState {
            hasInitializedState = true
            await calculateState()
        }
        let host = getHost(item.task)
        let group = item.task.group
        if store.count() == 0 &&
            concurrent < maxConcurrent &&
            (concurrentByHost[host] ?? 0) < maxConcurrentByHost &&
            (concurrentByGroup[group] ?? 0) < maxConcurrentByGroup &&
            !taskIdsHoldingSlot.contains(item.task.taskId) {
            reserveSlot(taskId: item.task.taskId, host: host, group: group)
            enqueuedTaskIds.insert(item.task.taskId)
            beforeAdvance?()
            await registerEnqueue(
                task: item.task,
                notificationConfigJsonString: item.notificationConfigJsonString,
                success: true
            )
            return true
        }
        await add(item: item, beforeAdvance: beforeAdvance)
        return false
    }

    /**
     * Add [EnqueueItem] [item] to the queue and advance the queue if possible.
     *
     * Invokes [beforeAdvance] after persisting the item and before advancing the queue
     * so callers can emit `TaskStatus.enqueued` strictly prior to `TaskStatus.running`.
     */
    func add(item: EnqueueItem, beforeAdvance: (() -> Void)? = nil) async {
        guard !isClosed else { return }
        let existed = store.put(item)
        enqueuedTaskIds.insert(item.task.taskId)
        beforeAdvance?()
        if !existed {
            await registerEnqueue(
                task: item.task,
                notificationConfigJsonString: item.notificationConfigJsonString,
                success: true
            )
        }
        advanceQueue()
    }

    /**
     * Signals to the holdingQueue that a [task] has finished.
     *
     * Adjusts the state variables and advances the queue.
     */
    func taskFinished(_ task: Task) {
        releaseSlot(taskId: task.taskId, host: getHost(task), group: task.group)
        enqueuedTaskIds.remove(task.taskId)
        advanceQueue()
    }

    /**
     * Removes a held task matching [taskId], emits empty resume data if needed, and emits [TaskStatus.paused].
     *
     * Returns `true` if the task was waiting in the holding queue and paused.
     */
    func pauseTask(taskId: String) -> Bool {
        guard let existing = store.get(taskId) else {
            return false
        }
        guard existing.task.allowPause, isDownloadTask(task: existing.task), existing.task.post == nil else {
            return false
        }
        guard let item = store.delete(taskId) else {
            return false
        }
        enqueuedTaskIds.remove(taskId)
        let resumeData = Data(base64Encoded: item.resumeDataAsBase64String) ?? Data()
        _ = processResumeData(task: item.task, resumeData: resumeData)
        processStatusUpdate(task: item.task, status: .paused)
        os_log("Paused held task with id %@", log: log, type: .info, taskId)
        scheduleWatchdogIfNeeded()
        return true
    }

    /**
     * Removes all [EnqueueItem] where their taskId is in [taskIds], sends a
     * [TaskStatus.canceled] update and returns a list of
     * taskIds that were cancelled this way.
     */
    func cancelTasksWithIds(_ taskIds: [String]) -> [String] {
        var canceledIds = [String]()
        let removedFromStore = store.deleteAll(taskIds)
        for item in removedFromStore {
            enqueuedTaskIds.remove(item.task.taskId)
            canceledIds.append(item.task.taskId)
            emitCanceled(for: item)
        }
        // Mark any in-flight item for cancellation; actual emit/release happens cleanly in
        // isCanceledBeforeStart or handleEnqueueResult so slow callbacks cannot race.
        for taskId in taskIds where inFlightEnqueueMeta[taskId] != nil && !canceledIds.contains(taskId) {
            if canceledInFlightIds.insert(taskId).inserted {
                enqueuedTaskIds.remove(taskId)
                canceledIds.append(taskId)
            }
        }
        scheduleWatchdogIfNeeded()
        return canceledIds
    }

    /**
     * Cancel (delete) all [EnqueueItem] matching [group], send a
     * [TaskStatus.canceled] for each and return the number of items cancelled.
     */
    func cancelAllTasks(group: String) -> Int {
        let removed = store.deleteByGroup(group)
        for item in removed {
            enqueuedTaskIds.remove(item.task.taskId)
            emitCanceled(for: item)
        }
        var inFlightCanceledCount = 0
        for (taskId, meta) in inFlightEnqueueMeta where meta.group == group {
            if canceledInFlightIds.insert(taskId).inserted {
                enqueuedTaskIds.remove(taskId)
                inFlightCanceledCount += 1
            }
        }
        scheduleWatchdogIfNeeded()
        return removed.count + inFlightCanceledCount
    }

    /**
     * Return task matching [taskId], or nil.
     */
    func taskForId(_ taskId: String) -> Task? {
        return store.get(taskId)?.task
    }

    /**
     * Return list of [Task] for this [group]. If [group] is nil all tasks are returned.
     */
    func allTasks(group: String?) -> [Task] {
        return store.allOrdered(group: group).map { $0.task }
    }

    // MARK: - Queue scheduling

    private func advanceQueue() {
        guard !isClosed else { return }
        needsAnotherPass = true
        scheduleWatchdogIfNeeded()
        if isProcessingQueue {
            return
        }
        isProcessingQueue = true
        _Concurrency.Task {
            await self.runProcessLoop()
        }
    }

    private func scheduleWatchdogIfNeeded() {
        timerTask?.cancel()
        timerTask = nil
        guard !isClosed && store.count() > 0 else {
            return
        }
        timerTask = _Concurrency.Task {
            do {
                try await _Concurrency.Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            if _Concurrency.Task.isCancelled { return }
            await self.onWatchdogFired()
        }
    }

    private func onWatchdogFired() async {
        guard !isClosed else { return }
        await calculateState()
        if !isClosed && store.count() > 0 {
            advanceQueue()
        }
    }

    private func runProcessLoop() async {
        if !hasInitializedState {
            hasInitializedState = true
            await calculateState()
        }
        while !isClosed {
            needsAnotherPass = false
            let toEnqueue = collectReadyItemsLocked()
            if !toEnqueue.isEmpty {
                for item in toEnqueue {
                    _Concurrency.Task {
                        await self.executeEnqueue(item)
                    }
                }
            }
            if !needsAnotherPass {
                break
            }
        }
        isProcessingQueue = false
        scheduleWatchdogIfNeeded()
    }

    private func collectReadyItemsLocked() -> [EnqueueItem] {
        guard !isClosed, concurrent < maxConcurrent else {
            return []
        }
        let candidates = store.peekMetaOrdered()
        guard !candidates.isEmpty else {
            return []
        }
        var itemsToEnqueue = [EnqueueItem]()
        var selectedIds = [String]()
        for meta in candidates {
            if concurrent >= maxConcurrent {
                break
            }
            if (concurrentByHost[meta.host] ?? 0) < maxConcurrentByHost &&
                (concurrentByGroup[meta.group] ?? 0) < maxConcurrentByGroup &&
                !taskIdsHoldingSlot.contains(meta.taskId) {
                reserveSlot(taskId: meta.taskId, host: meta.host, group: meta.group)
                inFlightEnqueueMeta[meta.taskId] = (host: meta.host, group: meta.group)
                selectedIds.append(meta.taskId)
                if let item = store.get(meta.taskId) {
                    itemsToEnqueue.append(item)
                } else {
                    inFlightEnqueueMeta.removeValue(forKey: meta.taskId)
                    releaseSlot(taskId: meta.taskId, host: meta.host, group: meta.group)
                    enqueuedTaskIds.remove(meta.taskId)
                }
            }
        }
        if !selectedIds.isEmpty {
            _ = store.deleteAll(selectedIds)
        }
        return itemsToEnqueue
    }

    private func executeEnqueue(_ item: EnqueueItem) async {
        if isCanceledBeforeStart(item) {
            return
        }
        let success = await BDPlugin.instance.doEnqueue(
            taskJsonString: jsonStringFor(task: item.task) ?? "",
            notificationConfigJsonString: item.notificationConfigJsonString,
            resumeDataAsBase64String: item.resumeDataAsBase64String,
            skipEnqueuedStatusUpdate: true
        )
        await handleEnqueueResult(item: item, success: success)
    }

    private func isCanceledBeforeStart(_ item: EnqueueItem) -> Bool {
        let taskId = item.task.taskId
        if canceledInFlightIds.remove(taskId) != nil {
            if let meta = inFlightEnqueueMeta.removeValue(forKey: taskId) {
                releaseSlot(taskId: taskId, host: meta.host, group: meta.group)
            }
            enqueuedTaskIds.remove(taskId)
            emitCanceled(for: item)
            advanceQueue()
            return true
        }
        return false
    }

    private func handleEnqueueResult(item: EnqueueItem, success: Bool) async {
        let taskId = item.task.taskId
        let wasCanceled = canceledInFlightIds.remove(taskId) != nil
        let meta = inFlightEnqueueMeta.removeValue(forKey: taskId)
        if !success {
            let host = meta?.host ?? getHost(item.task)
            let group = meta?.group ?? item.task.group
            releaseSlot(taskId: taskId, host: host, group: group)
            enqueuedTaskIds.remove(taskId)
            if wasCanceled {
                emitCanceled(for: item)
            } else {
                os_log("Delayed or retried enqueue failed for taskId %@", log: log, type: .info, taskId)
                processStatusUpdate(
                    task: item.task,
                    status: .failed,
                    taskException: TaskException(type: .general, description: "Delayed or retried enqueue failed")
                )
                await registerEnqueue(
                    task: item.task,
                    notificationConfigJsonString: item.notificationConfigJsonString,
                    success: false
                )
            }
            advanceQueue()
            return
        }
        if wasCanceled {
            BDPlugin.propertyLock.withLock {
                _ = BDPlugin.taskIdsProgrammaticallyCanceledBeforeStart.insert(taskId)
            }
            let host = meta?.host ?? getHost(item.task)
            let group = meta?.group ?? item.task.group
            releaseSlot(taskId: taskId, host: host, group: group)
            enqueuedTaskIds.remove(taskId)
            emitCanceled(for: item)
            let tasks = await UrlSessionDelegate.getAllUrlSessionTasks().filter {
                getTaskFrom(urlSessionTask: $0)?.taskId == taskId
            }
            tasks.forEach { $0.cancel() }
            ParallelDownloader.getDownload(for: taskId)?.cancelTask()
            advanceQueue()
        }
    }

    // MARK: - Slot accounting

    private func reserveSlot(taskId: String, host: String, group: String) {
        guard taskIdsHoldingSlot.insert(taskId).inserted else { return }
        concurrent += 1
        concurrentByHost[host, default: 0] += 1
        concurrentByGroup[group, default: 0] += 1
    }

    private func releaseSlot(taskId: String, host: String, group: String) {
        if taskIdsHoldingSlot.remove(taskId) != nil {
            concurrent = max(0, concurrent - 1)
            if let hostCount = concurrentByHost[host] {
                concurrentByHost[host] = max(0, hostCount - 1)
            }
            if let groupCount = concurrentByGroup[group] {
                concurrentByGroup[group] = max(0, groupCount - 1)
            }
        }
    }

    private func emitCanceled(for item: EnqueueItem) {
        processStatusUpdate(task: item.task, status: .canceled)
        let configString = item.notificationConfigJsonString
            ?? BDPlugin.propertyLock.withLock { BDPlugin.notificationConfigJsonStrings[item.task.taskId] }
        if let configString,
           let config = notificationConfigFrom(jsonString: configString) {
            _Concurrency.Task {
                await updateGroupNotification(task: item.task, notificationType: .canceled, notificationConfig: config)
            }
        }
        os_log("Canceled task with id %@", log: log, type: .info, item.task.taskId)
    }

    /**
     * Calculates [concurrent], [concurrentByHost], and [concurrentByGroup] from active
     * URLSession tasks and any in-flight enqueue items.
     */
    private func calculateState() async {
        UrlSessionDelegate.createUrlSession()
        guard let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks else {
            return
        }
        let retryIds = NativeRetry.allTaskIds()
        let scheduledIds = NativeScheduled.allTaskIds()
        let sessionTasks: [Task] = urlSessionTasks
            .filter { $0.state != .completed }
            .compactMap { getTaskFrom(urlSessionTask: $0) }
            .filter { !retryIds.contains($0.taskId) && !scheduledIds.contains($0.taskId) }
        var seenIds = Set<String>()
        taskIdsHoldingSlot.removeAll()
        concurrent = 0
        concurrentByHost.removeAll()
        concurrentByGroup.removeAll()
        for task in sessionTasks where seenIds.insert(task.taskId).inserted {
            reserveSlot(taskId: task.taskId, host: getHost(task), group: task.group)
        }
        for (taskId, meta) in inFlightEnqueueMeta where seenIds.insert(taskId).inserted {
            reserveSlot(taskId: taskId, host: meta.host, group: meta.group)
        }
    }
}

/**
 * Holds data related to enqueueing a task.
 *
 * Used in the context of changing the RequireWiFi setting (where tasks need to be re-enqueued)
 * and in the context of the [HoldingQueue].
 */
struct EnqueueItem: Comparable {
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
    let created: Date

    init(
        task: Task,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        created: Date = Date()
    ) {
        self.task = task
        self.notificationConfigJsonString = notificationConfigJsonString
        self.resumeDataAsBase64String = resumeDataAsBase64String
        self.created = created
    }

    static func < (lhs: EnqueueItem, rhs: EnqueueItem) -> Bool {
        if lhs.task.priority != rhs.task.priority {
            return lhs.task.priority < rhs.task.priority
        }
        if lhs.created != rhs.created {
            return lhs.created < rhs.created
        }
        return lhs.task.taskId < rhs.task.taskId
    }

    static func == (lhs: EnqueueItem, rhs: EnqueueItem) -> Bool {
        return lhs.task.taskId == rhs.task.taskId
    }

    @discardableResult
    func enqueue(skipEnqueuedStatusUpdate: Bool = false) async -> Bool {
        let success = await BDPlugin.instance.doEnqueue(
            taskJsonString: jsonStringFor(task: task) ?? "",
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: resumeDataAsBase64String,
            skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
        )
        if !success {
            os_log("Delayed or retried enqueue failed for taskId %@", log: log, type: .info, task.taskId)
            processStatusUpdate(
                task: task,
                status: .failed,
                taskException: TaskException(type: .general, description: "Delayed or retried enqueue failed")
            )
            await BDPlugin.currentHoldingQueue()?.taskFinished(task)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: false)
        }
        return success
    }
}
