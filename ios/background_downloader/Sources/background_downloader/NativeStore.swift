//
//  NativeStore.swift
//  background_downloader
//

import Foundation
import SQLite3
import os.log

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Unified SQLite WAL store backing [TaskStore].
/// Uses its own serial queue and never acquires `BDPlugin.propertyLock`.
final class NativeStore {
    static let shared = NativeStore()

    private static let storeSubdir = "background_downloader"
    private static let dbFilename = "background_downloader.sqlite"
    private static let upgradeFailureDescription = "Task failed due to storage upgrade"

    private let queueSpecificKey = DispatchSpecificKey<Void>()

    private let queue = DispatchQueue(label: "com.bbflight.background_downloader.nativeStore")
    private var db: OpaquePointer?
    private var transactionDepth = 0

    init() {
        queue.setSpecific(key: queueSpecificKey, value: ())
        onQueue {
            openDefaultDatabaseLocked()
        }
    }

    init(databasePath: String) {
        queue.setSpecific(key: queueSpecificKey, value: ())
        onQueue {
            openDatabaseLocked(at: URL(fileURLWithPath: databasePath), excludeFromBackup: false)
        }
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueSpecificKey) != nil {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    func withDatabase<T>(_ body: (OpaquePointer?) throws -> T) rethrows -> T {
        try onQueue {
            try body(db)
        }
    }

    @discardableResult
    func inTransaction<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try onQueue {
            guard let db else {
                throw NSError(
                    domain: "BackgroundDownloader.NativeStore",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "SQLite database unavailable"]
                )
            }
            let depth = transactionDepth
            if depth == 0 {
                guard execLocked(db, "BEGIN IMMEDIATE;") else {
                    throw NSError(
                        domain: "BackgroundDownloader.NativeStore",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "BEGIN IMMEDIATE failed"]
                    )
                }
            } else {
                guard execLocked(db, "SAVEPOINT sp_\(depth);") else {
                    throw NSError(
                        domain: "BackgroundDownloader.NativeStore",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "SAVEPOINT sp_\(depth) failed"]
                    )
                }
            }
            transactionDepth = depth + 1
            defer { transactionDepth = depth }
            do {
                let result = try body(db)
                if depth == 0 {
                    if !execLocked(db, "COMMIT;") {
                        _ = execLocked(db, "ROLLBACK;")
                        throw NSError(
                            domain: "BackgroundDownloader.NativeStore",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "COMMIT failed"]
                        )
                    }
                } else {
                    if !execLocked(db, "RELEASE SAVEPOINT sp_\(depth);") {
                        _ = execLocked(db, "ROLLBACK TO SAVEPOINT sp_\(depth);")
                        _ = execLocked(db, "RELEASE SAVEPOINT sp_\(depth);")
                        throw NSError(
                            domain: "BackgroundDownloader.NativeStore",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "RELEASE SAVEPOINT failed"]
                        )
                    }
                }
                return result
            } catch {
                if depth == 0 {
                    _ = execLocked(db, "ROLLBACK;")
                } else {
                    _ = execLocked(db, "ROLLBACK TO SAVEPOINT sp_\(depth);")
                    _ = execLocked(db, "RELEASE SAVEPOINT sp_\(depth);")
                }
                throw error
            }
        }
    }

    private func openDefaultDatabaseLocked() {
        guard let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            os_log("NativeStore: Application Support directory unavailable", log: log, type: .error)
            return
        }
        var storeDirUrl = appSupportDir.appendingPathComponent(Self.storeSubdir, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: storeDirUrl, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            try? storeDirUrl.setResourceValues(dirValues)
        } catch {
            os_log("NativeStore: Failed to create store directory: %@", log: log, type: .error, error.localizedDescription)
            return
        }
        let dbUrl = storeDirUrl.appendingPathComponent(Self.dbFilename)
        openDatabaseLocked(at: dbUrl, excludeFromBackup: true)
    }

    private func openDatabaseLocked(at dbUrl: URL, excludeFromBackup: Bool) {
        let parentDir = dbUrl.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbUrl.path, &handle, flags, nil) != SQLITE_OK {
            let errMsg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            os_log("NativeStore: sqlite3_open_v2 failed: %@", log: log, type: .error, errMsg)
            if let handle {
                sqlite3_close_v2(handle)
            }
            return
        }
        db = handle
        if excludeFromBackup {
            var mutableUrl = dbUrl
            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            try? mutableUrl.setResourceValues(fileValues)
        }

        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        exec("PRAGMA busy_timeout=5000;")
        createV2TablesLocked()
    }

    private func createV2TablesLocked() {
        exec("""
            CREATE TABLE IF NOT EXISTS tasks (
                task_id                  TEXT PRIMARY KEY NOT NULL,
                task_group               TEXT NOT NULL,
                host                     TEXT NOT NULL,
                task_type                TEXT NOT NULL,
                parent_task_id           TEXT,
                priority                 INTEGER NOT NULL,
                creation_time            INTEGER NOT NULL,
                state                    TEXT NOT NULL,
                generation               INTEGER NOT NULL DEFAULT 1,
                task_json                TEXT NOT NULL,
                notification_config_json TEXT,
                resume_data_json         TEXT,
                can_resume               INTEGER,
                next_run_at_ms           INTEGER,
                retry_high_water_bytes   INTEGER NOT NULL DEFAULT 0,
                retry_total_used         INTEGER NOT NULL DEFAULT 0,
                dep_requires_status      INTEGER,
                dep_matched_any          INTEGER NOT NULL DEFAULT 0,
                composite_state_json     TEXT,
                platform_ref             TEXT,
                temp_file_path           TEXT,
                created_at_ms            INTEGER NOT NULL,
                updated_at_ms            INTEGER NOT NULL
            );
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_tasks_state_order ON tasks (state, priority ASC, creation_time ASC, task_id ASC);")
        exec("CREATE INDEX IF NOT EXISTS idx_tasks_group ON tasks (task_group);")
        exec("CREATE INDEX IF NOT EXISTS idx_tasks_parent ON tasks (parent_task_id);")

        exec("""
            CREATE TABLE IF NOT EXISTS task_dependencies (
                task_id        TEXT NOT NULL,
                depends_on_id  TEXT NOT NULL,
                PRIMARY KEY (task_id, depends_on_id)
            );
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_task_deps_depends_on ON task_dependencies (depends_on_id);")

        exec("""
            CREATE TABLE IF NOT EXISTS recent_completions (
                task_id        TEXT PRIMARY KEY NOT NULL,
                status_ordinal INTEGER NOT NULL,
                finished_at_ms INTEGER NOT NULL
            );
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_recent_completions_time ON recent_completions (finished_at_ms);")

        exec("""
            CREATE TABLE IF NOT EXISTS undelivered_events (
                event_type     TEXT NOT NULL,
                task_id        TEXT NOT NULL,
                payload        TEXT NOT NULL,
                updated_at_ms  INTEGER NOT NULL,
                PRIMARY KEY (event_type, task_id)
            );
            """)

        exec("""
            CREATE TABLE IF NOT EXISTS notification_taps (
                notification_id          INTEGER PRIMARY KEY NOT NULL,
                token                    TEXT NOT NULL,
                task_json                TEXT NOT NULL,
                notification_config_json TEXT,
                notification_type        INTEGER NOT NULL,
                updated_at_ms            INTEGER NOT NULL
            );
            """)

        exec("""
            CREATE TABLE IF NOT EXISTS settings (
                key            TEXT PRIMARY KEY NOT NULL,
                value          TEXT NOT NULL,
                updated_at_ms  INTEGER NOT NULL
            );
            """)

        exec("""
            CREATE TABLE IF NOT EXISTS task_records (
                task_id            TEXT PRIMARY KEY NOT NULL,
                task_group         TEXT NOT NULL,
                status_ordinal     INTEGER NOT NULL,
                progress           REAL NOT NULL,
                expected_file_size INTEGER NOT NULL,
                creation_time      INTEGER NOT NULL,
                record_json        TEXT NOT NULL,
                updated_at_ms      INTEGER NOT NULL
            );
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_task_records_group ON task_records (task_group);")
        exec("CREATE INDEX IF NOT EXISTS idx_task_records_status ON task_records (status_ordinal);")
        exec("CREATE INDEX IF NOT EXISTS idx_task_records_creation ON task_records (creation_time DESC);")
        exec("PRAGMA user_version = 2;")
    }

    // MARK: - Legacy V1 Fail-and-Drop Upgrade

    @discardableResult
    func cleanupLegacyV1StorageIfNeeded(
        taskStore: TaskStore,
        userDefaults: UserDefaults = .standard,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) -> Bool {
        if taskStore.getSetting(key: TaskStoreConstants.settingMigratedV1ToV2) == "1" {
            return false
        }

        let legacyKeys = [
            BDPlugin.keyStatusUpdateMap,
            BDPlugin.keyProgressUpdateMap,
            BDPlugin.keyResumeDataMap,
            BDPlugin.keyTempUploadFilesMap,
        ]

        let migrated: Bool = (try? inTransaction { db in
            if taskStore.getSetting(key: TaskStoreConstants.settingMigratedV1ToV2) == "1" {
                return false
            }

            var legacyTasks = [String: Task]()
            if let resumeMap = userDefaults.dictionary(forKey: BDPlugin.keyResumeDataMap) {
                let decoder = JSONDecoder()
                for (_, rawVal) in resumeMap {
                    guard let rawStr = rawVal as? String,
                          let data = rawStr.data(using: .utf8),
                          let rd = try? decoder.decode(ResumeData.self, from: data),
                          compositeParentId(task: rd.task) == nil,
                          rd.task.group != chunkGroup else {
                        continue
                    }
                    legacyTasks[rd.task.taskId] = rd.task
                }
            }

            if tableExistsLocked(db: db, tableName: "kv_store") {
                collectLegacyKvTasksLocked(db: db, into: &legacyTasks)
                _ = execLocked(db, "DROP TABLE IF EXISTS kv_store;")
            }
            if tableExistsLocked(db: db, tableName: "holding_queue") {
                collectLegacyHoldingQueueTasksLocked(db: db, into: &legacyTasks)
                _ = execLocked(db, "DROP INDEX IF EXISTS idx_hq_order;")
                _ = execLocked(db, "DROP INDEX IF EXISTS idx_hq_group;")
                _ = execLocked(db, "DROP TABLE IF EXISTS holding_queue;")
            }

            let encoder = JSONEncoder()
            for (_, task) in legacyTasks {
                guard compositeParentId(task: task) == nil, task.group != chunkGroup else { continue }
                let update = TaskStatusUpdate(
                    task: task,
                    taskStatus: .failed,
                    exception: TaskException(
                        type: .general,
                        httpResponseCode: -1,
                        description: Self.upgradeFailureDescription
                    ),
                    responseBody: nil,
                    responseStatusCode: nil,
                    responseHeaders: nil,
                    mimeType: nil,
                    charSet: nil
                )
                if let encoded = try? encoder.encode(update),
                   let payload = String(data: encoded, encoding: .utf8) {
                    taskStore.putUndeliveredEvent(
                        eventType: TaskStoreConstants.eventTypeStatus,
                        taskId: task.taskId,
                        payload: payload,
                        updatedAtMs: nowMs
                    )
                }
            }

            taskStore.putSetting(
                key: TaskStoreConstants.settingMigratedV1ToV2,
                value: "1",
                updatedAtMs: nowMs
            )
            return true
        }) ?? false

        if migrated {
            for defaultsKey in legacyKeys where userDefaults.object(forKey: defaultsKey) != nil {
                userDefaults.removeObject(forKey: defaultsKey)
            }
        }
        return migrated
    }

    private func tableExistsLocked(db: OpaquePointer, tableName: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: tableName)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func collectLegacyKvTasksLocked(db: OpaquePointer, into out: inout [String: Task]) {
        let sql = """
            SELECT namespace, item_key, payload FROM kv_store
            WHERE namespace IN ('paused_tasks', 'retry_tasks', 'scheduled_tasks', 'dependent_tasks', 'logical_tasks');
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logError(db, context: "prepare legacy kv scan")
            return
        }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        let finalStatusStrings: Set<String> = ["complete", "failed", "canceled", "notFound"]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let nsCStr = sqlite3_column_text(stmt, 0),
                  let payloadCStr = sqlite3_column_text(stmt, 2) else {
                continue
            }
            let namespace = String(cString: nsCStr)
            let payload = String(cString: payloadCStr)
            guard let data = payload.data(using: .utf8) else { continue }
            let decodedTask: Task?
            if namespace == "paused_tasks" {
                decodedTask = try? decoder.decode(Task.self, from: data)
            } else if let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if namespace == "logical_tasks" {
                    if let statusNum = dict["status"] as? NSNumber,
                       let status = TaskStatus(rawValue: statusNum.intValue),
                       isFinalState(status: status) {
                        continue
                    }
                    if let statusStr = dict["status"] as? String,
                       finalStatusStrings.contains(statusStr) {
                        continue
                    }
                }
                if let logicalJson = dict["logicalTaskJsonString"] as? String,
                   let logicalData = logicalJson.data(using: .utf8) {
                    decodedTask = try? decoder.decode(Task.self, from: logicalData)
                } else if let taskObj = dict["task"],
                          let taskData = try? JSONSerialization.data(withJSONObject: taskObj) {
                    decodedTask = try? decoder.decode(Task.self, from: taskData)
                } else {
                    decodedTask = nil
                }
            } else {
                decodedTask = nil
            }
            if let task = decodedTask, compositeParentId(task: task) == nil, task.group != chunkGroup {
                out[task.taskId] = task
            }
        }
    }

    private func collectLegacyHoldingQueueTasksLocked(db: OpaquePointer, into out: inout [String: Task]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT payload FROM holding_queue;", -1, &stmt, nil) == SQLITE_OK else {
            logError(db, context: "prepare legacy hq scan")
            return
        }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let payloadCStr = sqlite3_column_text(stmt, 0),
                  let data = String(cString: payloadCStr).data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let taskObj = dict["task"],
                  let taskData = try? JSONSerialization.data(withJSONObject: taskObj),
                  let task = try? decoder.decode(Task.self, from: taskData),
                  compositeParentId(task: task) == nil,
                  task.group != chunkGroup else {
                continue
            }
            out[task.taskId] = task
        }
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        _ = execLocked(db, sql)
    }

    @discardableResult
    func execLocked(_ db: OpaquePointer, _ sql: String) -> Bool {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            logError(db, context: sql)
            return false
        }
        return true
    }

    func logError(_ db: OpaquePointer, context: String) {
        let msg = String(cString: sqlite3_errmsg(db))
        os_log("NativeStore error (%@): %@", log: log, type: .error, context, msg)
    }
}
