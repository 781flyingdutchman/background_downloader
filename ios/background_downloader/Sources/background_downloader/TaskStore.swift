//
//  TaskStore.swift
//  background_downloader
//
//  Unified SQLite v2 TaskStore and v1 -> v2 migrator for iOS.
//

import Foundation
import SQLite3
import os.log

private let taskStoreSqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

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

/// Normalized SQLite v2 task repository backed by [NativeStore].
final class TaskStore {
    static let shared: TaskStore = {
        let store = TaskStore(nativeStore: NativeStore.shared)
        TaskStoreMigrator.migrateV1ToV2(
            nativeStore: NativeStore.shared,
            taskStore: store,
            includeLogicalTasks: false
        )
        TaskStoreMigrator.migrateLogicalTasksIfNeeded(
            nativeStore: NativeStore.shared,
            taskStore: store
        )
        return store
    }()

    private static let taskColumns = """
        task_id, task_group, host, task_type, parent_task_id, priority, creation_time, state, \
        generation, task_json, notification_config_json, resume_data_json, can_resume, \
        next_run_at_ms, retry_high_water_bytes, retry_total_used, dep_requires_status, \
        dep_matched_any, composite_state_json, platform_ref, temp_file_path, \
        created_at_ms, updated_at_ms
        """

    private static let taskRecordColumns = """
        task_id, task_group, status_ordinal, progress, expected_file_size, \
        creation_time, record_json, updated_at_ms
        """

    private let nativeStore: NativeStore

    init(nativeStore: NativeStore) {
        self.nativeStore = nativeStore
    }

