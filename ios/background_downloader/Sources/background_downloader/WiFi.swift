//
//  WiFi.swift
//  background_downloader
//
//  Created by Bram on 1/19/24.
//

import Foundation
import os.log

/// WiFi requirement modes at the application level
enum RequireWiFi: Int {
    case
    asSetByTask,
    forAllTasks,
    forNoTasks
}

/// Actor that serializes re-enqueue operations and signals completion only after
/// every queued item before the `nil` sentinel has finished re-enqueuing.
private actor ReEnqueueProcessor {
    private var pendingItems = [EnqueueItem?]()
    private var isProcessing = false

    func enqueue(_ item: EnqueueItem?, onDone: @escaping () -> Void) {
        pendingItems.append(item)
        if !isProcessing {
            isProcessing = true
            _Concurrency.Task {
                await self.drain(onDone: onDone)
            }
        }
    }

    private func drain(onDone: @escaping () -> Void) async {
        while !pendingItems.isEmpty {
            let next = pendingItems.removeFirst()
            guard let item = next else {
                onDone()
                continue
            }
            let timeSinceCreated = Date().timeIntervalSince(item.created)
            if timeSinceCreated < 0.3 {
                try? await _Concurrency.Task.sleep(nanoseconds: UInt64((0.3 - timeSinceCreated) * 1_000_000_000))
            }
            if let hq = BDPlugin.currentHoldingQueue() {
                await hq.add(item: item)
            } else {
                await item.enqueue()
            }
            try? await _Concurrency.Task.sleep(nanoseconds: 20_000_000)
        }
        isProcessing = false
    }
}

/// Manages changes to WiFi requirement, by re-enqueuing tasks if needed
class WiFiQueue {
    static let shared = WiFiQueue()
    private let requireWiFiChangeQueue = DispatchQueue(label: "com.bbflight.background_downloader.requireWiFiChangeQueue", target: DispatchQueue.global())
    private let reEnqueueProcessor = ReEnqueueProcessor()
    private let requireWiFiChangeSemaphore = DispatchSemaphore(value: 0)

    // Private initializer to prevent creating new instances
    private init() {}

    // Change the application level WiFi requirement and re-enqueue tasks as necessary
    func requireWiFiChange(requireWiFi: RequireWiFi, rescheduleRunningTasks: Bool, alsoRestartUploads: Bool) {
        requireWiFiChangeQueue.async {
            let defaults = UserDefaults.standard
            defaults.setValue(requireWiFi.rawValue, forKey: BDPlugin.keyRequireWiFi)
            BDPlugin.propertyLock.withLock {
                BDPlugin.requireWiFi = requireWiFi
            }
            _Concurrency.Task {
                UrlSessionDelegate.createUrlSession()
                guard let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks
                else {
                    self.reEnqueuesDone()
                    return
                }
                let retryIds = NativeRetry.allTaskIds()
                let scheduledIds = NativeScheduled.allTaskIds()
                let candidates: [(URLSessionTask, Task)] = urlSessionTasks.compactMap { urlSessionTask in
                    guard (urlSessionTask is URLSessionDownloadTask || urlSessionTask is URLSessionUploadTask),
                          (urlSessionTask.state == .running || urlSessionTask.state == .suspended),
                          let task = getTaskFrom(urlSessionTask: urlSessionTask),
                          !retryIds.contains(task.taskId),
                          !scheduledIds.contains(task.taskId) else {
                        return nil
                    }
                    return (urlSessionTask, task)
                }
                let tasksToCancel = BDPlugin.propertyLock.withLock { () -> [URLSessionTask] in
                    var toCancel = [URLSessionTask]()
                    for (urlSessionTask, task) in candidates {
                        // compare with the request the task was created with, which the URLSession
                        // keeps across app launches, so tasks created by an earlier launch are included
                        let urlSessionTaskRequiresWiFi = urlSessionTask.originalRequest?.allowsCellularAccess == false
                        if taskRequiresWiFi(task: task) != urlSessionTaskRequiresWiFi {
                            let shouldReEnqueue = BDPlugin.progressInfo[task.taskId] == nil ||
                                (rescheduleRunningTasks && isDownloadTask(task: task)) ||
                                (alsoRestartUploads && isUploadTask(task: task))
                            if shouldReEnqueue {
                                BDPlugin.tasksToReEnqueue.insert(task)
                                toCancel.append(urlSessionTask)
                            }
                        }
                    }
                    return toCancel
                }
                if tasksToCancel.isEmpty {
                    self.reEnqueuesDone() // nothing left to do
                } else {
                    tasksToCancel.forEach { $0.cancel() }
                }
            }
            if self.requireWiFiChangeSemaphore.wait(timeout: .now() + 10.0) == .timedOut {
                os_log("Timed out waiting for WiFi change re-enqueues to finish", log: log, type: .info)
                BDPlugin.propertyLock.withLock {
                    BDPlugin.tasksToReEnqueue.removeAll()
                }
            }
        }
    }

    func reEnqueuesDone() {
        self.requireWiFiChangeSemaphore.signal()
    }

    /// Re-enqueue this task and associated data. Nil signals end of batch
    func reEnqueue(_ enqueueItem: EnqueueItem?) {
        _Concurrency.Task {
            await reEnqueueProcessor.enqueue(enqueueItem) { [weak self] in
                self?.reEnqueuesDone()
            }
        }
    }
}
