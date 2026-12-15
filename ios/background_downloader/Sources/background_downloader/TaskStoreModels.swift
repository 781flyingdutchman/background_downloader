//
//  TaskStoreModels.swift
//  background_downloader
//
//  Unified SQLite v2 TaskStore row models and constants for iOS.
//

import Foundation

enum TaskState: String {
    case dependent
    case scheduled
    case queued
    case running
    case retrying
    case paused
    case failedResumable = "failed_resumable"
}

struct StoredTaskRow {
    var taskId: String
    var group: String
    var host: String
    var taskType: String
    var parentTaskId: String? = nil
    var priority: Int
    var creationTime: Int64
    var state: TaskState
    var generation: Int64 = 1
    var taskJson: String
    var notificationConfigJson: String? = nil
    var resumeDataJson: String? = nil
    var canResume: Bool? = nil
    var nextRunAtMs: Int64? = nil
    var retryHighWaterBytes: Int64 = 0
    var retryTotalUsed: Int = 0
    var depRequiresStatus: Int? = nil
    var depMatchedAny: Bool = false
    var compositeStateJson: String? = nil
    var platformRef: String? = nil
    var tempFilePath: String? = nil
    var createdAtMs: Int64
    var updatedAtMs: Int64
}

struct QueuedTaskMeta {
    let taskId: String
    let priority: Int
    let creationTime: Int64
    let host: String
    let group: String
}

struct RecentCompletionRow {
    let taskId: String
    let statusOrdinal: Int
    let finishedAtMs: Int64
}

struct StoredNotificationTapRow {
    let notificationId: Int
    let token: String
    let taskJson: String
    let notificationConfigJson: String?
    let notificationType: Int
    let updatedAtMs: Int64
}

struct StoredTaskRecordRow {
    let taskId: String
    let group: String
    let statusOrdinal: Int
    let progress: Double
    let expectedFileSize: Int64
    let creationTime: Int64
    let recordJson: String
    let updatedAtMs: Int64
}

enum TaskStoreConstants {
    static let eventTypeStatus = "status"
    static let eventTypeProgress = "progress"
    static let settingMigratedV1ToV2 = "migrated_v1_to_v2"
    static let settingMigratedLogicalTasksV2 = "migrated_logical_tasks_v2"
    static let settingMigratedLocalStoreTaskRecords = "migrated_localstore_task_records"
    static let sqliteInChunkSize = 500
    static let activeStates: Set<TaskState> = [.dependent, .scheduled, .queued, .running, .retrying]
    static let activeStatesWithoutRetry: Set<TaskState> = [.dependent, .scheduled, .queued, .running]
    static let taskForIdStates: Set<TaskState> = [.dependent, .scheduled, .queued, .running, .retrying, .paused]
    static let pausedAndFailedResumableStates: Set<TaskState> = [.paused, .failedResumable]
}
