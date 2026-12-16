//
//  ActiveTransferRegistry.swift
//  background_downloader
//
//  Thread-safe registry for ephemeral in-flight transfer state on iOS.
//

import Foundation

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
    private var tempUploadFilePaths = [String: String]()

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

    func setTempUploadFilePath(taskId: String, path: String) {
        lock.withLock {
            tempUploadFilePaths[taskId] = path
        }
    }

    func removeTempUploadFilePath(taskId: String) -> String? {
        lock.withLock {
            tempUploadFilePaths.removeValue(forKey: taskId)
        }
    }
}
