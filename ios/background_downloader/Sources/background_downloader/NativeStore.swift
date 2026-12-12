//
//  NativeStore.swift
//  background_downloader
//

import Foundation
import SQLite3
import os.log

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum NativeStoreNamespace: String {
    case meta = "_meta"
    case statusUpdates = "status_updates"
    case progressUpdates = "progress_updates"
    case resumeData = "resume_data"
    case pausedTasks = "paused_tasks"
    case tempUploadFiles = "temp_upload_files"
    case logicalTasks = "logical_tasks"
    case retryTasks = "retry_tasks"
    case retryState = "retry_state"
    case scheduledTasks = "scheduled_tasks"
    case dependentTasks = "dependent_tasks"
    case recentCompletions = "recent_completions"
}

struct HoldingQueueItemMeta {
    let taskId: String
    let priority: Int
    let createdAtMs: Int64
    let group: String
    let host: String
}

struct EnqueueItem: Comparable {
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
    let created: Date

    init(
        task: Task,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        created: Date = Date()
    ) {
        self.task = task
        self.notificationConfigJsonString = notificationConfigJsonString
        self.resumeDataAsBase64String = resumeDataAsBase64String
        self.created = created
    }

    static func < (lhs: EnqueueItem, rhs: EnqueueItem) -> Bool {
        if lhs.task.priority != rhs.task.priority {
            return lhs.task.priority < rhs.task.priority
        }
        if lhs.created != rhs.created {
            return lhs.created < rhs.created
        }
        return lhs.task.taskId < rhs.task.taskId
    }

    static func == (lhs: EnqueueItem, rhs: EnqueueItem) -> Bool {
        return lhs.task.taskId == rhs.task.taskId
    }
}

private struct StoredEnqueuePayload: Codable {
    let createdAtMs: Int64
    let task: Task
    let notificationConfigJsonString: String?
    let resumeDataAsBase64String: String
}

/// Unified SQLite WAL store for key-value per-task persistence and [HoldingQueue] items.
/// Uses its own serial queue and never acquires `BDPlugin.propertyLock`.
final class NativeStore {
    static let shared = NativeStore()

    private static let storeSubdir = "background_downloader"
    private static let dbFilename = "background_downloader.sqlite"
    private static let deleteChunkSize = 500
    private static let migrationFlagKey = "migrated_legacy_prefs_v1"

    private let queueSpecificKey = DispatchSpecificKey<Void>()

    private let queue = DispatchQueue(label: "com.bbflight.background_downloader.nativeStore")
    private var db: OpaquePointer?
    private var transactionDepth = 0

