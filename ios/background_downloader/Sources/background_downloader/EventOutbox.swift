//
//  EventOutbox.swift
//  background_downloader
//
//  Ordered FIFO outbox for delivering events over Flutter's background MethodChannel
//  with durable fallback to TaskStore.undelivered_events.
//

@preconcurrency import Flutter
import Foundation
import os.log

/// Asynchronous, FIFO-ordered channel dispatcher with timeout protection and durable SQLite
/// fallback (`TaskStore.undelivered_events`) when Flutter cannot receive or rejects an event.
final class EventOutbox {
    static let shared = EventOutbox(taskStore: TaskStore.shared)

    private struct QueuedEvent {
        let method: String
        let taskId: String
        let argsList: [Any?]
        let fallbackEventType: String?
        let fallbackPayload: String?
    }

    private enum QueueEntry {
        case event(QueuedEvent)
        case barrier(CheckedContinuation<Void, Never>)
    }

    private let taskStore: TaskStore
    private let channelProvider: () -> FlutterMethodChannel?
    private let channelInvoker: ((String, Any?, @escaping (Any?) -> Void) -> Bool)?
    private let forceFailProvider: () -> Bool
    private let timeoutSeconds: TimeInterval
    private let enterBackgroundCallback: () -> Void
    private let leaveBackgroundCallback: () -> Void

    private let lock = NSLock()
    private var queue = [QueueEntry]()
    private var isDraining = false

    init(
        taskStore: TaskStore,
        channelProvider: @escaping () -> FlutterMethodChannel? = { BDPlugin.backgroundChannel },
        channelInvoker: ((String, Any?, @escaping (Any?) -> Void) -> Bool)? = nil,
        forceFailProvider: @escaping () -> Bool = { BDPlugin.forceFailPostOnBackgroundChannel },
        timeoutSeconds: TimeInterval = 5.0,
        enterBackgroundCallback: @escaping () -> Void = { UrlSessionDelegate.enterPendingBackgroundCallback() },
        leaveBackgroundCallback: @escaping () -> Void = { UrlSessionDelegate.leavePendingBackgroundCallback() }
    ) {
        self.taskStore = taskStore
        self.channelProvider = channelProvider
        self.channelInvoker = channelInvoker
        self.forceFailProvider = forceFailProvider
        self.timeoutSeconds = timeoutSeconds
        self.enterBackgroundCallback = enterBackgroundCallback
        self.leaveBackgroundCallback = leaveBackgroundCallback
    }

    deinit {
        let (pendingBarriers, wasDraining) = lock.withLock { () -> ([CheckedContinuation<Void, Never>], Bool) in
            let draining = isDraining
            isDraining = false
            var barriers = [CheckedContinuation<Void, Never>]()
            for entry in queue {
                if case .barrier(let continuation) = entry {
                    barriers.append(continuation)
                }
            }
            queue.removeAll()
            return (barriers, draining)
        }
        for barrier in pendingBarriers {
            barrier.resume()
        }
        if wasDraining {
            leaveBackgroundCallback()
        }
    }

    func enqueueStatusUpdate(task: Task, statusUpdate: TaskStatusUpdate) {
        let fallbackPayload: String? = (try? JSONEncoder().encode(statusUpdate))
            .flatMap { String(data: $0, encoding: .utf8) }
        enqueue(
            method: "statusUpdate",
            task: task,
            arg: statusUpdate.argList(),
            fallbackEventType: TaskStoreConstants.eventTypeStatus,
            fallbackPayload: fallbackPayload
        )
    }

    func enqueueProgressUpdate(
        task: Task,
        progress: Double,
        expectedFileSize: Int64,
        networkSpeed: Double,
        timeRemainingMillis: Int
    ) {
        let fallbackPayload: String? = (try? JSONEncoder().encode(
            TaskProgressUpdate(task: task, progress: progress, expectedFileSize: expectedFileSize)
        )).flatMap { String(data: $0, encoding: .utf8) }
        enqueue(
            method: "progressUpdate",
            task: task,
            arg: [progress, expectedFileSize, networkSpeed, timeRemainingMillis] as [Any],
            fallbackEventType: TaskStoreConstants.eventTypeProgress,
            fallbackPayload: fallbackPayload
        )
    }

