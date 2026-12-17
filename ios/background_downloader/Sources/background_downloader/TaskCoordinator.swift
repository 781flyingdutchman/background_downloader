//
//  TaskCoordinator.swift
//  background_downloader
//
//  Unified native orchestration actor and queue/enqueue core on iOS.
//

import Foundation
import os.log

// MARK: - TaskCoordinator

actor TaskCoordinator {
    static let shared = TaskCoordinator()

    nonisolated let taskStore: TaskStore
    nonisolated let registry: ActiveTransferRegistry
    nonisolated let outbox: EventOutbox
    nonisolated let dispatcher: TransferDispatching
    nonisolated let dependencyEvaluator: DependencyEvaluator
    let enableWatchdog: Bool

    var holdingQueueConfig: HoldingQueueConfig
    var isAdvancingQueue = false
    var needsAnotherAdvance = false
    var watchdogTask: _Concurrency.Task<Void, Never>? = nil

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

    nonisolated static func nowMs() -> Int64 {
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

        // Cancel any pre-existing retrying, scheduled, or dependent entry for the same taskId cleanly,
        // preserving resumable (.paused / .failedResumable) rows when resuming.
        let bumpedGeneration = await bumpOrRemoveExistingInactiveRow(
            taskId: decodedTask.taskId,
            preserveResumableRow: isResume
        )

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
                let nextGen = nextGeneration(for: decodedTask.taskId, minPreviousGeneration: bumpedGeneration)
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
                nowMs: nowMs,
                minPreviousGeneration: bumpedGeneration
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

            let existingRow = taskStore.getTask(taskId: decodedTask.taskId)
            let generation = max(existingRow?.generation ?? 0, bumpedGeneration) + 1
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
            nowMs: nowMs,
            minPreviousGeneration: bumpedGeneration
        )
    }

    func resume(task: Task, taskJsonString: String, notificationConfigJsonString: String?) async -> Bool {
        if let existing = taskStore.getTask(taskId: task.taskId) {
            switch existing.state {
            case .running, .queued, .retrying, .scheduled, .dependent:
                return false
            case .paused, .failedResumable:
                break
            }
        }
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
            if let updatedTask = result.updatedTask {
                updateModifiedTaskSync(updatedTask, generation: activeRow.generation)
            }
            let stillCurrent = taskStore.getTask(taskId: task.taskId).map {
                $0.state == .running && $0.generation == activeRow.generation
            } ?? false
            if !stillCurrent {
                if result.success {
                    await cancelMatchingSessionTasks(taskIds: [task.taskId], expectedGeneration: activeRow.generation)
                }
                continue
            }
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

    func handlePromotedDispatchFailure(row: StoredTaskRow, task: Task) {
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

    func scheduleWatchdogIfNeeded() {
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

    func onWatchdogFired() async {
        guard holdingQueueConfig.isActive else { return }
        let queuedCount = taskStore.countTasks(state: .queued)
        guard queuedCount > 0 else { return }

        // Clean up any stale .running rows whose URLSessionTask & ParallelDownloader vanished
        let runningRows = taskStore.queryTasks(states: [.running], includeChildren: false)
        if !runningRows.isEmpty {
            let nowMs = Self.nowMs()
            let gracePeriodMs: Int64 = 5_000
            let liveTasks = await dispatcher.allSessionTasks()
            let liveSessionIds = Set(liveTasks.compactMap { urlTask -> String? in
                guard urlTask.state != .completed else { return nil }
                return TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry)?.task.taskId
            })
            for row in runningRows where row.taskType != "LogicalTask" {
                guard (nowMs - row.updatedAtMs) >= gracePeriodMs else { continue }
                let hasParallel = ParallelDownloader.getDownload(for: row.taskId) != nil
                let hasActiveRegistry = registry.readState(taskId: row.taskId, generation: row.generation) { $0 != nil }
                if !hasParallel && !hasActiveRegistry && !liveSessionIds.contains(row.taskId) {
                    if deleteTaskIfGenerationMatches(taskId: row.taskId, expectedGeneration: row.generation) != nil {
                        registry.clearCanResume(taskId: row.taskId, completeWaitersWith: false)
                        registry.removeState(taskId: row.taskId, expectedGeneration: row.generation)
                    }
                }
            }
        }
        await advanceQueue()
    }

    // MARK: - Private Helpers

    func enqueueScheduled(
        task: Task,
        taskJsonString: String,
        notificationConfigJsonString: String?,
        earliestDate: Date,
        skipEnqueuedStatusUpdate: Bool,
        nowMs: Int64,
        minPreviousGeneration: Int64 = 0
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
        let gen = nextGeneration(for: task.taskId, minPreviousGeneration: minPreviousGeneration)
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

    func commitAndDispatchImmediate(
        task: Task,
        taskJsonString: String,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        isResume: Bool,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool,
        nowMs: Int64,
        minPreviousGeneration: Int64 = 0
    ) async -> Bool {
        let previousRow = taskStore.getTask(taskId: task.taskId)
        let generation = max(previousRow?.generation ?? 0, minPreviousGeneration) + 1
        let isEffectiveResume = isParallelDownloadTask(task: task)
            ? !resumeDataAsBase64String.isEmpty
            : (!resumeDataAsBase64String.isEmpty && Data(base64Encoded: resumeDataAsBase64String) != nil)
        let verb = isEffectiveResume ? "Enqueueing (to resume)" : "Enqueueing"
        os_log("%@ task with id %@", log: log, type: .info, verb, task.taskId)

        registry.clearCanResume(taskId: task.taskId, completeWaitersWith: false)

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
        let stillCurrent = taskStore.getTask(taskId: task.taskId).map {
            $0.state == .running && $0.generation == generation
        } ?? false
        if !stillCurrent {
            if result.success {
                await cancelMatchingSessionTasks(taskIds: [task.taskId], expectedGeneration: generation)
            }
            return false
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

    @discardableResult
    func bumpOrRemoveExistingInactiveRow(
        taskId: String,
        preserveResumableRow: Bool = false
    ) async -> Int64 {
        guard let existing = taskStore.getTask(taskId: taskId) else { return 0 }
        switch existing.state {
        case .paused where preserveResumableRow, .failedResumable where preserveResumableRow:
            return existing.generation
        case .retrying, .scheduled, .dependent, .paused, .failedResumable:
            let wasScheduledOrRetrying = (existing.state == .retrying || existing.state == .scheduled)
            _ = taskStore.deleteTask(taskId: taskId)
            cleanTempUploadFile(taskId: taskId, storedPath: existing.tempFilePath)
            registry.removeState(taskId: taskId, expectedGeneration: existing.generation)
            if wasScheduledOrRetrying {
                await cancelMatchingSessionTasks(taskIds: [taskId], expectedGeneration: existing.generation)
            }
            return existing.generation
        case .queued, .running:
            return 0
        }
    }

    /// Launches or cancels any `.dependent` rows whose dependencies are already empty (e.g., if
    /// the app terminated between dependency removal in `onTaskFinalStatus` and `launchDependentRow`).
    func recoverOrphanedReadyDependents() async {
        let dependentRows = taskStore.queryTasks(states: [.dependent], includeChildren: true)
        for row in dependentRows {
            let remaining = taskStore.getDependencies(taskId: row.taskId)
            guard remaining.isEmpty else { continue }
            if DependencyEvaluator.isAnyMatchMode(rawValue: row.depRequiresStatus) && !row.depMatchedAny {
                if let deleted = deleteTaskIfGenerationMatches(taskId: row.taskId, expectedGeneration: row.generation) {
                    Self.emitCanceledForRemovedRow(deleted, registry: registry, outbox: outbox)
                }
            } else {
                await launchDependentRow(row)
            }
        }
    }

    func collectExternalActiveIds(for task: Task) async -> Set<String> {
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

    nonisolated func shouldSchedule(task: Task, nowMs: Int64) -> Date? {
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

    func shouldSkipExistingFile(task: Task) -> Bool {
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

    nonisolated func nextGeneration(for taskId: String, minPreviousGeneration: Int64 = 0) -> Int64 {
        max(taskStore.getTask(taskId: taskId)?.generation ?? 0, minPreviousGeneration) + 1
    }
}
