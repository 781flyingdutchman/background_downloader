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
            let removed: StoredTaskRow?
            if let gen = resolved.generation {
                removed = deleteTaskIfGenerationMatches(taskId: resolved.task.taskId, expectedGeneration: gen)
            } else {
                removed = taskStore.deleteTask(taskId: resolved.task.taskId)
            }
            guard let row = removed else {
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
            if let gen = resolved.generation,
               taskStore.getTask(taskId: bgdTask.taskId)?.generation != gen {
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
        if let gen = resolved.generation,
           taskStore.getTask(taskId: bgdTask.taskId)?.generation != gen {
            return (.cancel, nil)
        }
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
        suppressRetry: Bool = false,
        emitProgressSentinel: Bool = true
    ) {
        enum CompletionOutcome {
            case stale
            case logicalSubTask(tempFilePath: String?, rowGeneration: Int64?, dbNotifConfig: String?)
            case retry(
                retryTask: Task,
                newGen: Int64,
                decision: RetryDecision,
                resumeBase64: String,
                retryAtDate: Date,
                dbNotifConfig: String?,
                rowGeneration: Int64?
            )
            case parallelChunk(chunkParent: String, tempFilePath: String?, rowGeneration: Int64?)
            case paused(canResume: Bool, dbNotifConfig: String?, rowGeneration: Int64?)
            case passThrough(dbNotifConfig: String?, rowGeneration: Int64?)
            case finalStatus(
                keepResumable: Bool,
                tempFilePath: String?,
                dbNotifConfig: String?,
                rowGeneration: Int64?,
                depResult: DependencyResolutionResult
            )
        }

        let nowMs = Self.nowMs()
        let preReadLogicalCanResume: Bool? = (status == .paused && isLogicalTask(task: task))
            ? (registry.getCanResume(taskId: task.taskId) ?? task.allowPause)
            : nil

        let outcome: CompletionOutcome
        do {
            outcome = try taskStore.inTransaction {
                // 1. Validate generation fencing and fetch current row atomically.
                let currentRow: StoredTaskRow?
                if let gen = generation {
                    guard let row = taskStore.getTask(taskId: task.taskId), row.generation == gen else {
                        return .stale
                    }
                    currentRow = row
                } else {
                    currentRow = taskStore.getTask(taskId: task.taskId)
                }

                // 2. Logical sub-task routing
                if logicalParentId(task: task) != nil {
                    if isFinalState(status: status) {
                        if let gen = generation {
                            _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen)
                        } else {
                            _ = taskStore.deleteTask(taskId: task.taskId)
                        }
                        if status == .failed && task.retriesRemaining > 0, let resumeData, !resumeData.isEmpty {
                            saveResumeDataSync(task: task, base64: resumeData.base64EncodedString())
                        } else if status != .failed || task.retriesRemaining == 0 {
                            deleteResumeDataSync(taskId: task.taskId)
                        }
                    }
                    return .logicalSubTask(
                        tempFilePath: currentRow?.tempFilePath,
                        rowGeneration: currentRow?.generation,
                        dbNotifConfig: currentRow?.notificationConfigJson
                    )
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
                        let retryTask = task.copyWith(retriesRemaining: decision.nextRetriesRemaining)
                        if let retryJson = jsonStringFor(task: retryTask) {
                            let resumeBase64: String
                            if let resumeData, !resumeData.isEmpty {
                                resumeBase64 = resumeData.base64EncodedString()
                            } else {
                                resumeBase64 = Self.extractBase64(fromResumeDataJson: currentRow?.resumeDataJson)
                            }
                            let resumeJson = encodeResumeDataJson(task: retryTask, base64: resumeBase64)
                            let newGen = (currentRow?.generation ?? generation ?? 0) + 1
                            let retryAtMs = nowMs + Int64((decision.delaySeconds * 1000.0).rounded())
                            let retryAtDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0 + decision.delaySeconds)
                            let notifJson = notificationConfigJson ?? currentRow?.notificationConfigJson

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
                                notificationConfigJson: notifJson,
                                resumeDataJson: resumeJson,
                                nextRunAtMs: retryAtMs,
                                retryHighWaterBytes: decision.highWaterMarkBytes,
                                retryTotalUsed: decision.totalRetriesUsed,
                                tempFilePath: currentRow?.tempFilePath,
                                createdAtMs: currentRow?.createdAtMs ?? nowMs,
                                updatedAtMs: nowMs
                            )
                            taskStore.upsertTask(retryRow)
                            return .retry(
                                retryTask: retryTask,
                                newGen: newGen,
                                decision: decision,
                                resumeBase64: resumeBase64,
                                retryAtDate: retryAtDate,
                                dbNotifConfig: currentRow?.notificationConfigJson,
                                rowGeneration: currentRow?.generation
                            )
                        } else {
                            os_log("TaskCoordinator: failed to serialize retry task %@", log: log, type: .error, task.taskId)
                            return .stale
                        }
                    }
                }

                // 3b. Parallel chunk routing (native child interception after RetryPolicy)
                if let chunkParent = chunkParentId(task: task) {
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
                    return .parallelChunk(
                        chunkParent: chunkParent,
                        tempFilePath: currentRow?.tempFilePath,
                        rowGeneration: currentRow?.generation
                    )
                }

                // 4. Handle unexpected `.paused` with resumeData from URLSession cancellation
                if status == .paused {
                    var resolvedCanResume = false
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
                            if let preReadLogicalCanResume, preReadLogicalCanResume {
                                return encodeResumeDataJson(task: task, base64: "", allowEmpty: true)
                            }
                            return nil
                        }()
                        resolvedCanResume = preReadLogicalCanResume ?? (resolvedResumeJson != nil)
                        let newGen = (currentRow?.generation ?? 0) + 1
                        let notifJson = notificationConfigJson ?? currentRow?.notificationConfigJson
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
                            notificationConfigJson: notifJson,
                            resumeDataJson: resolvedResumeJson,
                            canResume: resolvedCanResume,
                            retryHighWaterBytes: currentRow?.retryHighWaterBytes ?? 0,
                            retryTotalUsed: currentRow?.retryTotalUsed ?? 0,
                            compositeStateJson: currentRow?.compositeStateJson,
                            createdAtMs: currentRow?.createdAtMs ?? nowMs,
                            updatedAtMs: nowMs
                        )
                        taskStore.upsertTask(pausedRow)
                    }
                    return .paused(
                        canResume: resolvedCanResume,
                        dbNotifConfig: currentRow?.notificationConfigJson,
                        rowGeneration: currentRow?.generation
                    )
                }

                // 5. Final state (.complete, .failed, .canceled, .notFound) or non-final pass-through
                guard isFinalState(status: status) else {
                    return .passThrough(
                        dbNotifConfig: currentRow?.notificationConfigJson,
                        rowGeneration: currentRow?.generation
                    )
                }

                let resumeBase64 = resumeData?.base64EncodedString() ?? ""
                let existingResumeJson: String? = (status == .failed && !resumeBase64.isEmpty)
                    ? encodeResumeDataJson(task: task, base64: resumeBase64)
                    : (status == .failed ? currentRow?.resumeDataJson : nil)
                let keepResumable = status == .failed && existingResumeJson != nil

                if keepResumable, let taskJson = jsonStringFor(task: task) ?? currentRow?.taskJson {
                    let newGen = (currentRow?.generation ?? 0) + 1
                    let notifJson = notificationConfigJson ?? currentRow?.notificationConfigJson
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
                        notificationConfigJson: notifJson,
                        resumeDataJson: existingResumeJson,
                        canResume: true,
                        retryHighWaterBytes: currentRow?.retryHighWaterBytes ?? 0,
                        retryTotalUsed: currentRow?.retryTotalUsed ?? 0,
                        createdAtMs: currentRow?.createdAtMs ?? nowMs,
                        updatedAtMs: nowMs
                    )
                    taskStore.upsertTask(failedRow)
                } else {
                    if let gen = generation {
                        _ = deleteTaskIfGenerationMatches(taskId: task.taskId, expectedGeneration: gen)
                    } else {
                        _ = taskStore.deleteTask(taskId: task.taskId)
                    }
                }

                let depResult = dependencyEvaluator.onTaskFinalStatus(taskId: task.taskId, status: status, nowMs: nowMs)
                return .finalStatus(
                    keepResumable: keepResumable,
                    tempFilePath: currentRow?.tempFilePath,
                    dbNotifConfig: currentRow?.notificationConfigJson,
                    rowGeneration: currentRow?.generation,
                    depResult: depResult
                )
            }
        } catch {
            os_log("completeTransferSync transaction failed for taskId %@: %@", log: log, type: .error, task.taskId, error.localizedDescription)
            return
        }

        // Perform all external side effects (registry locks, callbacks, outbox, notifications) outside transaction.
        func resolveNotifConfig(_ dbNotif: String?, _ rowGen: Int64?) -> String? {
            notificationConfigJson
                ?? dbNotif
                ?? registry.readState(taskId: task.taskId, generation: generation ?? rowGen) { $0?.notificationConfigJson }
        }

        switch outcome {
        case .stale:
            if let gen = generation {
                registry.removeState(taskId: task.taskId, expectedGeneration: gen)
            }

        case .logicalSubTask(let tempFilePath, let rowGen, _):
            if isFinalState(status: status) {
                registry.removeState(taskId: task.taskId, expectedGeneration: generation)
                cleanTempUploadFile(taskId: task.taskId, storedPath: tempFilePath)
            }
            _ = rowGen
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

        case .retry(let retryTask, let newGen, let decision, let resumeBase64, let retryAtDate, let dbNotif, let rowGen):
            let effectiveNotifConfig = resolveNotifConfig(dbNotif, rowGen)
            registry.clearCanResume(taskId: task.taskId, completeWaitersWith: false)
            registry.removeState(taskId: task.taskId, expectedGeneration: generation)
            os_log(
                "TaskId %@ failed, waiting %.0f seconds before retrying. %d retries remaining",
                log: log,
                type: .info,
                retryTask.taskId,
                decision.delaySeconds,
                decision.nextRetriesRemaining
            )
            if chunkParentId(task: retryTask) == nil {
                emitStatus(task: retryTask, status: .waitingToRetry, notificationConfigJson: effectiveNotifConfig)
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
                    notificationConfigJson: effectiveNotifConfig,
                    resumeBase64: resumeBase64,
                    retryAtDate: retryAtDate
                )
                await self.advanceQueue()
            }

        case .parallelChunk(let chunkParent, let tempFilePath, _):
            cleanTempUploadFile(taskId: task.taskId, storedPath: tempFilePath)
            registry.removeState(taskId: task.taskId, expectedGeneration: generation)
            ParallelDownloader.getDownload(for: chunkParent)?.chunkStatusUpdate(
                chunkTaskId: task.taskId,
                status: status,
                taskException: taskException,
                responseBody: responseBody
            )
            scheduleAdvanceQueue()

        case .paused(let canResume, let dbNotif, let rowGen):
            let effectiveNotifConfig = resolveNotifConfig(dbNotif, rowGen)
            if task.group != chunkGroup {
                if canResume {
                    registry.clearCanResume(taskId: task.taskId, completeWaitersWith: true)
                } else {
                    registry.setCanResume(taskId: task.taskId, canResume: false)
                }
            }
            registry.removeState(taskId: task.taskId, expectedGeneration: generation)
            if emitProgressSentinel {
                emitFinalProgress(task: task, status: .paused)
            }
            emitStatus(task: task, status: .paused, notificationConfigJson: effectiveNotifConfig)
            if isDownloadTask(task: task) && effectiveNotifConfig != nil,
               let notifConfig = notificationConfigFrom(jsonString: effectiveNotifConfig!) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    updateNotification(task: task, notificationType: .paused, notificationConfig: notifConfig)
                }
            }
            scheduleAdvanceQueue()

        case .passThrough(let dbNotif, let rowGen):
            let effectiveNotifConfig = resolveNotifConfig(dbNotif, rowGen)
            emitStatus(task: task, status: status, notificationConfigJson: effectiveNotifConfig)

        case .finalStatus(let keepResumable, let tempFilePath, let dbNotif, let rowGen, let depResult):
            let effectiveNotifConfig = resolveNotifConfig(dbNotif, rowGen)
            if keepResumable {
                registry.clearCanResume(taskId: task.taskId, completeWaitersWith: true)
            } else {
                registry.setCanResume(taskId: task.taskId, canResume: false)
            }
            cleanTempUploadFile(taskId: task.taskId, storedPath: tempFilePath)
            registry.removeState(taskId: task.taskId, expectedGeneration: generation)
            if emitProgressSentinel {
                emitFinalProgress(task: task, status: status)
            }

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

            schedulePostCompletionFollowups(
                taskId: task.taskId,
                finalStatus: status,
                statusUpdateForCallback: statusUpdate,
                launchDependents: depResult.toLaunch,
                cancelDependents: depResult.toCancel,
                expiredDependents: depResult.expired
            )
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
        BDPlugin.requireWiFi = requireWiFi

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

            // Ensure task was not concurrently canceled or paused while awaiting cancellation
            if candidate.row != nil {
                guard let existing = taskStore.getTask(taskId: task.taskId),
                      existing.state == .running,
                      existing.generation == newGeneration else {
                    continue
                }
            } else if taskStore.getTask(taskId: task.taskId) != nil {
                continue
            }

            let nowMs = Self.nowMs()
            let taskJson = jsonStringFor(task: task) ?? candidate.row?.taskJson ?? "{}"
            let notifJson = candidate.notificationConfigJson ?? candidate.row?.notificationConfigJson

            if holdingQueueConfig.isActive {
                let resumeJson = encodeResumeDataJson(task: task, base64: resumeDataBase64)
                if candidate.row != nil {
                    guard taskStore.transitionTask(
                        taskId: task.taskId,
                        expectedState: .running,
                        expectedGeneration: newGeneration,
                        transform: { existing in
                            var copy = existing
                            copy.state = .queued
                            copy.taskJson = taskJson
                            copy.notificationConfigJson = notifJson
                            copy.resumeDataJson = resumeJson
                            copy.updatedAtMs = nowMs
                            return copy
                        }
                    ) != nil else {
                        continue
                    }
                } else {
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
                }
                if providesStatusUpdates(downloadTask: task) {
                    emitStatus(task: task, status: .enqueued, notificationConfigJson: notifJson)
                }
            } else {
                if candidate.row != nil {
                    guard taskStore.transitionTask(
                        taskId: task.taskId,
                        expectedState: .running,
                        expectedGeneration: newGeneration,
                        transform: { existing in
                            var copy = existing
                            copy.taskJson = taskJson
                            copy.notificationConfigJson = notifJson
                            copy.resumeDataJson = nil
                            copy.updatedAtMs = nowMs
                            return copy
                        }
                    ) != nil else {
                        continue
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
                }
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
