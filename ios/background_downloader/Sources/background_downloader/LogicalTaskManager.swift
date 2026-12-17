//
//  LogicalTaskManager.swift
//  background_downloader
//

import Foundation
import os.log

/// Persisted state and metadata for an active or paused LogicalTask
private final class LogicalTaskRecord {
    let taskId: String
    let protocolName: String
    let group: String
    var logicalTaskJsonString: String
    var notificationConfigJsonString: String?
    let workingDirectoryRelativePath: String
    var state: [String: Any]
    var status: TaskStatus
    var baseProgress: Double
    var subTaskWeights: [String: Double]
    var activeSubTaskIds: Set<String>
    var pausedSubTaskIds: Set<String>
    var subTasksJson: [String: String]
    var savedSubTaskResumeData: [String: String]

    init(
        taskId: String,
        protocolName: String,
        group: String,
        logicalTaskJsonString: String,
        notificationConfigJsonString: String?,
        workingDirectoryRelativePath: String,
        state: [String: Any] = [:],
        status: TaskStatus = .enqueued,
        baseProgress: Double = 0.0,
        subTaskWeights: [String: Double] = [:],
        activeSubTaskIds: Set<String> = [],
        pausedSubTaskIds: Set<String> = [],
        subTasksJson: [String: String] = [:],
        savedSubTaskResumeData: [String: String] = [:]
    ) {
        self.taskId = taskId
        self.protocolName = protocolName
        self.group = group
        self.logicalTaskJsonString = logicalTaskJsonString
        self.notificationConfigJsonString = notificationConfigJsonString
        self.workingDirectoryRelativePath = workingDirectoryRelativePath
        self.state = state
        self.status = status
        self.baseProgress = baseProgress
        self.subTaskWeights = subTaskWeights
        self.activeSubTaskIds = activeSubTaskIds
        self.pausedSubTaskIds = pausedSubTaskIds
        self.subTasksJson = subTasksJson
        self.savedSubTaskResumeData = savedSubTaskResumeData
    }

    func decodedTask() -> Task? {
        taskFrom(jsonString: logicalTaskJsonString)
    }

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "taskId": taskId,
            "protocol": protocolName,
            "group": group,
            "logicalTaskJsonString": logicalTaskJsonString,
            "workingDirectoryRelativePath": workingDirectoryRelativePath,
            "state": state,
            "status": status.rawValue,
            "baseProgress": baseProgress,
            "subTaskWeights": subTaskWeights,
            "activeSubTaskIds": Array(activeSubTaskIds),
            "pausedSubTaskIds": Array(pausedSubTaskIds),
            "subTasksJson": subTasksJson,
            "savedSubTaskResumeData": savedSubTaskResumeData
        ]
        if let notificationConfigJsonString {
            dict["notificationConfigJsonString"] = notificationConfigJsonString
        }
        return dict
    }

    static func fromDictionary(_ dict: [String: Any]) -> LogicalTaskRecord? {
        guard let taskId = dict["taskId"] as? String,
              let protocolName = dict["protocol"] as? String,
              let group = dict["group"] as? String,
              let logicalTaskJsonString = dict["logicalTaskJsonString"] as? String,
              let workingDirectoryRelativePath = dict["workingDirectoryRelativePath"] as? String
        else {
            return nil
        }
        let statusRaw = (dict["status"] as? NSNumber)?.intValue ?? TaskStatus.enqueued.rawValue
        let status = TaskStatus(rawValue: statusRaw) ?? .enqueued
        let baseProgress = (dict["baseProgress"] as? NSNumber)?.doubleValue ?? 0.0
        var weights: [String: Double] = [:]
        if let rawWeights = dict["subTaskWeights"] as? [String: Any] {
            for (k, v) in rawWeights {
                if let num = v as? NSNumber {
                    weights[k] = num.doubleValue
                }
            }
        }
        return LogicalTaskRecord(
            taskId: taskId,
            protocolName: protocolName,
            group: group,
            logicalTaskJsonString: logicalTaskJsonString,
            notificationConfigJsonString: dict["notificationConfigJsonString"] as? String,
            workingDirectoryRelativePath: workingDirectoryRelativePath,
            state: dict["state"] as? [String: Any] ?? [:],
            status: status,
            baseProgress: baseProgress,
            subTaskWeights: weights,
            activeSubTaskIds: Set(dict["activeSubTaskIds"] as? [String] ?? []),
            pausedSubTaskIds: Set(dict["pausedSubTaskIds"] as? [String] ?? []),
            subTasksJson: dict["subTasksJson"] as? [String: String] ?? [:],
            savedSubTaskResumeData: dict["savedSubTaskResumeData"] as? [String: String] ?? [:]
        )
    }
}

/// Manages LogicalTask lifecycle, atomic persistence, per-task FIFO serialization,
/// weighted progress aggregation, and sub-task auto-retry on iOS.
final class LogicalTaskManager: @unchecked Sendable {
    static let shared = LogicalTaskManager()

    private static let logicalTasksSubdir = "background_downloader/logical_tasks"
    private static let eventStart = 0
    private static let eventPause = 1
    private static let eventResume = 2
    private static let eventCancel = 3
    private static let eventSubTaskStatusUpdate = 4
    private static let eventSubTaskResumeData = 5

    private let handlersLock = NSLock()
    private let stateLock = NSLock()
    private let queueLock = NSLock()

    private final class QueueNode {
        let task: _Concurrency.Task<Void, Never>
        init(_ task: _Concurrency.Task<Void, Never>) {
            self.task = task
        }
    }

