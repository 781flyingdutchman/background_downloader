//
//  TaskStoreMigrator.swift
//  background_downloader
//
//  Legacy v1 DTOs and one-time v1 -> v2 migrator for iOS.
//

import Foundation
import os.log

// MARK: - Legacy v1 DTOs (used by TaskStoreMigrator & unit tests)

/// Persisted v1 payload describing a task waiting for its next native retry attempt on iOS.
struct RetryItem: Encodable {
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
    let scheduledAtMs: Int64
    let retryAtMs: Int64
    let scheduleToken: Int64
}

extension RetryItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case task
        case notificationConfigJsonString
        case resumeDataAsBase64String
        case scheduledAtMs
        case retryAtMs
        case scheduleToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(Task.self, forKey: .task)
        notificationConfigJsonString = try container.decodeIfPresent(String.self, forKey: .notificationConfigJsonString)
        resumeDataAsBase64String = try container.decodeIfPresent(String.self, forKey: .resumeDataAsBase64String) ?? ""
        scheduledAtMs = try container.decodeIfPresent(Int64.self, forKey: .scheduledAtMs) ?? 0
        retryAtMs = try container.decodeIfPresent(Int64.self, forKey: .retryAtMs) ?? 0
        scheduleToken = try container.decodeIfPresent(Int64.self, forKey: .scheduleToken) ?? 0
    }
}

/// Persisted v1 progress-aware retry state for a task on iOS.
struct RetryProgressState: Codable {
    var highWaterMarkBytes: Int64 = 0
    var totalRetriesUsed: Int = 0
}

/// Persisted v1 payload describing a task scheduled to start at/after `earliestStartTimeMs`.
struct ScheduledItem: Encodable {
    let task: Task
    let rawTaskJsonString: String
    let notificationConfigJsonString: String?
    let scheduledAtMs: Int64
    let earliestStartTimeMs: Int64
    let isLogicalTask: Bool
    let scheduleToken: Int64
}

extension ScheduledItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case task
        case rawTaskJsonString
        case notificationConfigJsonString
        case scheduledAtMs
        case earliestStartTimeMs
        case isLogicalTask
        case scheduleToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(Task.self, forKey: .task)
        rawTaskJsonString = try container.decodeIfPresent(String.self, forKey: .rawTaskJsonString) ?? ""
        notificationConfigJsonString = try container.decodeIfPresent(String.self, forKey: .notificationConfigJsonString)
        scheduledAtMs = try container.decodeIfPresent(Int64.self, forKey: .scheduledAtMs) ?? 0
        earliestStartTimeMs = try container.decodeIfPresent(Int64.self, forKey: .earliestStartTimeMs) ?? 0
        isLogicalTask = try container.decodeIfPresent(Bool.self, forKey: .isLogicalTask) ?? false
        scheduleToken = try container.decodeIfPresent(Int64.self, forKey: .scheduleToken) ?? 0
    }
}

/// Persisted v1 payload describing a task waiting for prerequisite task IDs to finish.
struct DependentItem: Codable {
    let task: Task
    let rawTaskJsonString: String
    let notificationConfigJsonString: String?
    var remainingDependencyIds: [String]
    let startAfterRequires: Int?
    let createdAtMs: Int64
    var matchedAny: Bool

    enum CodingKeys: String, CodingKey {
        case task
        case rawTaskJsonString
        case notificationConfigJsonString
        case remainingDependencyIds
        case startAfterRequires
        case createdAtMs
        case matchedAny
    }

    init(
        task: Task,
        rawTaskJsonString: String,
        notificationConfigJsonString: String?,
        remainingDependencyIds: [String],
        startAfterRequires: Int?,
        createdAtMs: Int64,
        matchedAny: Bool = false
    ) {
        self.task = task
        self.rawTaskJsonString = rawTaskJsonString
        self.notificationConfigJsonString = notificationConfigJsonString
        self.remainingDependencyIds = remainingDependencyIds
        self.startAfterRequires = startAfterRequires
        self.createdAtMs = createdAtMs
        self.matchedAny = matchedAny
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(Task.self, forKey: .task)
        rawTaskJsonString = try container.decode(String.self, forKey: .rawTaskJsonString)
        notificationConfigJsonString = try container.decodeIfPresent(String.self, forKey: .notificationConfigJsonString)
        remainingDependencyIds = try container.decode([String].self, forKey: .remainingDependencyIds)
        startAfterRequires = try container.decodeIfPresent(Int.self, forKey: .startAfterRequires)
        createdAtMs = try container.decode(Int64.self, forKey: .createdAtMs)
        matchedAny = try container.decodeIfPresent(Bool.self, forKey: .matchedAny) ?? false
    }
}