    func enqueue(
        method: String,
        task: Task,
        arg: Any,
        fallbackEventType: String? = nil,
        fallbackPayload: String? = nil
    ) {
        guard let taskJson = jsonStringFor(task: task) else {
            os_log("EventOutbox: Could not convert taskId %@ to JSON", log: log, type: .error, task.taskId)
            if let fallbackEventType, let fallbackPayload {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                taskStore.putUndeliveredEvent(
                    eventType: fallbackEventType,
                    taskId: task.taskId,
                    payload: fallbackPayload,
                    updatedAtMs: nowMs
                )
            }
            return
        }
        var argsList: [Any?] = [taskJson]
        if let list = arg as? [Any?] {
            argsList.append(contentsOf: list)
        } else {
            argsList.append(arg)
        }
        let queued = QueuedEvent(
            method: method,
            taskId: task.taskId,
            argsList: argsList,
            fallbackEventType: fallbackEventType,
            fallbackPayload: fallbackPayload
        )
        let shouldStartDrainer: Bool = lock.withLock {
            queue.append(.event(queued))
            if isDraining {
                return false
            }
            isDraining = true
            return true
        }
        if shouldStartDrainer {
            enterBackgroundCallback()
            _Concurrency.Task.detached { [weak self] in
                await self?.drainLoop()
            }
        }
    }

    /// Waits until all events enqueued prior to this call have completed delivery or persisted fallback.
    func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeImmediately: Bool = lock.withLock {
                if !isDraining && queue.isEmpty {
                    return true
                }
                queue.append(.barrier(continuation))
                return false
            }
            if resumeImmediately {
                continuation.resume()
            }
        }
    }

    private func drainLoop() async {
        while true {
            let nextEntry: QueueEntry? = lock.withLock {
                if queue.isEmpty {
                    isDraining = false
                    return nil
                }
                return queue.removeFirst()
            }
            guard let entry = nextEntry else {
                leaveBackgroundCallback()
                return
            }
            switch entry {
            case .barrier(let continuation):
                continuation.resume()
            case .event(let event):
                await deliver(event)
            }
        }
    }

    private func deliver(_ event: QueuedEvent) async {
        let initialForceFail = forceFailProvider()
        if let invoker = channelInvoker {
            let delivered = await invokeWithTimeout(
                method: event.method,
                arguments: event.argsList,
                taskId: event.taskId,
                initialForceFail: initialForceFail
            ) { completion in
                DispatchQueue.main.async {
                    if !invoker(event.method, event.argsList, completion) {
                        completion(false)
                    }
                }
            }
            if delivered {
                if let eventType = event.fallbackEventType {
                    _ = taskStore.deleteUndeliveredEvent(eventType: eventType, taskId: event.taskId)
                }
            } else {
                persistFallback(event)
            }
            return
        }
        guard let channel = channelProvider() else {
            os_log("Could not find background channel", log: log, type: .error)
            persistFallback(event)
            return
        }
        let delivered = await invokeWithTimeout(
            method: event.method,
            arguments: event.argsList,
            taskId: event.taskId,
            initialForceFail: initialForceFail
        ) { completion in
            DispatchQueue.main.async {
                channel.invokeMethod(event.method, arguments: event.argsList, result: completion)
            }
        }
        if delivered {
            if let eventType = event.fallbackEventType {
                _ = taskStore.deleteUndeliveredEvent(eventType: eventType, taskId: event.taskId)
            }
        } else {
            persistFallback(event)
        }
    }

    private func invokeWithTimeout(
        method: String,
        arguments: [Any?],
        taskId: String,
        initialForceFail: Bool,
        dispatchInvoke: @escaping (@escaping (Any?) -> Void) -> Void
    ) async -> Bool {
        _ = arguments
        let resumeLock = NSLock()
        var hasResumed = false
        return await withCheckedContinuation { continuation in
            let resumeOnce: (Bool) -> Bool = { ok in
                let shouldResume = resumeLock.withLock { () -> Bool in
                    if hasResumed {
                        return false
                    }
                    hasResumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: ok)
                }
                return shouldResume
            }

            let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000.0)
            let timeoutTask = _Concurrency.Task.detached {
                try? await _Concurrency.Task.sleep(nanoseconds: timeoutNs)
                if _Concurrency.Task.isCancelled {
                    return
                }
                if resumeOnce(false) {
                    os_log(
                        "Timed out posting %{public}@ on background channel for taskId %@",
                        log: log,
                        type: .info,
                        method,
                        taskId
                    )
                }
            }

            let forceFailCheck = self.forceFailProvider
            dispatchInvoke { result in
                // Preserve forceFailPostOnBackgroundChannel test behavior:
                // still deliver on channel, while also marking delivery failed so fallback persists.
                let ok = !initialForceFail && !forceFailCheck() && (result as? Bool) == true
                _ = resumeOnce(ok)
                timeoutTask.cancel()
            }
        }
    }

    private func persistFallback(_ event: QueuedEvent) {
        guard let eventType = event.fallbackEventType,
              let payload = event.fallbackPayload else {
            return
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        taskStore.putUndeliveredEvent(
            eventType: eventType,
            taskId: event.taskId,
            payload: payload,
            updatedAtMs: nowMs
        )
    }
}