    private var queueTails: [String: QueueNode] = [:]
    private var activeRecords: [String: LogicalTaskRecord] = [:]
    private var subTaskProgress: [String: [String: Double]] = [:]
    private var lastProgressEmitTime: [String: TimeInterval] = [:]
    private var lastProgressEmitValue: [String: Double] = [:]
    private var suppressedPauseSubTaskIds: Set<String> = []
    private var suppressedCancelSubTaskIds: Set<String> = []

    private init() {}

    // MARK: - FIFO per-task serialization (non-reentrant across awaits)

    private func submit(taskId: String, operation: @escaping () async -> Void) {
        queueLock.lock()
        let previous = queueTails[taskId]
        var nodeRef: QueueNode?
        let task = _Concurrency.Task { [weak self] in
            if let prev = previous {
                await prev.task.value
            }
            await operation()
            if let self, let node = nodeRef {
                self.queueLock.withLock {
                    if self.queueTails[taskId] === node {
                        self.queueTails.removeValue(forKey: taskId)
                    }
                }
            }
        }
        let node = QueueNode(task)
        nodeRef = node
        queueTails[taskId] = node
        queueLock.unlock()
    }

    private func submitAndWait<T>(taskId: String, operation: @escaping () async -> T) async -> T {
        await withCheckedContinuation { continuation in
            submit(taskId: taskId) {
                let result = await operation()
                continuation.resume(returning: result)
            }
        }
    }

    // MARK: - Handler Registry

    func registerHandler(protocolName: String, rawHandle: Int64, registerPlugins: Bool) -> Bool {
        guard !protocolName.isEmpty, rawHandle != 0 else { return false }
        handlersLock.withLock {
            let defaults = UserDefaults.standard
            var map = defaults.dictionary(forKey: BDPlugin.keyLogicalTaskHandlers) as? [String: [String: Any]] ?? [:]
            map[protocolName] = [
                "rawHandle": NSNumber(value: rawHandle),
                "registerPlugins": registerPlugins
            ]
            defaults.set(map, forKey: BDPlugin.keyLogicalTaskHandlers)
        }
        return true
    }

    func unregisterHandler(protocolName: String) {
        handlersLock.withLock {
            let defaults = UserDefaults.standard
            var map = defaults.dictionary(forKey: BDPlugin.keyLogicalTaskHandlers) as? [String: [String: Any]] ?? [:]
            map.removeValue(forKey: protocolName)
            if map.isEmpty {
                defaults.removeObject(forKey: BDPlugin.keyLogicalTaskHandlers)
            } else {
                defaults.set(map, forKey: BDPlugin.keyLogicalTaskHandlers)
            }
        }
    }

    private func handlerInfo(for protocolName: String) -> (rawHandle: Int64, registerPlugins: Bool)? {
        handlersLock.withLock {
            guard let map = UserDefaults.standard.dictionary(forKey: BDPlugin.keyLogicalTaskHandlers) as? [String: [String: Any]],
                  let entry = map[protocolName],
                  let rawHandle = (entry["rawHandle"] as? NSNumber)?.int64Value,
                  rawHandle != 0
            else {
                return nil
            }
            let registerPlugins = entry["registerPlugins"] as? Bool ?? false
            return (rawHandle, registerPlugins)
        }
    }

    func hasHandler(for protocolName: String) -> Bool {
        return handlerInfo(for: protocolName) != nil
    }

    // MARK: - Public Lifecycle API

    func enqueue(
        taskJsonString: String,
        notificationConfigJsonString: String?,
        skipEnqueuedStatusUpdate: Bool = false
    ) async -> Bool {
        guard let task = taskFrom(jsonString: taskJsonString),
              let protocolName = task.protocolName,
              !protocolName.isEmpty
        else {
            os_log("Cannot enqueue LogicalTask: missing protocol or invalid JSON", log: log, type: .error)
            return false
        }
        guard handlerInfo(for: protocolName) != nil else {
            os_log("No LogicalTaskHandler registered for protocol %@", log: log, type: .error, protocolName)
            return false
        }
        if let existingDir = taskDirectoryUrl(for: task.taskId) {
            try? FileManager.default.removeItem(at: existingDir)
        }
        if let workDir = workDirectoryUrl(for: task.taskId) {
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        }
        let sanitizedId = sanitizeTaskId(task.taskId)
        let relWorkDir = "\(Self.logicalTasksSubdir)/\(sanitizedId)/work"
        let record = LogicalTaskRecord(
            taskId: task.taskId,
            protocolName: protocolName,
            group: task.group,
            logicalTaskJsonString: taskJsonString,
            notificationConfigJsonString: notificationConfigJsonString,
            workingDirectoryRelativePath: relWorkDir,
            status: .enqueued
        )
        guard persistRecord(record) else {
            os_log("Failed to persist initial LogicalTaskRecord for %@", log: log, type: .error, task.taskId)
            return false
        }
        stateLock.withLock {
            activeRecords[task.taskId] = record
            subTaskProgress[task.taskId] = [:]
            lastProgressEmitTime[task.taskId] = 0
            lastProgressEmitValue[task.taskId] = 0
        }
        if task.allowPause {
            ActiveTransferRegistry.shared.setCanResume(taskId: task.taskId, canResume: true)
            processCanResume(task: task, taskCanResume: true)
        }
        if !skipEnqueuedStatusUpdate {
            processStatusUpdate(task: task, status: .enqueued)
            await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
            updateLogicalNotification(task: task, status: .enqueued, notificationConfigJsonString: notificationConfigJsonString)
        }

        await submitAndWait(taskId: task.taskId) { [weak self] in
            guard let self else { return }
            UrlSessionDelegate.enterPendingBackgroundCallback()
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let current = self.getOrLoadRecord(taskId: task.taskId),
                  !isFinalState(status: current.status)
            else { return }
            let currentTask = current.decodedTask() ?? task
            current.status = .running
            _ = self.persistRecord(current)
            processStatusUpdate(task: currentTask, status: .running)
            updateLogicalNotification(
                task: currentTask,
                status: .running,
                notificationConfigJsonString: current.notificationConfigJsonString
            )
            await self.dispatchAndProcess(record: current, eventType: Self.eventStart)
        }
        return true
    }