    init() {
        queue.setSpecific(key: queueSpecificKey, value: ())
        onQueue {
            openDefaultDatabaseLocked()
            migrateLegacyUserDefaultsLocked()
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
        exec("""
            CREATE TABLE IF NOT EXISTS kv_store (
                namespace TEXT NOT NULL,
                item_key TEXT NOT NULL,
                payload TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL,
                PRIMARY KEY (namespace, item_key)
            );
            """)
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

    private func migrateLegacyUserDefaultsLocked() {
        guard let db else { return }
        if getKvLocked(db: db, namespace: NativeStoreNamespace.meta.rawValue, key: Self.migrationFlagKey) == "1" {
            return
        }
        let defaults = UserDefaults.standard
        let legacyMaps: [(String, NativeStoreNamespace)] = [
            (BDPlugin.keyStatusUpdateMap, .statusUpdates),
            (BDPlugin.keyProgressUpdateMap, .progressUpdates),
            (BDPlugin.keyResumeDataMap, .resumeData),
            (BDPlugin.keyTempUploadFilesMap, .tempUploadFiles),
        ]
        let migrated = (try? inTransaction { db in
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            for (defaultsKey, namespace) in legacyMaps {
                if let dict = defaults.dictionary(forKey: defaultsKey) {
                    for (itemKey, rawVal) in dict {
                        if let payload = rawVal as? String {
                            upsertKvLocked(
                                db: db,
                                namespace: namespace.rawValue,
                                key: itemKey,
                                payload: payload,
                                updatedAtMs: nowMs,
                                ignoreExisting: true
                            )
                        }
                    }
                }
            }
            upsertKvLocked(
                db: db,
                namespace: NativeStoreNamespace.meta.rawValue,
                key: Self.migrationFlagKey,
                payload: "1",
                updatedAtMs: nowMs,
                ignoreExisting: false
            )
            return true
        }) ?? false
        if migrated {
            for (defaultsKey, _) in legacyMaps {
                defaults.removeObject(forKey: defaultsKey)
            }
        }
    }

    // MARK: - KeyValueStore

    func put(namespace: NativeStoreNamespace, key: String, payload: String) {
        onQueue {
            guard let db else { return }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            upsertKvLocked(
                db: db,
                namespace: namespace.rawValue,
                key: key,
                payload: payload,
                updatedAtMs: nowMs,
                ignoreExisting: false
            )
        }
    }

    func get(namespace: NativeStoreNamespace, key: String) -> String? {
        onQueue {
            guard let db else { return nil }
            return getKvLocked(db: db, namespace: namespace.rawValue, key: key)
        }
    }

    func getAll(namespace: NativeStoreNamespace) -> [String: String] {
        onQueue {
            guard let db else { return [:] }
            return getAllKvLocked(db: db, namespace: namespace.rawValue)
        }
    }

    func keys(namespace: NativeStoreNamespace) -> Set<String> {
        onQueue {
            guard let db else { return [] }
            var result = Set<String>()
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT item_key FROM kv_store WHERE namespace = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: namespace.rawValue)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let keyC = sqlite3_column_text(stmt, 0) {
                        result.insert(String(cString: keyC))
                    }
                }
                sqlite3_finalize(stmt)
            }
            return result
        }
    }

    func pop(namespace: NativeStoreNamespace, key: String) -> String? {
        (try? inTransaction { db in
            let existing = getKvLocked(db: db, namespace: namespace.rawValue, key: key)
            if existing != nil {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM kv_store WHERE namespace = ? AND item_key = ?;", -1, &stmt, nil) == SQLITE_OK {
                    bindText(stmt, index: 1, value: namespace.rawValue)
                    bindText(stmt, index: 2, value: key)
                    if sqlite3_step(stmt) != SQLITE_DONE {
                        logError(db, context: "step kv pop delete")
                    }
                    sqlite3_finalize(stmt)
                }
            }
            return existing
        }) ?? nil
    }

    @discardableResult
    func delete(namespace: NativeStoreNamespace, key: String) -> String? {
        onQueue {
            guard let db else { return nil }
            let existing = getKvLocked(db: db, namespace: namespace.rawValue, key: key)
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM kv_store WHERE namespace = ? AND item_key = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: namespace.rawValue)
                bindText(stmt, index: 2, value: key)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    logError(db, context: "step kv delete")
                }
                sqlite3_finalize(stmt)
            }
            return existing
        }
    }

    func clear(namespace: NativeStoreNamespace) {
        onQueue {
            guard let db else { return }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM kv_store WHERE namespace = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, index: 1, value: namespace.rawValue)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    logError(db, context: "step kv clear")
                }
                sqlite3_finalize(stmt)
            }
        }
    }

    func popAll(namespace: NativeStoreNamespace) -> [String: String] {
        (try? inTransaction { db in
            let map = getAllKvLocked(db: db, namespace: namespace.rawValue)
            if !map.isEmpty {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM kv_store WHERE namespace = ?;", -1, &stmt, nil) == SQLITE_OK {
                    bindText(stmt, index: 1, value: namespace.rawValue)
                    if sqlite3_step(stmt) != SQLITE_DONE {
                        logError(db, context: "step kv popAll delete")
                    }
                    sqlite3_finalize(stmt)
                }
            }
            return map
        }) ?? [:]
    }

    private func upsertKvLocked(
        db: OpaquePointer,
        namespace: String,
        key: String,
        payload: String,
        updatedAtMs: Int64,
        ignoreExisting: Bool
    ) {
        let verb = ignoreExisting ? "INSERT OR IGNORE" : "INSERT OR REPLACE"
        let sql = "\(verb) INTO kv_store (namespace, item_key, payload, updated_at_ms) VALUES (?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logError(db, context: "prepare kv upsert")
            return
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: namespace)
        bindText(stmt, index: 2, value: key)
        bindText(stmt, index: 3, value: payload)
        sqlite3_bind_int64(stmt, 4, updatedAtMs)
        if sqlite3_step(stmt) != SQLITE_DONE {
            logError(db, context: "step kv upsert")
        }
    }

    private func getKvLocked(db: OpaquePointer, namespace: String, key: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT payload FROM kv_store WHERE namespace = ? AND item_key = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            logError(db, context: "prepare kv get")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: namespace)
        bindText(stmt, index: 2, value: key)
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func getAllKvLocked(db: OpaquePointer, namespace: String) -> [String: String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT item_key, payload FROM kv_store WHERE namespace = ?;", -1, &stmt, nil) == SQLITE_OK else {
            logError(db, context: "prepare kv getAll")
            return [:]
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: namespace)
        var map = [String: String]()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let keyCStr = sqlite3_column_text(stmt, 0),
               let payloadCStr = sqlite3_column_text(stmt, 1) {
                map[String(cString: keyCStr)] = String(cString: payloadCStr)
            }
        }
        return map
    }

    // MARK: - HoldingQueueStore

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
            os_log("NativeStore: Failed to encode item %@", log: log, type: .error, item.task.taskId)
            return false
        }
        return onQueue {
            guard let db else { return false }
            let existed = containsHqLocked(db: db, taskId: item.task.taskId)
            let sql = """
                INSERT OR REPLACE INTO holding_queue
                (task_id, priority, created_at_ms, group_name, host, payload)
                VALUES (?, ?, ?, ?, ?, ?);
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare hq put")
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
                logError(db, context: "step hq put")
            }
            return existed
        }
    }

    func contains(_ taskId: String) -> Bool {
        onQueue {
            guard let db else { return false }
            return containsHqLocked(db: db, taskId: taskId)
        }
    }

    func count() -> Int {
        onQueue {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM holding_queue;", -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare hq count")
                return 0
            }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }
    }

    func get(_ taskId: String) -> EnqueueItem? {
        onQueue {
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT payload FROM holding_queue WHERE task_id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare hq get")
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
        onQueue {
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
                logError(db, context: "prepare hq allOrdered")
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
        onQueue {
            guard let db else { return [] }
            let sql = """
                SELECT task_id, priority, created_at_ms, group_name, host FROM holding_queue
                ORDER BY priority ASC, created_at_ms ASC, task_id ASC;
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                logError(db, context: "prepare hq peekMetaOrdered")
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
        onQueue {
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
                    logError(db, context: "step hq delete")
                }
                sqlite3_finalize(stmt)
            }
            return removed
        }
    }

    func deleteAll(_ taskIds: [String]) -> [EnqueueItem] {
        guard !taskIds.isEmpty else { return [] }
        return (try? inTransaction { db in
            var removed = [EnqueueItem]()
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
                        logError(db, context: "step hq deleteAll")
                    }
                    sqlite3_finalize(delStmt)
                }
                index = end
            }
            return removed
        }) ?? []
    }

    func deleteByGroup(_ group: String) -> [EnqueueItem] {
        (try? inTransaction { db in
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
                    logError(db, context: "step hq deleteByGroup")
                }
                sqlite3_finalize(delStmt)
            }
            return removed
        }) ?? []
    }

    // MARK: - Helpers

    private func containsHqLocked(db: OpaquePointer, taskId: String) -> Bool {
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

extension NativeStore {
    func putResumeData(_ resumeData: ResumeData) {
        do {
            let encoded = try JSONEncoder().encode(resumeData)
            guard let payload = String(data: encoded, encoding: .utf8) else {
                return
            }
            put(namespace: .resumeData, key: resumeData.task.taskId, payload: payload)
        } catch {
            os_log(
                "Failed to encode resume data for taskId %@: %@",
                log: log,
                type: .error,
                resumeData.task.taskId,
                error.localizedDescription
            )
        }
    }

    private func decodeResumeData(_ raw: String, context: String, taskId: String) -> ResumeData? {
        guard let data = raw.data(using: .utf8) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(ResumeData.self, from: data)
        } catch {
            os_log(
                "Skipping undecodable %@ for taskId %@: %@",
                log: log,
                type: .error,
                context,
                taskId,
                error.localizedDescription
            )
            return nil
        }
    }

    func getResumeData(taskId: String) -> ResumeData? {
        guard let raw = get(namespace: .resumeData, key: taskId) else {
            return nil
        }
        return decodeResumeData(raw, context: "resume data", taskId: taskId)
    }

    func hasResumeData(taskId: String) -> Bool {
        getResumeData(taskId: taskId) != nil
    }

    func popResumeData(taskId: String) -> ResumeData? {
        guard let raw = pop(namespace: .resumeData, key: taskId) else {
            return nil
        }
        return decodeResumeData(raw, context: "resume data", taskId: taskId)
    }

    func deleteResumeData(taskId: String) {
        _ = delete(namespace: .resumeData, key: taskId)
    }

    @discardableResult
    func deleteResumeDataForGroup(_ group: String) -> [ResumeData] {
        var deleted: [ResumeData] = []
        for (taskId, raw) in getAll(namespace: .resumeData) {
            if let resumeData = decodeResumeData(raw, context: "resume data", taskId: taskId),
               resumeData.task.group == group {
                _ = delete(namespace: .resumeData, key: taskId)
                deleted.append(resumeData)
            }
        }
        return deleted
    }

    func clearResumeData() {
        clear(namespace: .resumeData)
    }

    func putPausedTask(_ task: Task) {
        do {
            let encoded = try JSONEncoder().encode(task)
            guard let payload = String(data: encoded, encoding: .utf8) else {
                return
            }
            put(namespace: .pausedTasks, key: task.taskId, payload: payload)
        } catch {
            os_log(
                "Failed to encode paused task for taskId %@: %@",
                log: log,
                type: .error,
                task.taskId,
                error.localizedDescription
            )
        }
    }

    private func decodePausedTask(_ raw: String, taskId: String) -> Task? {
        guard let data = raw.data(using: .utf8) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(Task.self, from: data)
        } catch {
            os_log(
                "Skipping undecodable paused task for taskId %@: %@",
                log: log,
                type: .error,
                taskId,
                error.localizedDescription
            )
            return nil
        }
    }

    func getPausedTask(taskId: String) -> Task? {
        guard let raw = get(namespace: .pausedTasks, key: taskId) else {
            return nil
        }
        return decodePausedTask(raw, taskId: taskId)
    }

    func getAllPausedTasks(group: String? = nil) -> [Task] {
        var result: [Task] = []
        for (taskId, raw) in getAll(namespace: .pausedTasks) {
            if let task = decodePausedTask(raw, taskId: taskId),
               group == nil || task.group == group {
                result.append(task)
            }
        }
        return result
    }

    @discardableResult
    func deletePausedTask(taskId: String) -> Bool {
        delete(namespace: .pausedTasks, key: taskId) != nil
    }

    @discardableResult
    func deletePausedTasksForGroup(_ group: String) -> [Task] {
        var deleted: [Task] = []
        for (taskId, raw) in getAll(namespace: .pausedTasks) {
            if let task = decodePausedTask(raw, taskId: taskId),
               task.group == group {
                _ = delete(namespace: .pausedTasks, key: taskId)
                deleted.append(task)
            }
        }
        return deleted
    }
}
