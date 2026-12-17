//
//  TaskCoordinator+Events.swift
//  background_downloader
//
//  Status/progress event emission, notifications, and dependent launching on iOS.
//

import Foundation
import os.log

extension TaskCoordinator {
    @discardableResult
    nonisolated func deleteTaskIfGenerationMatches(taskId: String, expectedGeneration: Int64) -> StoredTaskRow? {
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

    nonisolated func encodeResumeDataJson(
        task: Task,
        base64: String,
        allowEmpty: Bool = false
    ) -> String? {
        guard allowEmpty || !base64.isEmpty else { return nil }
        let resumeData = ResumeData(task: task, data: base64)
        guard let data = try? JSONEncoder().encode(resumeData) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func extractBase64(fromResumeDataJson json: String?) -> String {
        guard let json,
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ResumeData.self, from: data) else {
            return ""
        }
        return decoded.data
    }

    nonisolated func cleanTempUploadFile(taskId: String, storedPath: String?) {
        let fallbackPath = registry.removeTempUploadFilePath(taskId: taskId)
        let allowedRoots = [
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path,
            URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().standardizedFileURL.path
        ]
        for path in Set([storedPath, fallbackPath].compactMap { $0 }) where !path.isEmpty {
            let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            let isContainedInTmp = allowedRoots.contains { root in
                let prefix = root.hasSuffix("/") ? root : root + "/"
                return resolvedPath.hasPrefix(prefix)
            }
            guard isContainedInTmp else {
                os_log("Skipping temp file removal outside temporary directory: %@", log: log, type: .error, path)
                continue
            }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    nonisolated func emitEnqueuedStatus(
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

    nonisolated func emitRunningStatusAndInitialProgress(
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

    nonisolated func emitFinalProgress(task: Task, status: TaskStatus) {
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
    nonisolated func emitStatus(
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

    nonisolated static func emitCanceledForRemovedRow(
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
        if task.options?.hasOnFinishedCallback() == true {
            UrlSessionDelegate.enterPendingBackgroundCallback()
            _Concurrency.Task {
                defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
                await outbox.flush()
                if !(await invokeOnTaskFinishedCallback(taskStatusUpdate: statusUpdate)) {
                    os_log("Could not invoke onTaskFinishedCallback", log: log, type: .error)
                }
            }
        }
    }

    nonisolated func schedulePostCompletionFollowups(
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
                await self.outbox.flush()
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

    func launchDependentRow(_ row: StoredTaskRow) async {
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

    func emitDependentLaunchFailure(row: StoredTaskRow, task: Task) {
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