    func pause(taskId: String) async -> Bool {
        guard let initial = getOrLoadRecord(taskId: taskId),
              let task = initial.decodedTask(),
              task.allowPause,
              !isFinalState(status: initial.status)
        else {
            return false
        }
        return await submitAndWait(taskId: taskId) { [weak self] in
            guard let self else { return false }
            UrlSessionDelegate.enterPendingBackgroundCallback()
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let current = self.getOrLoadRecord(taskId: taskId),
                  !isFinalState(status: current.status)
            else { return false }
            await self.dispatchAndProcess(record: current, eventType: Self.eventPause)
            return true
        }
    }

    func resume(taskJsonString: String, notificationConfigJsonString: String?) async -> Bool {
        guard let task = taskFrom(jsonString: taskJsonString) else {
            return false
        }
        guard getOrLoadRecord(taskId: task.taskId) != nil else {
            return false
        }
        return await submitAndWait(taskId: task.taskId) { [weak self] in
            guard let self else { return false }
            UrlSessionDelegate.enterPendingBackgroundCallback()
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let current = self.getOrLoadRecord(taskId: task.taskId),
                  !isFinalState(status: current.status)
            else { return false }
            current.logicalTaskJsonString = taskJsonString
            if let notifJson = notificationConfigJsonString {
                current.notificationConfigJsonString = notifJson
            }
            _ = self.persistRecord(current)
            await self.dispatchAndProcess(record: current, eventType: Self.eventResume)
            return true
        }
    }

    func cancel(taskId: String) async -> Bool {
        guard getOrLoadRecord(taskId: taskId) != nil else {
            return false
        }
        return await submitAndWait(taskId: taskId) { [weak self] in
            guard let self else { return false }
            UrlSessionDelegate.enterPendingBackgroundCallback()
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let current = self.getOrLoadRecord(taskId: taskId) else { return false }
            if self.handlerInfo(for: current.protocolName) != nil {
                await self.dispatchAndProcess(record: current, eventType: Self.eventCancel)
                if let stillPresent = self.getOrLoadRecord(taskId: taskId),
                   !isFinalState(status: stillPresent.status),
                   let parentTask = stillPresent.decodedTask() {
                    await self.finalizeRecord(
                        stillPresent,
                        statusUpdate: TaskStatusUpdate(task: parentTask, taskStatus: .canceled),
                        emitProgressSentinel: true
                    )
                }
            } else if let parentTask = current.decodedTask() {
                await self.finalizeRecord(
                    current,
                    statusUpdate: TaskStatusUpdate(task: parentTask, taskStatus: .canceled),
                    emitProgressSentinel: true
                )
            }
            return true
        }
    }

    func reset(group: String) async -> Int {
        let records = loadAllPersistedRecords().filter { $0.group == group }
        var count = 0
        for record in records {
            if await cancel(taskId: record.taskId) {
                count += 1
            }
        }
        return count
    }

    func allTasksJsonStrings(group: String?) -> [String] {
        let records = loadAllPersistedRecords()
        return records
            .filter { !isFinalState(status: $0.status) && (group == nil || $0.group == group) }
            .map { $0.logicalTaskJsonString }
    }

    func taskJsonString(forId taskId: String) -> String? {
        guard let record = getOrLoadRecord(taskId: taskId), !isFinalState(status: record.status) else {
            return nil
        }
        return record.logicalTaskJsonString
    }

    func hasTask(taskId: String) -> Bool {
        getOrLoadRecord(taskId: taskId) != nil
    }

    // MARK: - Sub-task Interception

