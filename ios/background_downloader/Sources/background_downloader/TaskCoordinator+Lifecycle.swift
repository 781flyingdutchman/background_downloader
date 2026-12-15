//
//  TaskCoordinator+Lifecycle.swift
//  background_downloader
//
//  Transfer start/completion callbacks, retry dispatch, and WiFi reconciliation on iOS.
//

import Foundation
import os.log

extension TaskCoordinator {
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

    nonisolated func scheduleRetryAfterFailureSync(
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

    func dispatchScheduledRetry(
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
}
