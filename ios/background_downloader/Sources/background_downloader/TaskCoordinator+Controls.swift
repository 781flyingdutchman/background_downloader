//
//  TaskCoordinator+Controls.swift
//  background_downloader
//
//  Task control operations (pause, cancel, reset, queries, resume data) on iOS.
//

import Foundation
import UserNotifications
import os.log

extension TaskCoordinator {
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

    func cancelMatchingSessionTasks(taskIds: Set<String>) async {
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

    func findSessionDownloadTask(taskId: String, expectedGeneration: Int64?) async -> URLSessionDownloadTask? {
        for urlTask in await dispatcher.allSessionTasks() where (urlTask.state == .running || urlTask.state == .suspended) {
            if let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask, taskStore: taskStore, registry: registry),
               resolved.task.taskId == taskId,
               expectedGeneration == nil || resolved.generation == expectedGeneration {
                return urlTask as? URLSessionDownloadTask
            }
        }
        return nil
    }
}