    func onSubTaskStatusUpdate(
        subTask: Task,
        status: TaskStatus,
        taskException: TaskException? = nil,
        responseBody: String? = nil,
        responseStatusCode: Int? = nil,
        responseHeaders: [AnyHashable: Any]? = nil,
        mimeType: String? = nil,
        charSet: String? = nil
    ) {
        guard let parentId = logicalParentId(task: subTask) else { return }
        let subId = subTask.taskId

        if status == .enqueued || status == .running || status == .waitingToRetry {
            return
        }

        if status == .canceled {
            let wasSuppressed = stateLock.withLock { suppressedCancelSubTaskIds.remove(subId) != nil }
            if wasSuppressed { return }
        }
        if status == .paused || status == .failed {
            let wasSuppressed = stateLock.withLock { suppressedPauseSubTaskIds.remove(subId) != nil }
            if wasSuppressed { return }
        }

        let finalResponseStatusCode = (status == .complete || status == .notFound) ? responseStatusCode : nil
        let finalTaskException = taskException ?? TaskException(type: .general, httpResponseCode: -1, description: "")
        let statusUpdate = isFinalState(status: status)
            ? TaskStatusUpdate(
                task: subTask,
                taskStatus: status,
                exception: status == .failed ? finalTaskException : nil,
                responseBody: responseBody,
                responseStatusCode: finalResponseStatusCode,
                responseHeaders: lowerCasedStringStringMap(responseHeaders),
                mimeType: mimeType,
                charSet: charSet
            )
            : TaskStatusUpdate(task: subTask, taskStatus: status)

        UrlSessionDelegate.enterPendingBackgroundCallback()
        submit(taskId: parentId) { [weak self] in
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let self else { return }
            guard let record = self.getOrLoadRecord(taskId: parentId),
                  !isFinalState(status: record.status)
            else {
                return
            }

            if record.status == .paused && (status == .paused || status == .canceled || status == .failed) {
                if status == .paused {
                    record.activeSubTaskIds.remove(subId)
                    record.pausedSubTaskIds.insert(subId)
                    _ = self.persistRecord(record)
                }
                return
            }

            // Native auto-retry for failed sub-tasks with retriesRemaining > 0
            if status == .failed && subTask.retriesRemaining > 0 && record.status != .paused {
                let nextRetriesRemaining = subTask.retriesRemaining - 1
                let retryNumber = max(0, subTask.retries - nextRetriesRemaining - 1)
                let delaySeconds = TimeInterval(2 << min(retryNumber, 8))
                let retryTask = subTask.copyWith(retriesRemaining: nextRetriesRemaining)
                let retryJson = self.updateRetriesRemaining(
                    inJsonString: record.subTasksJson[subId],
                    fallbackTask: retryTask,
                    retriesRemaining: nextRetriesRemaining
                )
                guard let retryJson else {
                    os_log("Failed to serialize retry sub-task %@", log: log, type: .error, subId)
                    return
                }
                record.subTasksJson[subId] = retryJson
                self.stateLock.withLock {
                    self.subTaskProgress[parentId]?[subId] = 0.0
                }
                let savedResume = record.savedSubTaskResumeData.removeValue(forKey: subId)
                    ?? TaskCoordinator.shared.popResumeData(taskId: subId)?.data
                    ?? ""
                _ = self.persistRecord(record)
                os_log(
                    "Auto-retrying sub-task %@ for LogicalTask %@ in %.0fs (%d retries remaining)",
                    log: log,
                    type: .info,
                    subId,
                    parentId,
                    delaySeconds,
                    nextRetriesRemaining
                )
                let earliestBeginDate = Date().addingTimeInterval(delaySeconds)
                let ok: Bool
                if let retryTask = taskFrom(jsonString: retryJson) {
                    ok = await TaskCoordinator.shared.enqueue(
                        taskJsonString: retryJson,
                        decodedTask: retryTask,
                        notificationConfigJsonString: nil,
                        resumeDataAsBase64String: savedResume,
                        isResume: !savedResume.isEmpty,
                        bypassHoldingQueue: true,
                        earliestBeginDateOverride: earliestBeginDate,
                        skipEnqueuedStatusUpdate: false
                    )
                } else {
                    ok = false
                }
                if ok {
                    return
                }
                os_log("Failed to re-enqueue sub-task %@ for retry; forwarding failure to handler", log: log, type: .error, subId)
            }

            if isFinalState(status: status) {
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.remove(subId)
                record.subTasksJson.removeValue(forKey: subId)
                let weight = record.subTaskWeights.removeValue(forKey: subId)
                _ = self.stateLock.withLock {
                    self.subTaskProgress[parentId]?.removeValue(forKey: subId)
                }
                if status == .complete {
                    if let weight {
                        record.baseProgress = min(0.999, max(0.0, record.baseProgress + weight))
                    }
                    record.savedSubTaskResumeData.removeValue(forKey: subId)
                }
            } else if status == .paused {
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.insert(subId)
            }

            _ = self.persistRecord(record)
            await self.dispatchAndProcess(
                record: record,
                eventType: Self.eventSubTaskStatusUpdate,
                subTaskStatusUpdate: statusUpdate
            )
        }
    }

    func onSubTaskProgressUpdate(
        subTask: Task,
        progress: Double,
        expectedFileSize: Int64,
        networkSpeed: Double,
        timeRemaining: TimeInterval
    ) {
        guard let parentId = logicalParentId(task: subTask) else { return }
        guard progress >= 0.0 && progress <= 1.0 else { return }
        let subId = subTask.taskId

        var emitTuple: (Task, Double)?
        stateLock.withLock {
            guard let record = activeRecords[parentId],
                  !isFinalState(status: record.status),
                  record.status != .paused
            else {
                return
            }
            let weight = subTask.options?.subTaskOptions?.progressWeight ?? record.subTaskWeights[subId]
            guard weight != nil else { return }
            var map = subTaskProgress[parentId] ?? [:]
            map[subId] = progress
            subTaskProgress[parentId] = map
            var weightedSum = 0.0
            for (id, p) in map {
                if let w = record.subTaskWeights[id] {
                    weightedSum += w * p
                }
            }
            let total = min(0.999, max(0.0, record.baseProgress + weightedSum))
            let now = Date().timeIntervalSince1970
            let lastTime = lastProgressEmitTime[parentId] ?? 0
            let lastVal = lastProgressEmitValue[parentId] ?? -1
            let delta = abs(total - lastVal)
            if delta >= 0.02 || ((now - lastTime) >= 0.5 && delta >= 0.005) {
                lastProgressEmitTime[parentId] = now
                lastProgressEmitValue[parentId] = total
                if let parentTask = record.decodedTask() {
                    emitTuple = (parentTask, total)
                }
            }
        }
        if let (parentTask, total) = emitTuple {
            processProgressUpdate(
                task: parentTask,
                progress: total,
                expectedFileSize: expectedFileSize,
                networkSpeed: networkSpeed,
                timeRemaining: timeRemaining
            )
        }
    }

