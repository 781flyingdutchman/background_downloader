//
//  HoldingQueueStore.swift
//  background_downloader
//

import Foundation
import SQLite3
import os.log

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct HoldingQueueItemMeta {
    let taskId: String
    let priority: Int
    let createdAtMs: Int64
    let group: String
    let host: String
}

private struct StoredEnqueuePayload: Codable {
    let createdAtMs: Int64
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
}

/// SQLite-backed persistent store for items waiting in [HoldingQueue].
final class HoldingQueueStore {
    private static let dbFilename = "background_downloader_holding_queue.sqlite"
    private static let deleteChunkSize = 500

    private let queue = DispatchQueue(label: "com.bbflight.background_downloader.holdingQueueStore")
    private var db: OpaquePointer?

    init() {
        queue.sync {
            openDatabase()
        }
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    private func openDatabase() {
        guard let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            os_log("HoldingQueueStore: Application Support directory unavailable", log: log, type: .error)
            return
        }
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        } catch {
            os_log("HoldingQueueStore: Failed to create Application Support directory: %@", log: log, type: .error, error.localizedDescription)
            return
        }
        var dbUrl = appSupportDir.appendingPathComponent(Self.dbFilename)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbUrl.path, &handle, flags, nil) != SQLITE_OK {
            let errMsg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            os_log("HoldingQueueStore: sqlite3_open_v2 failed: %@", log: log, type: .error, errMsg)
            if let handle {
                sqlite3_close_v2(handle)
            }
            return
        }
        db = handle
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dbUrl.setResourceValues(resourceValues)

        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        exec("PRAGMA busy_timeout=5000;")
        exec("""
            CREATE TABLE IF NOT EXISTS holding_queue (
                task_id TEXT PRIMARY KEY NOT NULL,
                priority INTEGER NOT NULL,
                created_at_ms INTEGER NOT NULL,
                group_name TEXT NOT NULL,
                host TEXT NOT NULL,
                payload TEXT NOT NULL
            );
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_hq_order ON holding_queue (priority ASC, created_at_ms ASC, task_id ASC);")
        exec("CREATE INDEX IF NOT EXISTS idx_hq_group ON holding_queue (group_name);")
    }

    /// Inserts or replaces [item], returning `true` if `task_id` already existed.
    @discardableResult
    func put(_ item: EnqueueItem) -> Bool {
        let createdAtMs = Int64(item.created.timeIntervalSince1970 * 1000.0)
        let payloadObj = StoredEnqueuePayload(
            createdAtMs: createdAtMs,
            task: item.task,
            notificationConfigJsonString: item.notificationConfigJsonString,
            resumeDataAsBase64String: item.resumeDataAsBase64String
        )
        guard let payloadData = try? JSONEncoder().encode(payloadObj),
              let payloadString = String(data: payloadData, encoding: .utf8) else {
            os_log("HoldingQueueStore: Failed to encode item %@", log: log, type: .error, item.task.taskId)
            return false
        }
        return queue.sync {
            guard let db else { return false }
            let existed = containsLocked(db: db, taskId: item.task.taskId)
            let sql = """
                INSERT OR REPLACE INTO holding_queue
                (task_id, priority, created_at_ms, group_name, host, payload)
                VALUES (?, ?, ?, ?, ?, ?);
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare put")
                return existed
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: item.task.taskId)
            sqlite3_bind_int(stmt, 2, Int32(item.task.priority))
            sqlite3_bind_int64(stmt, 3, createdAtMs)
            bindText(stmt, index: 4, value: item.task.group)
            bindText(stmt, index: 5, value: getHost(item.task))
            bindText(stmt, index: 6, value: payloadString)
            if sqlite3_step(stmt) != SQLITE_DONE {
                logError(db, context: "step put")
            }
            return existed
        }
    }

    func contains(_ taskId: String) -> Bool {
        queue.sync {
            guard let db else { return false }
            return containsLocked(db: db, taskId: taskId)
        }
    }

    func count() -> Int {
        queue.sync {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM holding_queue;", -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare count")
                return 0
            }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }
    }

    func get(_ taskId: String) -> EnqueueItem? {
        queue.sync {
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT payload FROM holding_queue WHERE task_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare get")
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: taskId)
            guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
                return nil
            }
            return decodePayload(String(cString: cStr))
        }
    }

    func allOrdered(group: String? = nil) -> [EnqueueItem] {
        queue.sync {
            guard let db else { return [] }
            let sql: String
            if group != nil {
                sql = """
                    SELECT payload FROM holding_queue
                    WHERE group_name = ?
                    ORDER BY priority ASC, created_at_ms ASC, task_id ASC;
                    """
            } else {
                sql = """
                    SELECT payload FROM holding_queue
                    ORDER BY priority ASC, created_at_ms ASC, task_id ASC;
                    """
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare allOrdered")
                return []
            }
            defer { sqlite3_finalize(stmt) }
            if let group {
                bindText(stmt, index: 1, value: group)
            }
            var items = [EnqueueItem]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0),
                   let item = decodePayload(String(cString: cStr)) {
                    items.append(item)
                }
            }
            return items
        }
    }

    func peekMetaOrdered() -> [HoldingQueueItemMeta] {
        queue.sync {
            guard let db else { return [] }
            let sql = """
                SELECT task_id, priority, created_at_ms, group_name, host FROM holding_queue
                ORDER BY priority ASC, created_at_ms ASC, task_id ASC;
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare peekMetaOrdered")
                return []
            }
            defer { sqlite3_finalize(stmt) }
            var items = [HoldingQueueItemMeta]()
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = sqlite3_column_text(stmt, 0),
                      let groupStr = sqlite3_column_text(stmt, 3),
                      let hostStr = sqlite3_column_text(stmt, 4) else {
                    continue
                }
                items.append(
                    HoldingQueueItemMeta(
                        taskId: String(cString: idStr),
                        priority: Int(sqlite3_column_int(stmt, 1)),
                        createdAtMs: sqlite3_column_int64(stmt, 2),
                        group: String(cString: groupStr),
                        host: String(cString: hostStr)
                    )
                )
            }
            return items
        }
    }

    @discardableResult
    func delete(_ taskId: String) -> EnqueueItem? {
        queue.sync {
            guard let db else { return nil }
            var stmt: OpaquePointer?
            var removed: EnqueueItem? = nil
            if sqlite3_prepare_v2(db, "SELECT payload FROM holding_queue WHERE task_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: taskId)
                if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
                    removed = decodePayload(String(cString: cStr))
                }
                sqlite3_finalize(stmt)
                stmt = nil
            }
            if sqlite3_prepare_v2(db, "DELETE FROM holding_queue WHERE task_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: taskId)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    logError(db, context: "step delete")
                }
                sqlite3_finalize(stmt)
            }
            return removed
        }
    }

    func deleteAll(_ taskIds: [String]) -> [EnqueueItem] {
        guard !taskIds.isEmpty else { return [] }
        return queue.sync {
            guard let db else { return [] }
            var removed = [EnqueueItem]()
            execLocked(db, "BEGIN IMMEDIATE;")
            defer { execLocked(db, "COMMIT;") }
            var index = 0
            while index < taskIds.count {
                let end = min(index + Self.deleteChunkSize, taskIds.count)
                let chunk = Array(taskIds[index..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                var selectStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT payload FROM holding_queue WHERE task_id IN (\(placeholders));", -1, &selectStmt, nil) == SQLITE_OK {
                    for (i, id) in chunk.enumerated() {
                        bindText(selectStmt, index: Int32(i + 1), value: id)
                    }
                    while sqlite3_step(selectStmt) == SQLITE_ROW {
                        if let cStr = sqlite3_column_text(selectStmt, 0),
                           let item = decodePayload(String(cString: cStr)) {
                            removed.append(item)
                        }
                    }
                    sqlite3_finalize(selectStmt)
                }
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM holding_queue WHERE task_id IN (\(placeholders));", -1, &delStmt, nil) == SQLITE_OK {
                    for (i, id) in chunk.enumerated() {
                        bindText(delStmt, index: Int32(i + 1), value: id)
                    }
                    if sqlite3_step(delStmt) != SQLITE_DONE {
                        logError(db, context: "step deleteAll")
                    }
                    sqlite3_finalize(delStmt)
                }
                index = end
            }
            return removed
        }
    }

    func deleteByGroup(_ group: String) -> [EnqueueItem] {
        queue.sync {
            guard let db else { return [] }
            execLocked(db, "BEGIN IMMEDIATE;")
            defer { execLocked(db, "COMMIT;") }
            var removed = [EnqueueItem]()
            var selectStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT payload FROM holding_queue WHERE group_name = ? ORDER BY priority ASC, created_at_ms ASC, task_id ASC;", -1, &selectStmt, nil) == SQLITE_OK {
                bindText(selectStmt, index: 1, value: group)
                while sqlite3_step(selectStmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(selectStmt, 0),
                       let item = decodePayload(String(cString: cStr)) {
                        removed.append(item)
                    }
                }
                sqlite3_finalize(selectStmt)
            }
            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM holding_queue WHERE group_name = ?;", -1, &delStmt, nil) == SQLITE_OK {
                bindText(delStmt, index: 1, value: group)
                if sqlite3_step(delStmt) != SQLITE_DONE {
                    logError(db, context: "step deleteByGroup")
                }
                sqlite3_finalize(delStmt)
            }
            return removed
        }
    }

    // MARK: - Helpers

    private func containsLocked(db: OpaquePointer, taskId: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM holding_queue WHERE task_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: taskId)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func decodePayload(_ json: String) -> EnqueueItem? {
        guard let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(StoredEnqueuePayload.self, from: data) else {
            return nil
        }
        return EnqueueItem(
            task: payload.task,
            notificationConfigJsonString: payload.notificationConfigJsonString,
            resumeDataAsBase64String: payload.resumeDataAsBase64String,
            created: Date(timeIntervalSince1970: Double(payload.createdAtMs) / 1000.0)
        )
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        execLocked(db, sql)
    }

    private func execLocked(_ db: OpaquePointer, _ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            logError(db, context: sql)
        }
    }

    private func logError(_ db: OpaquePointer, context: String) {
        let msg = String(cString: sqlite3_errmsg(db))
        os_log("HoldingQueueStore error (%@): %@", log: log, type: .error, context, msg)
    }
}