/// Persisted v1 record of a recently finished task's final status (within 10s window).
struct RecentCompletion: Codable {
    let taskId: String
    let statusRawValue: Int
    let finishedAtMs: Int64
}

/// Idempotent one-time migrator from v1 `kv_store` + `holding_queue` tables to v2 normalized
/// `TaskStore` tables on iOS.
enum TaskStoreMigrator {
    @discardableResult
    static func migrateV1ToV2(
        nativeStore: NativeStore,
        taskStore: TaskStore,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0),
        includeLogicalTasks: Bool = true
    ) -> Bool {
        if taskStore.getSetting(key: TaskStoreConstants.settingMigratedV1ToV2) == "1" {
            return false
        }
        do {
            return try taskStore.inTransaction {
                if taskStore.getSetting(key: TaskStoreConstants.settingMigratedV1ToV2) == "1" {
                    return false
                }
                let decoder = JSONDecoder()

                var retryStates = [String: RetryProgressState]()
                for (taskId, raw) in nativeStore.getAll(namespace: .retryState) {
                    if let data = raw.data(using: .utf8),
                       let decoded = try? decoder.decode(RetryProgressState.self, from: data) {
                        retryStates[taskId] = decoded
                    } else {
                        os_log("TaskStoreMigrator: skipping corrupt retry_state %@", log: log, type: .info, taskId)
                    }
                }

                var resumeDataMap = [String: (ResumeData, String)]()
                for (taskId, raw) in nativeStore.getAll(namespace: .resumeData) {
                    if let data = raw.data(using: .utf8),
                       let decoded = try? decoder.decode(ResumeData.self, from: data) {
                        resumeDataMap[taskId] = (decoded, raw)
                    } else {
                        os_log("TaskStoreMigrator: skipping corrupt resume_data %@", log: log, type: .info, taskId)
                    }
                }

                let tempUploadFiles = nativeStore.getAll(namespace: .tempUploadFiles)

                // 1. logical_tasks (highest precedence for LogicalTasks when enabled)
                if includeLogicalTasks {
                    for (taskId, raw) in nativeStore.getAll(namespace: .logicalTasks) {
                        guard let data = raw.data(using: .utf8),
                              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                              let logicalTaskJson = dict["logicalTaskJsonString"] as? String,
                              let task = taskFrom(jsonString: logicalTaskJson) else {
                            os_log("TaskStoreMigrator: skipping corrupt logical_task %@", log: log, type: .info, taskId)
                            continue
                        }
                        let statusRaw = (dict["status"] as? NSNumber)?.intValue ?? TaskStatus.enqueued.rawValue
                        let state: TaskState = statusRaw == TaskStatus.paused.rawValue ? .paused : .running
                        let retryState = retryStates[task.taskId]
                        let resumeJson = resumeDataMap[task.taskId]?.1
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId: task.taskId,
                                group: task.group,
                                host: getHost(task),
                                taskType: task.taskType,
                                parentTaskId: compositeParentId(task: task),
                                priority: task.priority,
                                creationTime: task.creationTime,
                                state: state,
                                generation: 1,
                                taskJson: logicalTaskJson,
                                notificationConfigJson: dict["notificationConfigJsonString"] as? String,
                                resumeDataJson: resumeJson,
                                canResume: state == .paused ? (resumeJson != nil || task.allowPause) : nil,
                                retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                                retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                                compositeStateJson: raw,
                                tempFilePath: tempUploadFiles[task.taskId],
                                createdAtMs: task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                    }
                }

                // 2. dependent_tasks
                for (taskId, raw) in nativeStore.getAll(namespace: .dependentTasks) {
                    guard let data = raw.data(using: .utf8),
                          let item = try? decoder.decode(DependentItem.self, from: data) else {
                        os_log("TaskStoreMigrator: skipping corrupt dependent_task %@", log: log, type: .info, taskId)
                        continue
                    }
                    if !taskStore.hasTask(taskId: item.task.taskId) {
                        let retryState = retryStates[item.task.taskId]
                        let taskJson = item.rawTaskJsonString.isEmpty ? (jsonStringFor(task: item.task) ?? "") : item.rawTaskJsonString
                        guard !taskJson.isEmpty else { continue }
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId: item.task.taskId,
                                group: item.task.group,
                                host: getHost(item.task),
                                taskType: item.task.taskType,
                                parentTaskId: logicalParentId(task: item.task),
                                priority: item.task.priority,
                                creationTime: item.task.creationTime,
                                state: .dependent,
                                generation: 1,
                                taskJson: taskJson,
                                notificationConfigJson: item.notificationConfigJsonString,
                                retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                                retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                                depRequiresStatus: item.startAfterRequires,
                                depMatchedAny: item.matchedAny,
                                tempFilePath: tempUploadFiles[item.task.taskId],
                                createdAtMs: item.createdAtMs > 0 ? item.createdAtMs : item.task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                        taskStore.setDependencies(taskId: item.task.taskId, dependsOnIds: item.remainingDependencyIds)
                    }
                }

                // 3. scheduled_tasks
                for (taskId, raw) in nativeStore.getAll(namespace: .scheduledTasks) {
                    guard let data = raw.data(using: .utf8),
                          let item = try? decoder.decode(ScheduledItem.self, from: data) else {
                        os_log("TaskStoreMigrator: skipping corrupt scheduled_task %@", log: log, type: .info, taskId)
                        continue
                    }
                    if !taskStore.hasTask(taskId: item.task.taskId) {
                        let retryState = retryStates[item.task.taskId]
                        let taskJson = item.rawTaskJsonString.isEmpty ? (jsonStringFor(task: item.task) ?? "") : item.rawTaskJsonString
                        guard !taskJson.isEmpty else { continue }
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId: item.task.taskId,
                                group: item.task.group,
                                host: getHost(item.task),
                                taskType: item.task.taskType,
                                parentTaskId: logicalParentId(task: item.task),
                                priority: item.task.priority,
                                creationTime: item.task.creationTime,
                                state: .scheduled,
                                generation: 1,
                                taskJson: taskJson,
                                notificationConfigJson: item.notificationConfigJsonString,
                                nextRunAtMs: item.earliestStartTimeMs,
                                retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                                retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                                tempFilePath: tempUploadFiles[item.task.taskId],
                                createdAtMs: item.scheduledAtMs > 0 ? item.scheduledAtMs : item.task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                    }
                }

                // 4. retry_tasks
                for (taskId, raw) in nativeStore.getAll(namespace: .retryTasks) {
                    guard let data = raw.data(using: .utf8),
                          let item = try? decoder.decode(RetryItem.self, from: data),
                          let taskJson = jsonStringFor(task: item.task) else {
                        os_log("TaskStoreMigrator: skipping corrupt retry_task %@", log: log, type: .info, taskId)
                        continue
                    }
                    if !taskStore.hasTask(taskId: item.task.taskId) {
                        let retryState = retryStates[item.task.taskId]
                        let resumeJson: String?
                        if !item.resumeDataAsBase64String.isEmpty,
                           let rdData = try? JSONEncoder().encode(ResumeData(task: item.task, data: item.resumeDataAsBase64String)),
                           let encodedRd = String(data: rdData, encoding: .utf8) {
                            resumeJson = encodedRd
                        } else {
                            resumeJson = resumeDataMap[item.task.taskId]?.1
                        }
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId: item.task.taskId,
                                group: item.task.group,
                                host: getHost(item.task),
                                taskType: item.task.taskType,
                                parentTaskId: logicalParentId(task: item.task),
                                priority: item.task.priority,
                                creationTime: item.task.creationTime,
                                state: .retrying,
                                generation: 1,
                                taskJson: taskJson,
                                notificationConfigJson: item.notificationConfigJsonString,
                                resumeDataJson: resumeJson,
                                nextRunAtMs: item.retryAtMs,
                                retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                                retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                                tempFilePath: tempUploadFiles[item.task.taskId],
                                createdAtMs: item.scheduledAtMs > 0 ? item.scheduledAtMs : item.task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                    }
                }

                // 5. holding_queue
                for item in nativeStore.allOrdered() {
                    guard !taskStore.hasTask(taskId: item.task.taskId),
                          let taskJson = jsonStringFor(task: item.task) else {
                        continue
                    }
                    let retryState = retryStates[item.task.taskId]
                    let resumeJson: String?
                    if !item.resumeDataAsBase64String.isEmpty,
                       let rdData = try? JSONEncoder().encode(ResumeData(task: item.task, data: item.resumeDataAsBase64String)),
                       let encodedRd = String(data: rdData, encoding: .utf8) {
                        resumeJson = encodedRd
                    } else {
                        resumeJson = resumeDataMap[item.task.taskId]?.1
                    }
                    let createdAtMs = Int64(item.created.timeIntervalSince1970 * 1000.0)
                    taskStore.upsertTask(
                        StoredTaskRow(
                            taskId: item.task.taskId,
                            group: item.task.group,
                            host: getHost(item.task),
                            taskType: item.task.taskType,
                            parentTaskId: logicalParentId(task: item.task),
                            priority: item.task.priority,
                            creationTime: item.task.creationTime,
                            state: .queued,
                            generation: 1,
                            taskJson: taskJson,
                            notificationConfigJson: item.notificationConfigJsonString,
                            resumeDataJson: resumeJson,
                            retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                            retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                            tempFilePath: tempUploadFiles[item.task.taskId],
                            createdAtMs: createdAtMs,
                            updatedAtMs: nowMs
                        )
                    )
                }

                // 6. paused_tasks
                for (taskId, raw) in nativeStore.getAll(namespace: .pausedTasks) {
                    guard let task = taskFrom(jsonString: raw) else {
                        os_log("TaskStoreMigrator: skipping corrupt paused_task %@", log: log, type: .info, taskId)
                        continue
                    }
                    if !includeLogicalTasks && isLogicalTask(task: task) {
                        continue
                    }
                    if !taskStore.hasTask(taskId: task.taskId) {
                        let retryState = retryStates[task.taskId]
                        let resumeJson = resumeDataMap[task.taskId]?.1
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId: task.taskId,
                                group: task.group,
                                host: getHost(task),
                                taskType: task.taskType,
                                parentTaskId: compositeParentId(task: task),
                                priority: task.priority,
                                creationTime: task.creationTime,
                                state: .paused,
                                generation: 1,
                                taskJson: raw,
                                resumeDataJson: resumeJson,
                                canResume: resumeJson != nil,
                                retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                                retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                                tempFilePath: tempUploadFiles[task.taskId],
                                createdAtMs: task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                    }
                }

                // 7. recent_completions
                for (taskId, raw) in nativeStore.getAll(namespace: .recentCompletions) {
                    guard let data = raw.data(using: .utf8),
                          let entry = try? decoder.decode(RecentCompletion.self, from: data) else {
                        os_log("TaskStoreMigrator: skipping corrupt recent_completion %@", log: log, type: .info, taskId)
                        continue
                    }
                    taskStore.putRecentCompletion(
                        RecentCompletionRow(
                            taskId: entry.taskId,
                            statusOrdinal: entry.statusRawValue,
                            finishedAtMs: entry.finishedAtMs
                        )
                    )
                }

                // 7b. orphan resume_data -> failed_resumable (e.g. failed tasks with resume data, or chunk resume data)
                for (_, (resumeData, raw)) in resumeDataMap {
                    let task = resumeData.task
                    if !includeLogicalTasks && isLogicalTask(task: task) {
                        continue
                    }
                    if !taskStore.hasTask(taskId: task.taskId),
                       let taskJson = jsonStringFor(task: task) {
                        let retryState = retryStates[task.taskId]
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
                                retryHighWaterBytes: retryState?.highWaterMarkBytes ?? 0,
                                retryTotalUsed: retryState?.totalRetriesUsed ?? 0,
                                tempFilePath: tempUploadFiles[task.taskId],
                                createdAtMs: task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                    }
                }

                // 8. status_updates & progress_updates -> undelivered_events
                for (taskId, payload) in nativeStore.getAll(namespace: .statusUpdates) {
                    taskStore.putUndeliveredEvent(
                        eventType: TaskStoreConstants.eventTypeStatus,
                        taskId: taskId,
                        payload: payload,
                        updatedAtMs: nowMs
                    )
                }
                for (taskId, payload) in nativeStore.getAll(namespace: .progressUpdates) {
                    taskStore.putUndeliveredEvent(
                        eventType: TaskStoreConstants.eventTypeProgress,
                        taskId: taskId,
                        payload: payload,
                        updatedAtMs: nowMs
                    )
                }

                taskStore.putSetting(key: TaskStoreConstants.settingMigratedV1ToV2, value: "1", updatedAtMs: nowMs)
                return true
            }
        } catch {
            os_log("TaskStoreMigrator failed: %@", log: log, type: .error, error.localizedDescription)
            return false
        }
    }

    /// Phase 3 idempotent migration: moves legacy [NativeStoreNamespace.logicalTasks] and any
    /// skipped logical paused entries into `tasks.composite_state_json`. Uses its own
    /// [TaskStoreConstants.settingMigratedLogicalTasksV2] flag so Phase 2B installs where
    /// `migrated_v1_to_v2` is already "1" are migrated cleanly.
    @discardableResult
    static func migrateLogicalTasksIfNeeded(
        nativeStore: NativeStore,
        taskStore: TaskStore,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) -> Bool {
        if taskStore.getSetting(key: TaskStoreConstants.settingMigratedLogicalTasksV2) == "1" {
            return false
        }
        do {
            return try taskStore.inTransaction {
                if taskStore.getSetting(key: TaskStoreConstants.settingMigratedLogicalTasksV2) == "1" {
                    return false
                }
                let decoder = JSONDecoder()

                var retryStates = [String: RetryProgressState]()
                for (taskId, raw) in nativeStore.getAll(namespace: .retryState) {
                    if let data = raw.data(using: .utf8),
                       let decoded = try? decoder.decode(RetryProgressState.self, from: data) {
                        retryStates[taskId] = decoded
                    }
                }

                var resumeDataMap = [String: (ResumeData, String)]()
                for (taskId, raw) in nativeStore.getAll(namespace: .resumeData) {
                    if let data = raw.data(using: .utf8),
                       let decoded = try? decoder.decode(ResumeData.self, from: data) {
                        resumeDataMap[taskId] = (decoded, raw)
                    }
                }

                let tempUploadFiles = nativeStore.getAll(namespace: .tempUploadFiles)

                for (taskId, raw) in nativeStore.getAll(namespace: .logicalTasks) {
                    if let data = raw.data(using: .utf8),
                       let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                       let logicalTaskJson = dict["logicalTaskJsonString"] as? String,
                       let task = taskFrom(jsonString: logicalTaskJson) {
                        let existing = taskStore.getTask(taskId: task.taskId)
                        if existing == nil || existing?.compositeStateJson == nil {
                            let statusRaw = (dict["status"] as? NSNumber)?.intValue ?? TaskStatus.enqueued.rawValue
                            let state: TaskState = statusRaw == TaskStatus.paused.rawValue ? .paused : .running
                            let retryState = retryStates[task.taskId]
                            let resumeJson = existing?.resumeDataJson ?? resumeDataMap[task.taskId]?.1
                            let canResume: Bool? = state == .paused
                                ? (existing?.canResume ?? (resumeJson != nil || task.allowPause))
                                : existing?.canResume
                            taskStore.upsertTask(
                                StoredTaskRow(
                                    taskId: task.taskId,
                                    group: task.group,
                                    host: getHost(task),
                                    taskType: task.taskType,
                                    parentTaskId: compositeParentId(task: task),
                                    priority: task.priority,
                                    creationTime: task.creationTime,
                                    state: state,
                                    generation: (existing?.generation ?? 0) + 1,
                                    taskJson: logicalTaskJson,
                                    notificationConfigJson: (dict["notificationConfigJsonString"] as? String)
                                        ?? existing?.notificationConfigJson,
                                    resumeDataJson: resumeJson,
                                    canResume: canResume,
                                    retryHighWaterBytes: retryState?.highWaterMarkBytes ?? existing?.retryHighWaterBytes ?? 0,
                                    retryTotalUsed: retryState?.totalRetriesUsed ?? existing?.retryTotalUsed ?? 0,
                                    compositeStateJson: raw,
                                    tempFilePath: tempUploadFiles[task.taskId] ?? existing?.tempFilePath,
                                    createdAtMs: existing?.createdAtMs ?? task.creationTime,
                                    updatedAtMs: nowMs
                                )
                            )
                        }
                    } else {
                        os_log("TaskStoreMigrator: skipping corrupt logical_task %@", log: log, type: .info, taskId)
                    }
                    nativeStore.delete(namespace: .logicalTasks, key: taskId)
                }

                for (taskId, raw) in nativeStore.getAll(namespace: .pausedTasks) {
                    guard let task = taskFrom(jsonString: raw), isLogicalTask(task: task) else {
                        continue
                    }
                    if !taskStore.hasTask(taskId: task.taskId) {
                        let resumeJson = resumeDataMap[task.taskId]?.1
                        taskStore.upsertTask(
                            StoredTaskRow(
                                taskId: task.taskId,
                                group: task.group,
                                host: getHost(task),
                                taskType: task.taskType,
                                parentTaskId: compositeParentId(task: task),
                                priority: task.priority,
                                creationTime: task.creationTime,
                                state: .paused,
                                generation: 1,
                                taskJson: raw,
                                resumeDataJson: resumeJson,
                                canResume: resumeJson != nil || task.allowPause,
                                createdAtMs: task.creationTime,
                                updatedAtMs: nowMs
                            )
                        )
                    }
                    nativeStore.delete(namespace: .pausedTasks, key: taskId)
                }

                taskStore.putSetting(key: TaskStoreConstants.settingMigratedLogicalTasksV2, value: "1", updatedAtMs: nowMs)
                return true
            }
        } catch {
            os_log("TaskStoreMigrator.migrateLogicalTasksIfNeeded failed: %@", log: log, type: .error, error.localizedDescription)
            return false
        }
    }
}