    func onSubTaskResumeData(subTask: Task, resumeDataBase64: String) {
        guard let parentId = logicalParentId(task: subTask) else { return }
        let subId = subTask.taskId
        TaskCoordinator.shared.saveResumeDataSync(task: subTask, base64: resumeDataBase64)
        let wasSuppressed = stateLock.withLock { suppressedPauseSubTaskIds.contains(subId) }
        UrlSessionDelegate.enterPendingBackgroundCallback()
        submit(taskId: parentId) { [weak self] in
            defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
            guard let self else { return }
            guard let record = self.getOrLoadRecord(taskId: parentId),
                  !isFinalState(status: record.status)
            else {
                return
            }

            record.savedSubTaskResumeData[subId] = resumeDataBase64
            _ = self.persistRecord(record)
            if wasSuppressed || record.status == .paused {
                return
            }
            let resumeData = ResumeData(task: subTask, data: resumeDataBase64)
            await self.dispatchAndProcess(
                record: record,
                eventType: Self.eventSubTaskResumeData,
                subTaskResumeData: resumeData
            )
        }
    }

    // MARK: - Event Dispatch & Response Processing

    private func dispatchAndProcess(
        record: LogicalTaskRecord,
        eventType: Int,
        subTaskStatusUpdate: TaskStatusUpdate? = nil,
        subTaskResumeData: ResumeData? = nil
    ) async {
        guard let info = handlerInfo(for: record.protocolName) else {
            if let parentTask = record.decodedTask() {
                await finalizeRecord(
                    record,
                    statusUpdate: TaskStatusUpdate(
                        task: parentTask,
                        taskStatus: .failed,
                        exception: TaskException(
                            type: .general,
                            httpResponseCode: -1,
                            description: "Missing LogicalTaskHandler for protocol '\(record.protocolName)'"
                        )
                    ),
                    emitProgressSentinel: true
                )
            }
            return
        }

        if let workDir = workDirectoryUrl(for: record.taskId) {
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        }

        guard let eventJson = buildEventJson(
            record: record,
            handlerRawHandle: info.rawHandle,
            eventType: eventType,
            subTaskStatusUpdate: subTaskStatusUpdate,
            subTaskResumeData: subTaskResumeData
        ) else {
            os_log("Failed to serialize LogicalTaskEvent for %@", log: log, type: .error, record.taskId)
            return
        }

        guard let responseJsonString = await invokeLogicalTaskEvent(
            eventJson: eventJson,
            registerPlugins: info.registerPlugins
        ) else {
            os_log("No response from LogicalTaskHandler for %@ (event %d)", log: log, type: .error, record.taskId, eventType)
            if eventType == Self.eventStart, let parentTask = record.decodedTask() {
                await finalizeRecord(
                    record,
                    statusUpdate: TaskStatusUpdate(
                        task: parentTask,
                        taskStatus: .failed,
                        exception: TaskException(
                            type: .general,
                            httpResponseCode: -1,
                            description: "LogicalTaskHandler failed to respond on start"
                        )
                    ),
                    emitProgressSentinel: true
                )
            }
            return
        }

        await processResponse(record: record, responseJsonString: responseJsonString)
    }

    private func processResponse(record: LogicalTaskRecord, responseJsonString: String) async {
        guard let data = responseJsonString.data(using: .utf8),
              let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            os_log("Could not parse LogicalTaskResponse JSON for %@", log: log, type: .error, record.taskId)
            return
        }
        guard let parentTask = record.decodedTask() else { return }

        if let updatedState = response["updatedState"] as? [String: Any] {
            record.state = updatedState
        }

        // 1. Cancellations
        let cancelAll = response["cancelAllSubTasks"] as? Bool ?? false
        if cancelAll {
            let toCancel = Array(record.activeSubTaskIds.union(record.pausedSubTaskIds))
            record.activeSubTaskIds.removeAll()
            record.pausedSubTaskIds.removeAll()
            record.subTaskWeights.removeAll()
            record.subTasksJson.removeAll()
            stateLock.withLock {
                subTaskProgress[record.taskId]?.removeAll()
                suppressedCancelSubTaskIds.formUnion(toCancel)
            }
            if !toCancel.isEmpty {
                await cancelSubTasks(toCancel)
            }
        } else if let idsToCancel = response["taskIdsToCancel"] as? [String], !idsToCancel.isEmpty {
            for id in idsToCancel {
                record.activeSubTaskIds.remove(id)
                record.pausedSubTaskIds.remove(id)
                record.subTaskWeights.removeValue(forKey: id)
                record.subTasksJson.removeValue(forKey: id)
            }
            stateLock.withLock {
                for id in idsToCancel {
                    subTaskProgress[record.taskId]?.removeValue(forKey: id)
                    suppressedCancelSubTaskIds.insert(id)
                }
            }
            await cancelSubTasks(idsToCancel)
        }

        // 2. Pauses
        let pauseAll = response["pauseAllSubTasks"] as? Bool ?? false
        let idsToPause: [String]
        if pauseAll {
            idsToPause = Array(record.activeSubTaskIds)
        } else {
            idsToPause = response["taskIdsToPause"] as? [String] ?? []
        }
        for subId in idsToPause {
            _ = stateLock.withLock {
                suppressedPauseSubTaskIds.insert(subId)
            }
            let paused = await BDPlugin.instance.pauseSingleTask(taskId: subId)
            if paused {
                if let resumeBase64 = TaskCoordinator.shared.popResumeData(taskId: subId)?.data {
                    record.savedSubTaskResumeData[subId] = resumeBase64
                }
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.insert(subId)
            } else {
                stateLock.withLock {
                    _ = suppressedPauseSubTaskIds.remove(subId)
                    suppressedCancelSubTaskIds.insert(subId)
                }
                record.activeSubTaskIds.remove(subId)
                record.pausedSubTaskIds.insert(subId)
                await cancelSubTasks([subId])
            }
        }