    @discardableResult
    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try nativeStore.inTransaction { _ in
            try body()
        }
    }

    private func runTransactionOrLog<T>(context: String, defaultValue: T, _ body: () throws -> T) -> T {
        do {
            return try inTransaction(body)
        } catch {
            os_log("TaskStore transaction error (%@): %@", log: log, type: .error, context, error.localizedDescription)
            return defaultValue
        }
    }

    // MARK: - Tasks

    func upsertTask(_ row: StoredTaskRow) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            upsertTaskLocked(db: db, row: row)
        }
    }

    func getTask(taskId: String) -> StoredTaskRow? {
        nativeStore.withDatabase { db in
            guard let db else { return nil }
            return getTaskLocked(db: db, taskId: taskId)
        }
    }

    func hasTask(taskId: String) -> Bool {
        nativeStore.withDatabase { db in
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT 1 FROM tasks WHERE task_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: taskId)
            return sqlite3_step(stmt) == SQLITE_ROW
        }
    }

    func queryTasks(
        group: String? = nil,
        states: Set<TaskState>? = nil,
        includeChildren: Bool = false,
        parentTaskId: String? = nil
    ) -> [StoredTaskRow] {
        if let states, states.isEmpty {
            return []
        }
        return nativeStore.withDatabase { db in
            guard let db else { return [] }
            var whereClauses = [String]()
            var args = [String]()
            if let group {
                whereClauses.append("task_group = ?")
                args.append(group)
            }
            if let parentTaskId {
                whereClauses.append("parent_task_id = ?")
                args.append(parentTaskId)
            } else if !includeChildren {
                whereClauses.append("parent_task_id IS NULL")
            }
            if let states {
                let sortedStates = states.map { $0.rawValue }.sorted()
                let placeholders = Array(repeating: "?", count: sortedStates.count).joined(separator: ",")
                whereClauses.append("state IN (\(placeholders))")
                args.append(contentsOf: sortedStates)
            }
            let whereSql = whereClauses.isEmpty ? "" : " WHERE \(whereClauses.joined(separator: " AND "))"
            let sql = "SELECT \(Self.taskColumns) FROM tasks\(whereSql) ORDER BY priority ASC, creation_time ASC, task_id ASC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare queryTasks")
                return []
            }
            defer { sqlite3_finalize(stmt) }
            for (idx, val) in args.enumerated() {
                bindText(stmt, index: Int32(idx + 1), value: val)
            }
            var result = [StoredTaskRow]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let row = readTaskRow(stmt) {
                    result.append(row)
                }
            }
            return result
        }
    }

    func queryQueuedMeta() -> [QueuedTaskMeta] {
        nativeStore.withDatabase { db in
            guard let db else { return [] }
            let sql = """
                SELECT task_id, priority, creation_time, host, task_group FROM tasks \
                WHERE state = ? ORDER BY priority ASC, creation_time ASC, task_id ASC;
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare queryQueuedMeta")
                return []
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: TaskState.queued.rawValue)
            var result = [QueuedTaskMeta]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idC = sqlite3_column_text(stmt, 0),
                      let hostC = sqlite3_column_text(stmt, 3),
                      let groupC = sqlite3_column_text(stmt, 4) else {
                    continue
                }
                result.append(
                    QueuedTaskMeta(
                        taskId: String(cString: idC),
                        priority: Int(sqlite3_column_int(stmt, 1)),
                        creationTime: sqlite3_column_int64(stmt, 2),
                        host: String(cString: hostC),
                        group: String(cString: groupC)
                    )
                )
            }
            return result
        }
    }

    func countTasks(state: TaskState? = nil) -> Int {
        nativeStore.withDatabase { db in
            guard let db else { return 0 }
            let sql = state == nil
                ? "SELECT COUNT(*) FROM tasks;"
                : "SELECT COUNT(*) FROM tasks WHERE state = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare countTasks")
                return 0
            }
            defer { sqlite3_finalize(stmt) }
            if let state {
                bindText(stmt, index: 1, value: state.rawValue)
            }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }
    }

    func transitionTask(
        taskId: String,
        expectedState: TaskState? = nil,
        expectedGeneration: Int64? = nil,
        transform: (StoredTaskRow) -> StoredTaskRow
    ) -> StoredTaskRow? {
        runTransactionOrLog(context: "transitionTask", defaultValue: nil) {
            var transitioned: StoredTaskRow?
            nativeStore.withDatabase { db in
                guard let db, let existing = getTaskLocked(db: db, taskId: taskId) else {
                    return
                }
                if let expectedState, existing.state != expectedState {
                    return
                }
                if let expectedGeneration, existing.generation != expectedGeneration {
                    return
                }
                let updated = transform(existing)
                upsertTaskLocked(db: db, row: updated)
                transitioned = updated
            }
            return transitioned
        }
    }

    func queryTasksByIds(_ taskIds: [String]) -> [StoredTaskRow] {
        let uniqueIds = Array(Set(taskIds))
        guard !uniqueIds.isEmpty else { return [] }
        return nativeStore.withDatabase { db in
            guard let db else { return [] }
            var rows = [StoredTaskRow]()
            var idx = 0
            while idx < uniqueIds.count {
                let end = min(idx + TaskStoreConstants.sqliteInChunkSize, uniqueIds.count)
                let chunk = Array(uniqueIds[idx..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "SELECT \(Self.taskColumns) FROM tasks WHERE task_id IN (\(placeholders)) ORDER BY priority ASC, creation_time ASC, task_id ASC;",
                    -1,
                    &stmt,
                    nil
                ) == SQLITE_OK {
                    for (i, id) in chunk.enumerated() {
                        bindText(stmt, index: Int32(i + 1), value: id)
                    }
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let row = readTaskRow(stmt) {
                            rows.append(row)
                        }
                    }
                    sqlite3_finalize(stmt)
                }
                idx = end
            }
            return rows
        }
    }

    @discardableResult
    func deleteTask(taskId: String) -> StoredTaskRow? {
        runTransactionOrLog(context: "deleteTask", defaultValue: nil) {
            var existing: StoredTaskRow?
            nativeStore.withDatabase { db in
                guard let db else { return }
                existing = getTaskLocked(db: db, taskId: taskId)
                if existing != nil {
                    var stmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "DELETE FROM tasks WHERE task_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                        bindText(stmt, index: 1, value: taskId)
                        if sqlite3_step(stmt) != SQLITE_DONE {
                            nativeStore.logError(db, context: "step deleteTask")
                        }
                        sqlite3_finalize(stmt)
                    }
                    cascadeDeleteDependenciesLocked(db: db, taskIds: [taskId])
                }
            }
            return existing
        }
    }

    func deleteTasksByIds(_ taskIds: [String], states: Set<TaskState>? = nil) -> [StoredTaskRow] {
        let uniqueIds = Array(Set(taskIds))
        guard !uniqueIds.isEmpty else { return [] }
        if let states, states.isEmpty {
            return []
        }
        let sortedStates = states?.map { $0.rawValue }.sorted()
        let stateClause: String = {
            guard let sortedStates else { return "" }
            let placeholders = Array(repeating: "?", count: sortedStates.count).joined(separator: ",")
            return " AND state IN (\(placeholders))"
        }()
        return runTransactionOrLog(context: "deleteTasksByIds", defaultValue: []) {
            var removed = [StoredTaskRow]()
            nativeStore.withDatabase { db in
                guard let db else { return }
                var idx = 0
                while idx < uniqueIds.count {
                    let end = min(idx + TaskStoreConstants.sqliteInChunkSize, uniqueIds.count)
                    let chunk = Array(uniqueIds[idx..<end])
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    var selectStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "SELECT \(Self.taskColumns) FROM tasks WHERE task_id IN (\(placeholders))\(stateClause);", -1, &selectStmt, nil) == SQLITE_OK {
                        var bindIdx: Int32 = 1
                        for id in chunk {
                            bindText(selectStmt, index: bindIdx, value: id)
                            bindIdx += 1
                        }
                        if let sortedStates {
                            for stateVal in sortedStates {
                                bindText(selectStmt, index: bindIdx, value: stateVal)
                                bindIdx += 1
                            }
                        }
                        while sqlite3_step(selectStmt) == SQLITE_ROW {
                            if let row = readTaskRow(selectStmt) {
                                removed.append(row)
                            }
                        }
                        sqlite3_finalize(selectStmt)
                    }
                    var delStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "DELETE FROM tasks WHERE task_id IN (\(placeholders))\(stateClause);", -1, &delStmt, nil) == SQLITE_OK {
                        var bindIdx: Int32 = 1
                        for id in chunk {
                            bindText(delStmt, index: bindIdx, value: id)
                            bindIdx += 1
                        }
                        if let sortedStates {
                            for stateVal in sortedStates {
                                bindText(delStmt, index: bindIdx, value: stateVal)
                                bindIdx += 1
                            }
                        }
                        if sqlite3_step(delStmt) != SQLITE_DONE {
                            nativeStore.logError(db, context: "step deleteTasksByIds")
                        }
                        sqlite3_finalize(delStmt)
                    }
                    idx = end
                }
                if !removed.isEmpty {
                    cascadeDeleteDependenciesLocked(db: db, taskIds: removed.map { $0.taskId })
                }
            }
            return removed
        }
    }

    func deleteTasksByGroup(
        _ group: String,
        states: Set<TaskState>? = nil,
        includeChildren: Bool = false
    ) -> [StoredTaskRow] {
        if let states, states.isEmpty {
            return []
        }
        return runTransactionOrLog(context: "deleteTasksByGroup", defaultValue: []) {
            var removed = [StoredTaskRow]()
            nativeStore.withDatabase { db in
                guard let db else { return }
                var whereClauses = ["task_group = ?"]
                var args = [group]
                if !includeChildren {
                    whereClauses.append("parent_task_id IS NULL")
                }
                if let states {
                    let sortedStates = states.map { $0.rawValue }.sorted()
                    let placeholders = Array(repeating: "?", count: sortedStates.count).joined(separator: ",")
                    whereClauses.append("state IN (\(placeholders))")
                    args.append(contentsOf: sortedStates)
                }
                let whereSql = whereClauses.joined(separator: " AND ")
                var selectStmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "SELECT \(Self.taskColumns) FROM tasks WHERE \(whereSql) ORDER BY priority ASC, creation_time ASC, task_id ASC;",
                    -1,
                    &selectStmt,
                    nil
                ) == SQLITE_OK {
                    for (i, val) in args.enumerated() {
                        bindText(selectStmt, index: Int32(i + 1), value: val)
                    }
                    while sqlite3_step(selectStmt) == SQLITE_ROW {
                        if let row = readTaskRow(selectStmt) {
                            removed.append(row)
                        }
                    }
                    sqlite3_finalize(selectStmt)
                }
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM tasks WHERE \(whereSql);", -1, &delStmt, nil) == SQLITE_OK {
                    for (i, val) in args.enumerated() {
                        bindText(delStmt, index: Int32(i + 1), value: val)
                    }
                    if sqlite3_step(delStmt) != SQLITE_DONE {
                        nativeStore.logError(db, context: "step deleteTasksByGroup")
                    }
                    sqlite3_finalize(delStmt)
                }
                if !removed.isEmpty {
                    cascadeDeleteDependenciesLocked(db: db, taskIds: removed.map { $0.taskId })
                }
            }
            return removed
        }
    }

    private func cascadeDeleteDependenciesLocked(db: OpaquePointer, taskIds: [String]) {
        let uniqueIds = Array(Set(taskIds))
        var idx = 0
        while idx < uniqueIds.count {
            let end = min(idx + TaskStoreConstants.sqliteInChunkSize, uniqueIds.count)
            let chunk = Array(uniqueIds[idx..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM task_dependencies WHERE task_id IN (\(placeholders));", -1, &stmt, nil) == SQLITE_OK {
                for (i, id) in chunk.enumerated() {
                    bindText(stmt, index: Int32(i + 1), value: id)
                }
                if sqlite3_step(stmt) != SQLITE_DONE {
                    nativeStore.logError(db, context: "step cascadeDeleteDependencies")
                }
                sqlite3_finalize(stmt)
            }
            idx = end
        }
    }

    private func upsertTaskLocked(db: OpaquePointer, row: StoredTaskRow) {
        let sql = """
            INSERT OR REPLACE INTO tasks (
                task_id, task_group, host, task_type, parent_task_id, priority, creation_time, \
                state, generation, task_json, notification_config_json, resume_data_json, \
                can_resume, next_run_at_ms, retry_high_water_bytes, retry_total_used, \
                dep_requires_status, dep_matched_any, composite_state_json, platform_ref, \
                temp_file_path, created_at_ms, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            nativeStore.logError(db, context: "prepare upsertTask")
            return
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: row.taskId)
        bindText(stmt, index: 2, value: row.group)
        bindText(stmt, index: 3, value: row.host)
        bindText(stmt, index: 4, value: row.taskType)
        bindOptionalText(stmt, index: 5, value: row.parentTaskId)
        sqlite3_bind_int(stmt, 6, Int32(row.priority))
        sqlite3_bind_int64(stmt, 7, row.creationTime)
        bindText(stmt, index: 8, value: row.state.rawValue)
        sqlite3_bind_int64(stmt, 9, row.generation)
        bindText(stmt, index: 10, value: row.taskJson)
        bindOptionalText(stmt, index: 11, value: row.notificationConfigJson)
        bindOptionalText(stmt, index: 12, value: row.resumeDataJson)
        if let canResume = row.canResume {
            sqlite3_bind_int(stmt, 13, canResume ? 1 : 0)
        } else {
            sqlite3_bind_null(stmt, 13)
        }
        if let nextRunAtMs = row.nextRunAtMs {
            sqlite3_bind_int64(stmt, 14, nextRunAtMs)
        } else {
            sqlite3_bind_null(stmt, 14)
        }
        sqlite3_bind_int64(stmt, 15, row.retryHighWaterBytes)
        sqlite3_bind_int(stmt, 16, Int32(row.retryTotalUsed))
        if let depReq = row.depRequiresStatus {
            sqlite3_bind_int(stmt, 17, Int32(depReq))
        } else {
            sqlite3_bind_null(stmt, 17)
        }
        sqlite3_bind_int(stmt, 18, row.depMatchedAny ? 1 : 0)
        bindOptionalText(stmt, index: 19, value: row.compositeStateJson)
        bindOptionalText(stmt, index: 20, value: row.platformRef)
        bindOptionalText(stmt, index: 21, value: row.tempFilePath)
        sqlite3_bind_int64(stmt, 22, row.createdAtMs)
        sqlite3_bind_int64(stmt, 23, row.updatedAtMs)
        if sqlite3_step(stmt) != SQLITE_DONE {
            nativeStore.logError(db, context: "step upsertTask")
        }
    }

    private func getTaskLocked(db: OpaquePointer, taskId: String) -> StoredTaskRow? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(Self.taskColumns) FROM tasks WHERE task_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            nativeStore.logError(db, context: "prepare getTask")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: taskId)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readTaskRow(stmt)
    }

    private func readTaskRow(_ stmt: OpaquePointer?) -> StoredTaskRow? {
        guard let taskId = columnText(stmt, 0),
              let group = columnText(stmt, 1),
              let host = columnText(stmt, 2),
              let taskType = columnText(stmt, 3),
              let stateStr = columnText(stmt, 7),
              let state = TaskState(rawValue: stateStr),
              let taskJson = columnText(stmt, 9) else {
            return nil
        }
        let canResume: Bool? = sqlite3_column_type(stmt, 12) == SQLITE_NULL
            ? nil
            : (sqlite3_column_int(stmt, 12) != 0)
        let nextRunAtMs: Int64? = sqlite3_column_type(stmt, 13) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(stmt, 13)
        let depRequiresStatus: Int? = sqlite3_column_type(stmt, 16) == SQLITE_NULL
            ? nil
            : Int(sqlite3_column_int(stmt, 16))
        return StoredTaskRow(
            taskId: taskId,
            group: group,
            host: host,
            taskType: taskType,
            parentTaskId: columnText(stmt, 4),
            priority: Int(sqlite3_column_int(stmt, 5)),
            creationTime: sqlite3_column_int64(stmt, 6),
            state: state,
            generation: sqlite3_column_int64(stmt, 8),
            taskJson: taskJson,
            notificationConfigJson: columnText(stmt, 10),
            resumeDataJson: columnText(stmt, 11),
            canResume: canResume,
            nextRunAtMs: nextRunAtMs,
            retryHighWaterBytes: sqlite3_column_int64(stmt, 14),
            retryTotalUsed: Int(sqlite3_column_int(stmt, 15)),
            depRequiresStatus: depRequiresStatus,
            depMatchedAny: sqlite3_column_int(stmt, 17) != 0,
            compositeStateJson: columnText(stmt, 18),
            platformRef: columnText(stmt, 19),
            tempFilePath: columnText(stmt, 20),
            createdAtMs: sqlite3_column_int64(stmt, 21),
            updatedAtMs: sqlite3_column_int64(stmt, 22)
        )
    }

    // MARK: - Dependencies

    func setDependencies(taskId: String, dependsOnIds: [String]) {
        _ = runTransactionOrLog(context: "setDependencies", defaultValue: ()) {
            nativeStore.withDatabase { db in
                guard let db else { return }
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM task_dependencies WHERE task_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
                    bindText(delStmt, index: 1, value: taskId)
                    _ = sqlite3_step(delStmt)
                    sqlite3_finalize(delStmt)
                }
                var seen = Set<String>()
                for depId in dependsOnIds where !depId.isEmpty && seen.insert(depId).inserted {
                    var insStmt: OpaquePointer?
                    if sqlite3_prepare_v2(
                        db,
                        "INSERT OR REPLACE INTO task_dependencies (task_id, depends_on_id) VALUES (?, ?);",
                        -1,
                        &insStmt,
                        nil
                    ) == SQLITE_OK {
                        bindText(insStmt, index: 1, value: taskId)
                        bindText(insStmt, index: 2, value: depId)
                        if sqlite3_step(insStmt) != SQLITE_DONE {
                            nativeStore.logError(db, context: "step setDependencies")
                        }
                        sqlite3_finalize(insStmt)
                    }
                }
            }
        }
    }

    func getDependencies(taskId: String) -> [String] {
        nativeStore.withDatabase { db in
            guard let db else { return [] }
            return getDependenciesLocked(db: db, taskId: taskId)
        }
    }

    private func getDependenciesLocked(db: OpaquePointer, taskId: String) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT depends_on_id FROM task_dependencies WHERE task_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: taskId)
        var result = [String]()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let dep = columnText(stmt, 0) {
                result.append(dep)
            }
        }
        return result
    }

    func removeDependency(taskId: String, dependsOnId: String) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM task_dependencies WHERE task_id = ? AND depends_on_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: taskId)
                bindText(stmt, index: 2, value: dependsOnId)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    func removeAllDependenciesForTask(taskId: String) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM task_dependencies WHERE task_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: taskId)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    func findDependentTaskIds(dependsOnId: String) -> [String] {
        nativeStore.withDatabase { db in
            guard let db else { return [] }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT task_id FROM task_dependencies WHERE depends_on_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                return []
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: dependsOnId)
            var result = [String]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = columnText(stmt, 0) {
                    result.append(id)
                }
            }
            return result
        }
    }

    func hasDependencyCycle(taskId: String, dependsOnIds: [String]) -> Bool {
        nativeStore.withDatabase { db in
            guard let db else { return false }
            var visited = Set<String>()
            var stack = dependsOnIds
            while let current = stack.popLast() {
                if current == taskId {
                    return true
                }
                if !visited.insert(current).inserted {
                    continue
                }
                stack.append(contentsOf: getDependenciesLocked(db: db, taskId: current))
            }
            return false
        }
    }

    // MARK: - Recent completions

    func putRecentCompletion(_ row: RecentCompletionRow) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT OR REPLACE INTO recent_completions (task_id, status_ordinal, finished_at_ms) VALUES (?, ?, ?);",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare putRecentCompletion")
                return
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: row.taskId)
            sqlite3_bind_int(stmt, 2, Int32(row.statusOrdinal))
            sqlite3_bind_int64(stmt, 3, row.finishedAtMs)
            if sqlite3_step(stmt) != SQLITE_DONE {
                nativeStore.logError(db, context: "step putRecentCompletion")
            }
        }
    }

    func getRecentCompletion(taskId: String, minFinishedAtMs: Int64) -> RecentCompletionRow? {
        nativeStore.withDatabase { db in
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT task_id, status_ordinal, finished_at_ms FROM recent_completions WHERE task_id = ? AND finished_at_ms >= ? LIMIT 1;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: taskId)
            sqlite3_bind_int64(stmt, 2, minFinishedAtMs)
            guard sqlite3_step(stmt) == SQLITE_ROW, let id = columnText(stmt, 0) else {
                return nil
            }
            return RecentCompletionRow(
                taskId: id,
                statusOrdinal: Int(sqlite3_column_int(stmt, 1)),
                finishedAtMs: sqlite3_column_int64(stmt, 2)
            )
        }
    }

    @discardableResult
    func pruneRecentCompletions(beforeMs: Int64) -> Int {
        nativeStore.withDatabase { db in
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM recent_completions WHERE finished_at_ms < ?;", -1, &stmt, nil) == SQLITE_OK else {
                return 0
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, beforeMs)
            _ = sqlite3_step(stmt)
            return Int(sqlite3_changes(db))
        }
    }

    func clearRecentCompletions() {
        nativeStore.withDatabase { db in
            guard let db else { return }
            _ = nativeStore.execLocked(db, "DELETE FROM recent_completions;")
        }
    }

    // MARK: - Undelivered events

    func putUndeliveredEvent(eventType: String, taskId: String, payload: String, updatedAtMs: Int64) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT OR REPLACE INTO undelivered_events (event_type, task_id, payload, updated_at_ms) VALUES (?, ?, ?, ?);",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare putUndeliveredEvent")
                return
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: eventType)
            bindText(stmt, index: 2, value: taskId)
            bindText(stmt, index: 3, value: payload)
            sqlite3_bind_int64(stmt, 4, updatedAtMs)
            if sqlite3_step(stmt) != SQLITE_DONE {
                nativeStore.logError(db, context: "step putUndeliveredEvent")
            }
        }
    }

    func popAllUndeliveredEvents(eventType: String) -> [String: String] {
        runTransactionOrLog(context: "popAllUndeliveredEvents", defaultValue: [:]) {
            var map = [String: String]()
            nativeStore.withDatabase { db in
                guard let db else { return }
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT task_id, payload FROM undelivered_events WHERE event_type = ?;", -1, &stmt, nil) == SQLITE_OK {
                    bindText(stmt, index: 1, value: eventType)
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let taskId = columnText(stmt, 0), let payload = columnText(stmt, 1) {
                            map[taskId] = payload
                        }
                    }
                    sqlite3_finalize(stmt)
                }
                if !map.isEmpty {
                    var delStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "DELETE FROM undelivered_events WHERE event_type = ?;", -1, &delStmt, nil) == SQLITE_OK {
                        bindText(delStmt, index: 1, value: eventType)
                        _ = sqlite3_step(delStmt)
                        sqlite3_finalize(delStmt)
                    }
                }
            }
            return map
        }
    }

    @discardableResult
    func deleteUndeliveredEvent(eventType: String, taskId: String) -> Bool {
        nativeStore.withDatabase { db in
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM undelivered_events WHERE event_type = ? AND task_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: eventType)
            bindText(stmt, index: 2, value: taskId)
            _ = sqlite3_step(stmt)
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - Notification taps

    func putNotificationTap(_ row: StoredNotificationTapRow) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            let sql = """
                INSERT OR REPLACE INTO notification_taps \
                (notification_id, token, task_json, notification_config_json, notification_type, updated_at_ms) \
                VALUES (?, ?, ?, ?, ?, ?);
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare putNotificationTap")
                return
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(row.notificationId))
            bindText(stmt, index: 2, value: row.token)
            bindText(stmt, index: 3, value: row.taskJson)
            bindOptionalText(stmt, index: 4, value: row.notificationConfigJson)
            sqlite3_bind_int(stmt, 5, Int32(row.notificationType))
            sqlite3_bind_int64(stmt, 6, row.updatedAtMs)
            if sqlite3_step(stmt) != SQLITE_DONE {
                nativeStore.logError(db, context: "step putNotificationTap")
            }
        }
    }

    func getNotificationTap(notificationId: Int) -> StoredNotificationTapRow? {
        nativeStore.withDatabase { db in
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT notification_id, token, task_json, notification_config_json, notification_type, updated_at_ms FROM notification_taps WHERE notification_id = ? LIMIT 1;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(notificationId))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return readTapRow(stmt)
        }
    }

    func getAllNotificationTaps() -> [StoredNotificationTapRow] {
        nativeStore.withDatabase { db in
            guard let db else { return [] }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT notification_id, token, task_json, notification_config_json, notification_type, updated_at_ms FROM notification_taps;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                return []
            }
            defer { sqlite3_finalize(stmt) }
            var result = [StoredNotificationTapRow]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let row = readTapRow(stmt) {
                    result.append(row)
                }
            }
            return result
        }
    }

    @discardableResult
    func deleteNotificationTap(notificationId: Int) -> Bool {
        nativeStore.withDatabase { db in
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM notification_taps WHERE notification_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(notificationId))
            _ = sqlite3_step(stmt)
            return sqlite3_changes(db) > 0
        }
    }

    private func readTapRow(_ stmt: OpaquePointer?) -> StoredNotificationTapRow? {
        guard let token = columnText(stmt, 1),
              let taskJson = columnText(stmt, 2) else {
            return nil
        }
        return StoredNotificationTapRow(
            notificationId: Int(sqlite3_column_int(stmt, 0)),
            token: token,
            taskJson: taskJson,
            notificationConfigJson: columnText(stmt, 3),
            notificationType: Int(sqlite3_column_int(stmt, 4)),
            updatedAtMs: sqlite3_column_int64(stmt, 5)
        )
    }

    // MARK: - Settings

    func putSetting(key: String, value: String, updatedAtMs: Int64) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT OR REPLACE INTO settings (key, value, updated_at_ms) VALUES (?, ?, ?);",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare putSetting")
                return
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: key)
            bindText(stmt, index: 2, value: value)
            sqlite3_bind_int64(stmt, 3, updatedAtMs)
            if sqlite3_step(stmt) != SQLITE_DONE {
                nativeStore.logError(db, context: "step putSetting")
            }
        }
    }

    func getSetting(key: String) -> String? {
        nativeStore.withDatabase { db in
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT value FROM settings WHERE key = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: key)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return columnText(stmt, 0)
        }
    }

    @discardableResult
    func deleteSetting(key: String) -> Bool {
        nativeStore.withDatabase { db in
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM settings WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: key)
            _ = sqlite3_step(stmt)
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - Task records

    func upsertTaskRecord(_ row: StoredTaskRecordRow) {
        nativeStore.withDatabase { db in
            guard let db else { return }
            let sql = """
                INSERT OR REPLACE INTO task_records \
                (task_id, task_group, status_ordinal, progress, expected_file_size, creation_time, record_json, updated_at_ms) \
                VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare upsertTaskRecord")
                return
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: row.taskId)
            bindText(stmt, index: 2, value: row.group)
            sqlite3_bind_int(stmt, 3, Int32(row.statusOrdinal))
            sqlite3_bind_double(stmt, 4, row.progress)
            sqlite3_bind_int64(stmt, 5, row.expectedFileSize)
            sqlite3_bind_int64(stmt, 6, row.creationTime)
            bindText(stmt, index: 7, value: row.recordJson)
            sqlite3_bind_int64(stmt, 8, row.updatedAtMs)
            if sqlite3_step(stmt) != SQLITE_DONE {
                nativeStore.logError(db, context: "step upsertTaskRecord")
            }
        }
    }

    func getTaskRecord(taskId: String) -> StoredTaskRecordRow? {
        nativeStore.withDatabase { db in
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT \(Self.taskRecordColumns) FROM task_records WHERE task_id = ? LIMIT 1;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: taskId)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return readTaskRecordRow(stmt)
        }
    }

    func queryTaskRecords(group: String? = nil, statusOrdinal: Int? = nil) -> [StoredTaskRecordRow] {
        nativeStore.withDatabase { db in
            guard let db else { return [] }
            var whereClauses = [String]()
            enum Arg { case text(String), int(Int) }
            var args = [Arg]()
            if let group {
                whereClauses.append("task_group = ?")
                args.append(.text(group))
            }
            if let statusOrdinal {
                whereClauses.append("status_ordinal = ?")
                args.append(.int(statusOrdinal))
            }
            let whereSql = whereClauses.isEmpty ? "" : " WHERE \(whereClauses.joined(separator: " AND "))"
            let sql = "SELECT \(Self.taskRecordColumns) FROM task_records\(whereSql) ORDER BY creation_time DESC, task_id ASC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                nativeStore.logError(db, context: "prepare queryTaskRecords")
                return []
            }
            defer { sqlite3_finalize(stmt) }
            for (idx, arg) in args.enumerated() {
                switch arg {
                case .text(let s):
                    bindText(stmt, index: Int32(idx + 1), value: s)
                case .int(let n):
                    sqlite3_bind_int(stmt, Int32(idx + 1), Int32(n))
                }
            }
            var result = [StoredTaskRecordRow]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let row = readTaskRecordRow(stmt) {
                    result.append(row)
                }
            }
            return result
        }
    }

    @discardableResult
    func deleteTaskRecord(taskId: String) -> Bool {
        nativeStore.withDatabase { db in
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM task_records WHERE task_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: taskId)
            _ = sqlite3_step(stmt)
            return sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    func deleteTaskRecordsByIds(_ taskIds: [String]) -> Int {
        let uniqueIds = Array(Set(taskIds))
        guard !uniqueIds.isEmpty else { return 0 }
        return runTransactionOrLog(context: "deleteTaskRecordsByIds", defaultValue: 0) {
            var totalDeleted = 0
            nativeStore.withDatabase { db in
                guard let db else { return }
                var idx = 0
                while idx < uniqueIds.count {
                    let end = min(idx + TaskStoreConstants.sqliteInChunkSize, uniqueIds.count)
                    let chunk = Array(uniqueIds[idx..<end])
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    var stmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "DELETE FROM task_records WHERE task_id IN (\(placeholders));", -1, &stmt, nil) == SQLITE_OK {
                        for (i, id) in chunk.enumerated() {
                            bindText(stmt, index: Int32(i + 1), value: id)
                        }
                        _ = sqlite3_step(stmt)
                        totalDeleted += Int(sqlite3_changes(db))
                        sqlite3_finalize(stmt)
                    }
                    idx = end
                }
            }
            return totalDeleted
        }
    }

    @discardableResult
    func deleteAllTaskRecords(group: String? = nil) -> Int {
        nativeStore.withDatabase { db in
            guard let db else { return 0 }
            let sql = group == nil
                ? "DELETE FROM task_records;"
                : "DELETE FROM task_records WHERE task_group = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return 0
            }
            defer { sqlite3_finalize(stmt) }
            if let group {
                bindText(stmt, index: 1, value: group)
            }
            _ = sqlite3_step(stmt)
            return Int(sqlite3_changes(db))
        }
    }

    @discardableResult
    func pruneTaskRecords(maxAgeBeforeMs: Int64? = nil, maxCount: Int? = nil) -> Int {
        if maxAgeBeforeMs == nil && maxCount == nil {
            return 0
        }
        return runTransactionOrLog(context: "pruneTaskRecords", defaultValue: 0) {
            var deleted = 0
            nativeStore.withDatabase { db in
                guard let db else { return }
                if let maxAgeBeforeMs {
                    var stmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "DELETE FROM task_records WHERE creation_time < ?;", -1, &stmt, nil) == SQLITE_OK {
                        sqlite3_bind_int64(stmt, 1, maxAgeBeforeMs)
                        _ = sqlite3_step(stmt)
                        deleted += Int(sqlite3_changes(db))
                        sqlite3_finalize(stmt)
                    }
                }
                if let maxCount {
                    if maxCount <= 0 {
                        var stmt: OpaquePointer?
                        if sqlite3_prepare_v2(db, "DELETE FROM task_records;", -1, &stmt, nil) == SQLITE_OK {
                            _ = sqlite3_step(stmt)
                            deleted += Int(sqlite3_changes(db))
                            sqlite3_finalize(stmt)
                        }
                    } else {
                        var stmt: OpaquePointer?
                        let sql = """
                            DELETE FROM task_records \
                            WHERE task_id NOT IN (SELECT task_id FROM task_records ORDER BY creation_time DESC, task_id ASC LIMIT ?);
                            """
                        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                            sqlite3_bind_int(stmt, 1, Int32(maxCount))
                            _ = sqlite3_step(stmt)
                            deleted += Int(sqlite3_changes(db))
                            sqlite3_finalize(stmt)
                        }
                    }
                }
            }
            return deleted
        }
    }

    private func readTaskRecordRow(_ stmt: OpaquePointer?) -> StoredTaskRecordRow? {
        guard let taskId = columnText(stmt, 0),
              let group = columnText(stmt, 1),
              let recordJson = columnText(stmt, 6) else {
            return nil
        }
        return StoredTaskRecordRow(
            taskId: taskId,
            group: group,
            statusOrdinal: Int(sqlite3_column_int(stmt, 2)),
            progress: sqlite3_column_double(stmt, 3),
            expectedFileSize: sqlite3_column_int64(stmt, 4),
            creationTime: sqlite3_column_int64(stmt, 5),
            recordJson: recordJson,
            updatedAtMs: sqlite3_column_int64(stmt, 7)
        )
    }

    // MARK: - SQLite bind/column helpers

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, taskStoreSqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, taskStoreSqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cStr)
    }
}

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
