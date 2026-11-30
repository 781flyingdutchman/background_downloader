//
//  HoldingQueue.swift
//  background_downloader
//
//  Created by Bram on 3/16/24.
//

import Foundation
import os.log

/**
 * Queue that holds [EnqueueItem] items before they are actually enqueued as a URLSessionTask
 *
 * Configure [maxConcurrent], [maxConcurrentByHost] and [maxConcurrentByGroup] to limit which items
 * can be enqueued simultaneously.
 */
actor HoldingQueue {
    var maxConcurrent: Int = 1000000
    var maxConcurrentByHost: Int = 1000000
    var maxConcurrentByGroup: Int = 1000000
    private var enqueuedTaskIds = [String]()

    private var concurrent = 0
    private var concurrentByHost = [String: Int]()
    private var concurrentByGroup = [String: Int]()

    private var queue = [EnqueueItem]()  // Using an array as a substitute for a priority queue

    private var timerTask: _Concurrency.Task<Void, Never>? = nil // for advanceQueue in future

    func configure(maxConcurrent: Int, maxConcurrentByHost: Int, maxConcurrentByGroup: Int) {
        self.maxConcurrent = maxConcurrent
        self.maxConcurrentByHost = maxConcurrentByHost
        self.maxConcurrentByGroup = maxConcurrentByGroup
    }

    func shutdown() {
        timerTask?.cancel()
        timerTask = nil
    }

    func isEnqueued(_ taskId: String) -> Bool {
        return enqueuedTaskIds.contains(taskId)
    }

    /**
     * Add [EnqueueItem] [item] to the queue and advance the queue if possible
     */
    func add(item: EnqueueItem) async {
        queue.append(item)
        queue.sort()
        enqueuedTaskIds.append(item.task.taskId)
        await registerEnqueue(task: item.task,
                              notificationConfigJsonString: item.notificationConfigJsonString,
                              success: true) // for accurate groupnotification count
        advanceQueue()
    }

    /**
     * Signals to the holdingQueue that a [task] has finished
     *
     * Adjusts the state variables and advances the queue
     */
    func taskFinished(_ task: Task) async {
        let host = getHost(task)
        concurrent = max(0, concurrent - 1)
        if let hostCount = concurrentByHost[host] {
            concurrentByHost[host] = max(0, hostCount - 1)
        }
        if let groupCount = concurrentByGroup[task.group] {
            concurrentByGroup[task.group] = max(0, groupCount - 1)
        }
        if let index = enqueuedTaskIds.firstIndex(of: task.taskId) {
            enqueuedTaskIds.remove(at: index)
        }
        advanceQueue()
    }

    /**
     * Removes all [EnqueueItem] where their taskId is in [taskIds], sends a
     * [TaskStatus.canceled] update and returns a list of
     * taskIds that were cancelled this way.
     */
    func cancelTasksWithIds(_ taskIds: [String]) -> [String] {
        let toRemove = queue.filter { taskIds.contains($0.task.taskId) }
        toRemove.forEach { item in
            processStatusUpdate(task: item.task, status: .canceled)
            if let configString = item.notificationConfigJsonString,
               let config = notificationConfigFrom(jsonString: configString) {
                _Concurrency.Task {
                    await updateGroupNotification(task: item.task, notificationType: .canceled, notificationConfig: config)
                }
            }
            os_log("Canceled task with id %@", log: log, type: .info, item.task.taskId)
        }
        queue.removeAll(where: { taskIds.contains($0.task.taskId) })
        return toRemove.map { $0.task.taskId }
    }

    /**
     * Cancel (delete) all [EnqueueItem] matching [group], send a
     * [TaskStatus.canceled] for each and return the number of items cancelled
     */
    func cancelAllTasks(group: String) -> Int {
        let taskIds = queue.filter { $0.task.group == group }.map { $0.task.taskId }
        return cancelTasksWithIds(taskIds).count
    }

    /**
     * Return task matching [taskId], or nil
     */
    func taskForId(_ taskId: String) -> Task? {
        return queue.first(where: { $0.task.taskId == taskId })?.task
    }

    /**
     * Return list of [Task] for this [group]. If [group] is nil all tasks are returned
     */
    func allTasks(group: String?) -> [Task] {
        return queue.filter { group == nil || $0.task.group == group }.map { $0.task }
    }

    /**
     * Advance the queue by scheduling queue processing
     *
     * Also restarts a timer that will advance the queue in 10 seconds, in case
     * it dries up
     */
    private func advanceQueue() {
        _Concurrency.Task {
            await self.processQueue()
        }
        advanceQueueInFuture()
    }

    private func advanceQueueInFuture() {
        timerTask?.cancel()
        timerTask = _Concurrency.Task {
            do {
                try await _Concurrency.Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            if _Concurrency.Task.isCancelled { return }
            await self.calculateState()
            self.advanceQueue()
        }
    }

    /// Processes items in the queue, if possible
    private func processQueue() async {
        var itemsToEnqueue = [EnqueueItem]()
        while concurrent < maxConcurrent && !queue.isEmpty {
            var mustWait = [EnqueueItem]()
            var foundItem: EnqueueItem? = nil
            while !queue.isEmpty {
                let item = queue.removeFirst()
                let host = getHost(item.task)
                if (concurrentByHost[host] ?? 0) < maxConcurrentByHost &&
                    (concurrentByGroup[item.task.group] ?? 0) < maxConcurrentByGroup {
                    concurrent += 1
                    concurrentByHost[host, default: 0] += 1
                    concurrentByGroup[item.task.group, default: 0] += 1
                    foundItem = item
                    break
                } else {
                    mustWait.append(item)
                }
            }
            queue.append(contentsOf: mustWait)
            queue.sort()
            if let item = foundItem {
                itemsToEnqueue.append(item)
            } else {
                break
            }
        }

        // Enqueue items outside actor state mutation to avoid blocking during network HEAD requests
        for item in itemsToEnqueue {
            await item.enqueue()
        }
    }

    /**
     * Calculates the [concurrent], [concurrentByHost] and [concurrentByGroup] values
     *
     * This is expensive, so is only done initially and when the [advanceQueueInFuture] timer
     * fires
     */
    private func calculateState() async {
        UrlSessionDelegate.createUrlSession()
        guard let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks else {
            return
        }
        let tasks: [Task] = urlSessionTasks.filter { $0.state != .completed }.compactMap { getTaskFrom(urlSessionTask: $0) }
        concurrent = tasks.count
        concurrentByHost.removeAll()
        concurrentByGroup.removeAll()
        for task in tasks {
            let host = getHost(task)
            concurrentByHost[host, default: 0] += 1
            concurrentByGroup[task.group, default: 0] += 1
        }
    }
}

/**
 * Holds data related to enqueueing a task
 *
 * Used in the context of changing the RequireWiFi setting (where tasks need to be re-enqueued)
 * and in the context of the [HoldingQueue]
 */
struct EnqueueItem : Comparable {
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
    let created = Date()

    // Comparable implementation to sort based on task priority and creation time
    static func < (lhs: EnqueueItem, rhs: EnqueueItem) -> Bool {
        return lhs.task.priority == rhs.task.priority ? lhs.task.creationTime < rhs.task.creationTime : lhs.task.priority < rhs.task.priority
    }

    static func == (lhs: EnqueueItem, rhs: EnqueueItem) -> Bool {
        return lhs.task.priority == rhs.task.priority && lhs.task.creationTime == rhs.task.creationTime
    }

    func enqueue() async {
        let success = await BDPlugin.instance.doEnqueue(taskJsonString: jsonStringFor(task: task) ?? "", notificationConfigJsonString: notificationConfigJsonString, resumeDataAsBase64String: resumeDataAsBase64String)
        if !success {
            os_log("Delayed or retried enqueue failed for taskId %@", log: log, type: .info, task.taskId)
            processStatusUpdate(task: task, status: .failed, taskException: TaskException(type: .general, description: "Delayed or retried enqueue failed"))
            await BDPlugin.currentHoldingQueue()?.taskFinished(task)
            // register the failure with the notification service (for accurate groupnotification count)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: false)
        }
    }
}