        // 3. Resumes
        let resumeAll = response["resumeAllSubTasks"] as? Bool ?? false
        let idsToResume: [String] = resumeAll
            ? Array(record.pausedSubTaskIds)
            : (response["taskIdsToResume"] as? [String] ?? [])
        for subId in idsToResume {
            guard record.pausedSubTaskIds.remove(subId) != nil else { continue }
            guard let subTaskJson = record.subTasksJson[subId] else { continue }
            record.activeSubTaskIds.insert(subId)
            let savedResume = record.savedSubTaskResumeData.removeValue(forKey: subId) ?? ""
            let ok: Bool
            if let subTask = taskFrom(jsonString: subTaskJson) {
                ok = await TaskCoordinator.shared.enqueue(
                    taskJsonString: subTaskJson,
                    decodedTask: subTask,
                    notificationConfigJsonString: nil,
                    resumeDataAsBase64String: savedResume,
                    isResume: !savedResume.isEmpty,
                    bypassHoldingQueue: true,
                    skipEnqueuedStatusUpdate: false
                )
            } else {
                ok = false
            }
            if !ok {
                record.activeSubTaskIds.remove(subId)
            }
        }

        // 4. Enqueues
        if let tasksToEnqueue = response["tasksToEnqueue"] as? [[String: Any]] {
            for req in tasksToEnqueue {
                guard var taskDict = req["task"] as? [String: Any] else { continue }
                let progressWeight = (req["progressWeight"] as? NSNumber)?.doubleValue
                var optionsDict = taskDict["options"] as? [String: Any] ?? [:]
                var subOpts: [String: Any] = ["parentTaskId": record.taskId]
                if let progressWeight {
                    subOpts["progressWeight"] = progressWeight
                }
                optionsDict["subTaskOptions"] = subOpts
                taskDict["options"] = optionsDict

                guard let subTaskData = try? JSONSerialization.data(withJSONObject: taskDict),
                      let subTaskJsonString = String(data: subTaskData, encoding: .utf8),
                      let subTask = taskFrom(jsonString: subTaskJsonString)
                else {
                    os_log("Could not serialize sub-task for LogicalTask %@", log: log, type: .error, record.taskId)
                    continue
                }
                let subId = subTask.taskId
                record.activeSubTaskIds.insert(subId)
                record.subTasksJson[subId] = subTaskJsonString
                if let progressWeight {
                    record.subTaskWeights[subId] = progressWeight
                }
                var resumeBase64 = record.savedSubTaskResumeData.removeValue(forKey: subId) ?? ""
                if let reqResume = req["resumeData"] as? [String: Any],
                   let dataStr = reqResume["data"] as? String {
                    resumeBase64 = dataStr
                } else if let dataStr = req["resumeData"] as? String {
                    resumeBase64 = dataStr
                }
                var earliestBeginDate: Date?
                if let delayMillis = (req["delayMillis"] as? NSNumber)?.doubleValue, delayMillis > 0 {
                    earliestBeginDate = Date().addingTimeInterval(delayMillis / 1000.0)
                }
                let ok = await TaskCoordinator.shared.enqueue(
                    taskJsonString: subTaskJsonString,
                    decodedTask: subTask,
                    notificationConfigJsonString: nil,
                    resumeDataAsBase64String: resumeBase64,
                    isResume: !resumeBase64.isEmpty,
                    bypassHoldingQueue: true,
                    earliestBeginDateOverride: earliestBeginDate,
                    skipEnqueuedStatusUpdate: false
                )
                if !ok {
                    os_log("Failed to enqueue sub-task %@ for LogicalTask %@", log: log, type: .error, subId, record.taskId)
                    record.activeSubTaskIds.remove(subId)
                    record.subTaskWeights.removeValue(forKey: subId)
                    record.subTasksJson.removeValue(forKey: subId)
                }
            }
        }

        // 5. canResume
        if let canResume = response["canResume"] as? Bool {
            processCanResume(task: parentTask, taskCanResume: canResume)
        }

        // 6. Explicit progress
        let explicitProgress = (response["progress"] as? NSNumber)?.doubleValue
        if let explicitProgress {
            let clamped = min(1.0, max(0.0, explicitProgress))
            record.baseProgress = clamped
            stateLock.withLock {
                lastProgressEmitValue[record.taskId] = clamped
                lastProgressEmitTime[record.taskId] = Date().timeIntervalSince1970
            }
            let expectedFileSize = (response["expectedFileSize"] as? NSNumber)?.int64Value ?? -1
            let networkSpeed = (response["networkSpeed"] as? NSNumber)?.doubleValue ?? -1.0
            let timeRemainingMillis = (response["timeRemainingMillis"] as? NSNumber)?.doubleValue ?? -1000.0
            processProgressUpdate(
                task: parentTask,
                progress: clamped,
                expectedFileSize: expectedFileSize,
                networkSpeed: networkSpeed,
                timeRemaining: timeRemainingMillis / 1000.0
            )
        }

        // 7. Status / StatusUpdate
        let statusUpdateDict = response["statusUpdate"] as? [String: Any]
        let statusOrdinal = (statusUpdateDict?["taskStatus"] as? NSNumber)?.intValue
            ?? (statusUpdateDict?["status"] as? NSNumber)?.intValue
            ?? (response["status"] as? NSNumber)?.intValue

        if let statusOrdinal, let targetStatus = TaskStatus(rawValue: statusOrdinal) {
            let previousStatus = record.status
            record.status = targetStatus
            let statusUpdate = buildStatusUpdate(
                parentTask: parentTask,
                targetStatus: targetStatus,
                statusUpdateDict: statusUpdateDict,
                errorDict: response["error"] as? [String: Any]
            )
            if isFinalState(status: targetStatus) {
                await finalizeRecord(
                    record,
                    statusUpdate: statusUpdate,
                    emitProgressSentinel: explicitProgress == nil
                )
                return
            } else {
                _ = persistRecord(record)
                if !(targetStatus == .running && previousStatus == .running && statusUpdateDict == nil) {
                    processStatusUpdate(
                        task: parentTask,
                        status: targetStatus,
                        taskException: statusUpdate.exception,
                        responseBody: statusUpdate.responseBody,
                        responseHeaders: statusUpdate.responseHeaders,
                        responseStatusCode: statusUpdate.responseStatusCode,
                        mimeType: statusUpdate.mimeType,
                        charSet: statusUpdate.charSet
                    )
                    updateLogicalNotification(
                        task: parentTask,
                        status: targetStatus,
                        notificationConfigJsonString: record.notificationConfigJsonString
                    )
                }
                return
            }
        }

        _ = persistRecord(record)
    }

    private func finalizeRecord(
        _ record: LogicalTaskRecord,
        statusUpdate: TaskStatusUpdate,
        emitProgressSentinel: Bool
    ) async {
        let remainingSubTasks = Array(record.activeSubTaskIds.union(record.pausedSubTaskIds))
        record.activeSubTaskIds.removeAll()
        record.pausedSubTaskIds.removeAll()
        record.subTaskWeights.removeAll()
        record.subTasksJson.removeAll()
        record.savedSubTaskResumeData.removeAll()
        if !remainingSubTasks.isEmpty {
            stateLock.withLock {
                suppressedCancelSubTaskIds.formUnion(remainingSubTasks)
            }
            await cancelSubTasks(remainingSubTasks)
        }
        stateLock.withLock {
            activeRecords.removeValue(forKey: record.taskId)
            subTaskProgress.removeValue(forKey: record.taskId)
            lastProgressEmitTime.removeValue(forKey: record.taskId)
            lastProgressEmitValue.removeValue(forKey: record.taskId)
        }
        deleteRecordDirectory(for: record.taskId)
        let parentTask = statusUpdate.task
        processStatusUpdate(
            task: parentTask,
            status: statusUpdate.taskStatus,
            taskException: statusUpdate.exception,
            responseBody: statusUpdate.responseBody,
            responseHeaders: statusUpdate.responseHeaders,
            responseStatusCode: statusUpdate.responseStatusCode,
            mimeType: statusUpdate.mimeType,
            charSet: statusUpdate.charSet,
            emitProgressSentinel: emitProgressSentinel
        )
        updateLogicalNotification(
            task: parentTask,
            status: statusUpdate.taskStatus,
            notificationConfigJsonString: record.notificationConfigJsonString
        )
    }

    // MARK: - Helpers

    private func cancelSubTasks(_ subTaskIds: [String]) async {
        guard !subTaskIds.isEmpty else { return }
        _ = await TaskCoordinator.shared.cancel(taskIds: subTaskIds)
    }

    private func updateLogicalNotification(task: Task, status: TaskStatus, notificationConfigJsonString: String?) {
        guard let notifJson = notificationConfigJsonString,
              let config = notificationConfigFrom(jsonString: notifJson)
        else {
            return
        }
        let notifType = notificationTypeForTaskStatus(status: status)
        updateNotification(task: task, notificationType: notifType, notificationConfig: config)
    }

    private func buildStatusUpdate(
        parentTask: Task,
        targetStatus: TaskStatus,
        statusUpdateDict: [String: Any]?,
        errorDict: [String: Any]?
    ) -> TaskStatusUpdate {
        var exception: TaskException?
        let rawExceptionDict = (statusUpdateDict?["exception"] as? [String: Any]) ?? errorDict
        if let rawExceptionDict {
            let typeStr = rawExceptionDict["type"] as? String ?? ExceptionType.general.rawValue
            let exType = ExceptionType(rawValue: typeStr) ?? .general
            let desc = rawExceptionDict["description"] as? String ?? ""
            let code = (rawExceptionDict["httpResponseCode"] as? NSNumber)?.intValue ?? -1
            exception = TaskException(type: exType, httpResponseCode: code, description: desc)
        }
        return TaskStatusUpdate(
            task: parentTask,
            taskStatus: targetStatus,
            exception: exception,
            responseBody: statusUpdateDict?["responseBody"] as? String,
            responseStatusCode: (statusUpdateDict?["responseStatusCode"] as? NSNumber)?.intValue,
            responseHeaders: statusUpdateDict?["responseHeaders"] as? [String: String],
            mimeType: statusUpdateDict?["mimeType"] as? String,
            charSet: statusUpdateDict?["charSet"] as? String
        )
    }

    private func buildEventJson(
        record: LogicalTaskRecord,
        handlerRawHandle: Int64,
        eventType: Int,
        subTaskStatusUpdate: TaskStatusUpdate?,
        subTaskResumeData: ResumeData?
    ) -> String? {
        var logicalTaskValue: Any = record.logicalTaskJsonString
        if let taskData = record.logicalTaskJsonString.data(using: .utf8),
           let parsedTask = try? JSONSerialization.jsonObject(with: taskData) {
            logicalTaskValue = parsedTask
        }
        var event: [String: Any] = [
            "protocol": record.protocolName,
            "handlerRawHandle": NSNumber(value: handlerRawHandle),
            "eventType": eventType,
            "logicalTask": logicalTaskValue,
            "state": record.state,
            "activeSubTaskIds": Array(record.activeSubTaskIds),
            "workingDirectoryRelativePath": record.workingDirectoryRelativePath,
            "baseDirectories": resolveBaseDirectories()
        ]
        if let subTaskStatusUpdate,
           let encoded = try? JSONEncoder().encode(subTaskStatusUpdate),
           let obj = try? JSONSerialization.jsonObject(with: encoded) {
            event["subTaskStatusUpdate"] = obj
        }
        if let subTaskResumeData,
           let encoded = try? JSONEncoder().encode(subTaskResumeData),
           let obj = try? JSONSerialization.jsonObject(with: encoded) {
            event["subTaskResumeData"] = obj
        }
        guard let data = try? JSONSerialization.data(withJSONObject: event) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func updateRetriesRemaining(inJsonString json: String?, fallbackTask: Task, retriesRemaining: Int) -> String? {
        if let json,
           let data = json.data(using: .utf8),
           var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            dict["retriesRemaining"] = retriesRemaining
            if let updated = try? JSONSerialization.data(withJSONObject: dict) {
                return String(data: updated, encoding: .utf8)
            }
        }
        return jsonStringFor(task: fallbackTask)
    }

    private func resolveBaseDirectories() -> [String: String] {
        var dirs: [String: String] = [:]
        let fm = FileManager.default
        if let url = try? fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            dirs["0"] = url.path
        }
        if let url = try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            dirs["1"] = url.path
        }
        if let url = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            dirs["2"] = url.path
        }
        if let url = try? fm.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            dirs["3"] = url.path
        }
        dirs["4"] = "/"
        return dirs
    }

    // MARK: - Persistence

    private func sanitizeTaskId(_ taskId: String) -> String {
        let sanitized = taskId.replacingOccurrences(
            of: "[^a-zA-Z0-9._-]",
            with: "_",
            options: .regularExpression
        )
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            return "_"
        }
        return sanitized
    }

    private func logicalTasksRootUrl() -> URL? {
        guard let appSupport = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else {
            return nil
        }
        return appSupport
            .appendingPathComponent("background_downloader", isDirectory: true)
            .appendingPathComponent("logical_tasks", isDirectory: true)
    }

    private func taskDirectoryUrl(for taskId: String) -> URL? {
        logicalTasksRootUrl()?.appendingPathComponent(sanitizeTaskId(taskId), isDirectory: true)
    }

    private func workDirectoryUrl(for taskId: String) -> URL? {
        taskDirectoryUrl(for: taskId)?.appendingPathComponent("work", isDirectory: true)
    }

    private func persistRecord(_ record: LogicalTaskRecord) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: record.toDictionary(), options: []),
              let json = String(data: data, encoding: .utf8),
              let task = record.decodedTask()
        else {
            os_log("Failed to serialize LogicalTaskRecord %@", log: log, type: .error, record.taskId)
            return false
        }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let existing = TaskStore.shared.getTask(taskId: record.taskId)
        let targetState: TaskState = record.status == .paused ? .paused : .running
        let generation: Int64 = if let existing {
            existing.state != targetState ? existing.generation + 1 : existing.generation
        } else {
            1
        }
        let resolvedCanResume: Bool? = if targetState == .paused {
            ActiveTransferRegistry.shared.getCanResume(taskId: record.taskId) ?? task.allowPause
        } else {
            existing?.canResume
        }
        let resolvedResumeJson: String? = if targetState == .paused {
            existing?.resumeDataJson ?? (resolvedCanResume == true ? encodeResumeDataJsonSync(task: task) : nil)
        } else {
            nil
        }
        let row = StoredTaskRow(
            taskId: task.taskId,
            group: task.group,
            host: getHost(task),
            taskType: task.taskType,
            parentTaskId: nil,
            priority: task.priority,
            creationTime: task.creationTime,
            state: targetState,
            generation: generation,
            taskJson: record.logicalTaskJsonString,
            notificationConfigJson: record.notificationConfigJsonString ?? existing?.notificationConfigJson,
            resumeDataJson: resolvedResumeJson,
            canResume: resolvedCanResume,
            retryHighWaterBytes: existing?.retryHighWaterBytes ?? 0,
            retryTotalUsed: existing?.retryTotalUsed ?? 0,
            compositeStateJson: json,
            createdAtMs: existing?.createdAtMs ?? nowMs,
            updatedAtMs: nowMs
        )
        TaskStore.shared.upsertTask(row)
        return true
    }

    private func encodeResumeDataJsonSync(task: Task) -> String? {
        let resumeData = ResumeData(task: task, data: "")
        guard let data = try? JSONEncoder().encode(resumeData) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func getOrLoadRecord(taskId: String) -> LogicalTaskRecord? {
        if let cached = stateLock.withLock({ activeRecords[taskId] }) {
            return cached
        }
        guard let row = TaskStore.shared.getTask(taskId: taskId),
              let json = row.compositeStateJson,
              let data = json.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let record = LogicalTaskRecord.fromDictionary(dict)
        else {
            return nil
        }
        stateLock.withLock {
            if activeRecords[taskId] == nil {
                activeRecords[taskId] = record
                subTaskProgress[taskId] = [:]
            }
        }
        return stateLock.withLock { activeRecords[taskId] }
    }

    private func loadAllPersistedRecords() -> [LogicalTaskRecord] {
        var resultById: [String: LogicalTaskRecord] = stateLock.withLock { activeRecords }
        for row in TaskStore.shared.queryTasks(states: [.running, .paused], includeChildren: false) {
            guard row.taskType == "LogicalTask",
                  let json = row.compositeStateJson,
                  let data = json.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let record = LogicalTaskRecord.fromDictionary(dict)
            else {
                continue
            }
            if resultById[record.taskId] == nil {
                resultById[record.taskId] = record
                stateLock.withLock {
                    if activeRecords[record.taskId] == nil {
                        activeRecords[record.taskId] = record
                        subTaskProgress[record.taskId] = [:]
                    }
                }
            }
        }
        return Array(resultById.values)
    }

    private func deleteRecordDirectory(for taskId: String) {
        _ = TaskStore.shared.deleteTask(taskId: taskId)
        if let dir = taskDirectoryUrl(for: taskId) {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
