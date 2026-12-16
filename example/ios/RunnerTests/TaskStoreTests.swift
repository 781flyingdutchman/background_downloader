import Flutter
import SQLite3
import UIKit
import XCTest
@testable import background_downloader

class TaskStoreTests: XCTestCase {

    private var tempDbPath: String!
    private var nativeStore: NativeStore!
    private var taskStore: TaskStore!

    override func setUp() {
        super.setUp()
        tempDbPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("bd_task_store_\(UUID().uuidString).sqlite")
        nativeStore = NativeStore(databasePath: tempDbPath)
        taskStore = TaskStore(nativeStore: nativeStore)
    }

    override func tearDown() {
        taskStore = nil
        nativeStore = nil
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: tempDbPath + suffix)
        }
        super.tearDown()
    }

    private func makeTask(
        id: String,
        group: String = "default",
        priority: Int = 5,
        creationTime: Int64 = 1000,
        parentTaskId: String? = nil,
        taskType: String = "DownloadTask",
        protocolName: String? = nil
    ) -> Task {
        let options: TaskOptions? = parentTaskId.map {
            TaskOptions(subTaskOptions: SubTaskOptions(parentTaskId: $0, progressWeight: 0.5))
        }
        return Task(
            taskId: id,
            url: "https://example.com/\(id)",
            filename: "\(id).bin",
            headers: ["X-Test": "1"],
            baseDirectory: BaseDirectory.applicationDocuments.rawValue,
            group: group,
            updates: Updates.statusChangeAndProgressUpdates.rawValue,
            priority: priority,
            creationTime: creationTime,
            options: options,
            taskType: taskType,
            protocolName: protocolName
        )
    }

    private func makeRow(
        taskId: String,
        group: String = "default",
        state: TaskState = .queued,
        priority: Int = 5,
        creationTime: Int64 = 1000,
        parentTaskId: String? = nil,
        generation: Int64 = 1
    ) -> StoredTaskRow {
        let task = makeTask(
            id: taskId,
            group: group,
            priority: priority,
            creationTime: creationTime,
            parentTaskId: parentTaskId
        )
        return StoredTaskRow(
            taskId: taskId,
            group: group,
            host: "example.com",
            taskType: task.taskType,
            parentTaskId: parentTaskId,
            priority: priority,
            creationTime: creationTime,
            state: state,
            generation: generation,
            taskJson: jsonStringFor(task: task) ?? "{}",
            createdAtMs: creationTime,
            updatedAtMs: creationTime
        )
    }

    func testSqliteSchemaUserVersionAndTaskCrudOrderingFiltering() {
        var userVersion: Int32 = 0
        nativeStore.withDatabase { db in
            XCTAssertNotNil(db)
            var stmt: OpaquePointer?
            if let db, sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    userVersion = sqlite3_column_int(stmt, 0)
                }
                sqlite3_finalize(stmt)
            }
        }
        XCTAssertEqual(userVersion, 2)

        taskStore.upsertTask(makeRow(taskId: "b", group: "g1", state: .queued, priority: 5, creationTime: 200))
        taskStore.upsertTask(makeRow(taskId: "a", group: "g1", state: .queued, priority: 1, creationTime: 300))
        taskStore.upsertTask(makeRow(taskId: "c", group: "g2", state: .running, priority: 0, creationTime: 100))
        taskStore.upsertTask(makeRow(taskId: "child1", group: "g1", state: .running, priority: 0, creationTime: 50, parentTaskId: "a"))

        XCTAssertTrue(taskStore.hasTask(taskId: "a"))
        XCTAssertFalse(taskStore.hasTask(taskId: "missing"))
        XCTAssertEqual(taskStore.countTasks(), 4)
        XCTAssertEqual(taskStore.countTasks(state: .queued), 2)

        XCTAssertEqual(taskStore.queryQueuedMeta().map { $0.taskId }, ["a", "b"])
        XCTAssertEqual(taskStore.queryTasks().map { $0.taskId }, ["c", "a", "b"])
        XCTAssertEqual(taskStore.queryTasks(includeChildren: true).map { $0.taskId }, ["child1", "c", "a", "b"])
        XCTAssertEqual(taskStore.queryTasks(parentTaskId: "a").map { $0.taskId }, ["child1"])
        XCTAssertEqual(taskStore.queryTasks(group: "g1", states: [.queued]).map { $0.taskId }, ["a", "b"])

        let deletedG1 = taskStore.deleteTasksByGroup("g1", includeChildren: false)
        XCTAssertEqual(Set(deletedG1.map { $0.taskId }), Set(["a", "b"]))
        XCTAssertTrue(taskStore.hasTask(taskId: "child1"))

        let deletedIds = taskStore.deleteTasksByIds(["child1", "c", "missing"])
        XCTAssertEqual(deletedIds.count, 2)
        XCTAssertEqual(taskStore.countTasks(), 0)
    }

    func testTransitionTaskAndTransactionRollback() {
        taskStore.upsertTask(makeRow(taskId: "t1", state: .queued, generation: 1))
        XCTAssertNil(taskStore.transitionTask(taskId: "t1", expectedState: .running, expectedGeneration: 1) { row in
            var copy = row
            copy.state = .paused
            return copy
        })
        XCTAssertNil(taskStore.transitionTask(taskId: "t1", expectedState: .queued, expectedGeneration: 2) { row in
            var copy = row
            copy.state = .running
            return copy
        })
        let transitioned = taskStore.transitionTask(taskId: "t1", expectedState: .queued, expectedGeneration: 1) { row in
            var copy = row
            copy.state = .running
            copy.generation += 1
            return copy
        }
        XCTAssertEqual(transitioned?.state, .running)
        XCTAssertEqual(transitioned?.generation, 2)

        taskStore.putSetting(key: "k", value: "before", updatedAtMs: 10)
        enum TestError: Error { case boom }
        XCTAssertThrowsError(try taskStore.inTransaction {
            taskStore.upsertTask(makeRow(taskId: "rolled-back", state: .running))
            taskStore.setDependencies(taskId: "rolled-back", dependsOnIds: ["t1"])
            taskStore.putSetting(key: "k", value: "after", updatedAtMs: 20)
            taskStore.upsertTaskRecord(
                StoredTaskRecordRow(
                    taskId: "rec1",
                    group: "default",
                    statusOrdinal: 2,
                    progress: 1.0,
                    expectedFileSize: 100,
                    creationTime: 100,
                    recordJson: "{}",
                    updatedAtMs: 20
                )
            )
            // Nested savepoint also rolls back cleanly
            try taskStore.inTransaction {
                taskStore.putSetting(key: "nested", value: "yes", updatedAtMs: 30)
            }
            throw TestError.boom
        })
        XCTAssertFalse(taskStore.hasTask(taskId: "rolled-back"))
        XCTAssertTrue(taskStore.getDependencies(taskId: "rolled-back").isEmpty)
        XCTAssertEqual(taskStore.getSetting(key: "k"), "before")
        XCTAssertNil(taskStore.getSetting(key: "nested"))
        XCTAssertNil(taskStore.getTaskRecord(taskId: "rec1"))
    }

    func testDependenciesRecentCompletionsEventsTapsSettingsAndTaskRecords() {
        taskStore.setDependencies(taskId: "b", dependsOnIds: ["a", "", "a"])
        taskStore.setDependencies(taskId: "c", dependsOnIds: ["b"])
        XCTAssertEqual(taskStore.getDependencies(taskId: "b"), ["a"])
        XCTAssertEqual(taskStore.findDependentTaskIds(dependsOnId: "a"), ["b"])
        XCTAssertTrue(taskStore.hasDependencyCycle(taskId: "a", dependsOnIds: ["c"]))
        XCTAssertTrue(taskStore.hasDependencyCycle(taskId: "b", dependsOnIds: ["b"]))
        XCTAssertFalse(taskStore.hasDependencyCycle(taskId: "d", dependsOnIds: ["c"]))
        taskStore.removeDependency(taskId: "b", dependsOnId: "a")
        XCTAssertTrue(taskStore.getDependencies(taskId: "b").isEmpty)
        taskStore.removeAllDependenciesForTask(taskId: "c")
        XCTAssertTrue(taskStore.findDependentTaskIds(dependsOnId: "b").isEmpty)

        // Recent completions
        taskStore.putRecentCompletion(RecentCompletionRow(taskId: "old", statusOrdinal: TaskStatus.complete.rawValue, finishedAtMs: 1000))
        taskStore.putRecentCompletion(RecentCompletionRow(taskId: "fresh", statusOrdinal: TaskStatus.failed.rawValue, finishedAtMs: 5000))
        XCTAssertNil(taskStore.getRecentCompletion(taskId: "old", minFinishedAtMs: 2000))
        XCTAssertNotNil(taskStore.getRecentCompletion(taskId: "fresh", minFinishedAtMs: 2000))
        XCTAssertEqual(taskStore.pruneRecentCompletions(beforeMs: 2000), 1)
        taskStore.clearRecentCompletions()
        XCTAssertNil(taskStore.getRecentCompletion(taskId: "fresh", minFinishedAtMs: 0))

        // Undelivered events
        taskStore.putUndeliveredEvent(eventType: TaskStoreConstants.eventTypeStatus, taskId: "t1", payload: "{\"s\":1}", updatedAtMs: 100)
        taskStore.putUndeliveredEvent(eventType: TaskStoreConstants.eventTypeStatus, taskId: "t2", payload: "{\"s\":2}", updatedAtMs: 200)
        taskStore.putUndeliveredEvent(eventType: TaskStoreConstants.eventTypeProgress, taskId: "t1", payload: "{\"p\":0.5}", updatedAtMs: 150)
        XCTAssertTrue(taskStore.deleteUndeliveredEvent(eventType: TaskStoreConstants.eventTypeStatus, taskId: "t2"))
        XCTAssertEqual(taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus), ["t1": "{\"s\":1}"])
        XCTAssertTrue(taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus).isEmpty)
        XCTAssertEqual(taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeProgress), ["t1": "{\"p\":0.5}"])

        // Notification taps & settings
        taskStore.putNotificationTap(StoredNotificationTapRow(notificationId: 42, token: "tok42", taskJson: "{}", notificationConfigJson: "{\"a\":1}", notificationType: 1, updatedAtMs: 300))
        XCTAssertEqual(taskStore.getNotificationTap(notificationId: 42)?.token, "tok42")
        XCTAssertEqual(taskStore.getAllNotificationTaps().count, 1)
        XCTAssertTrue(taskStore.deleteNotificationTap(notificationId: 42))
        XCTAssertNil(taskStore.getNotificationTap(notificationId: 42))

        taskStore.putSetting(key: "wifi", value: "1", updatedAtMs: 10)
        XCTAssertEqual(taskStore.getSetting(key: "wifi"), "1")
        XCTAssertTrue(taskStore.deleteSetting(key: "wifi"))
        XCTAssertNil(taskStore.getSetting(key: "wifi"))

        // Task records CRUD & prune
        taskStore.upsertTaskRecord(StoredTaskRecordRow(taskId: "r1", group: "g1", statusOrdinal: TaskStatus.complete.rawValue, progress: 1.0, expectedFileSize: 10, creationTime: 1000, recordJson: "{1}", updatedAtMs: 10))
        taskStore.upsertTaskRecord(StoredTaskRecordRow(taskId: "r2", group: "g1", statusOrdinal: TaskStatus.running.rawValue, progress: 0.5, expectedFileSize: 20, creationTime: 2000, recordJson: "{2}", updatedAtMs: 20))
        taskStore.upsertTaskRecord(StoredTaskRecordRow(taskId: "r3", group: "g2", statusOrdinal: TaskStatus.complete.rawValue, progress: 1.0, expectedFileSize: 30, creationTime: 3000, recordJson: "{3}", updatedAtMs: 30))
        XCTAssertEqual(taskStore.queryTaskRecords().map { $0.taskId }, ["r3", "r2", "r1"])
        XCTAssertEqual(taskStore.queryTaskRecords(group: "g1").map { $0.taskId }, ["r2", "r1"])
        XCTAssertEqual(taskStore.queryTaskRecords(statusOrdinal: TaskStatus.complete.rawValue).map { $0.taskId }, ["r3", "r1"])
        XCTAssertEqual(taskStore.pruneTaskRecords(maxAgeBeforeMs: 1500, maxCount: 1), 2)
        XCTAssertEqual(taskStore.queryTaskRecords().map { $0.taskId }, ["r3"])
        XCTAssertEqual(taskStore.deleteTaskRecordsByIds(["r3", "missing"]), 1)
        XCTAssertTrue(taskStore.queryTaskRecords().isEmpty)
    }

    func testCleanupLegacyV1StorageFailsTopLevelTasksDropsTablesAndIsIdempotent() throws {
        // Seed legacy v1 kv_store and holding_queue tables directly in SQLite
        try nativeStore.inTransaction { db in
            _ = nativeStore.execLocked(db, """
                CREATE TABLE IF NOT EXISTS kv_store (
                    namespace TEXT NOT NULL,
                    item_key TEXT NOT NULL,
                    payload TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    PRIMARY KEY (namespace, item_key)
                );
                CREATE TABLE IF NOT EXISTS holding_queue (
                    task_id TEXT PRIMARY KEY NOT NULL,
                    priority INTEGER NOT NULL,
                    created_at_ms INTEGER NOT NULL,
                    group_name TEXT NOT NULL,
                    host TEXT NOT NULL,
                    payload TEXT NOT NULL
                );
                """)
        }

        func insertKv(namespace: String, key: String, payload: String) throws {
            let escapedNs = namespace.replacingOccurrences(of: "'", with: "''")
            let escapedKey = key.replacingOccurrences(of: "'", with: "''")
            let escapedPayload = payload.replacingOccurrences(of: "'", with: "''")
            try nativeStore.inTransaction { db in
                _ = nativeStore.execLocked(
                    db,
                    "INSERT INTO kv_store (namespace, item_key, payload, updated_at_ms) VALUES ('\(escapedNs)', '\(escapedKey)', '\(escapedPayload)', 1000);"
                )
            }
        }

        let pausedTask = makeTask(id: "paused-1", group: "dl").copyWith(allowPause: true)
        try insertKv(namespace: "paused_tasks", key: "paused-1", payload: jsonStringFor(task: pausedTask)!)

        let depTask = makeTask(id: "dep-1", group: "chain")
        let depPayload = String(data: try JSONSerialization.data(withJSONObject: [
            "task": try JSONSerialization.jsonObject(with: jsonStringFor(task: depTask)!.data(using: .utf8)!)
        ]), encoding: .utf8)!
        try insertKv(namespace: "dependent_tasks", key: "dep-1", payload: depPayload)

        let activeLogical = makeTask(id: "log-active", group: "hls", taskType: "LogicalTask", protocolName: "hls")
        let activeLogicalPayload = String(data: try JSONSerialization.data(withJSONObject: [
            "logicalTaskJsonString": jsonStringFor(task: activeLogical)!,
            "status": TaskStatus.running.rawValue
        ]), encoding: .utf8)!
        try insertKv(namespace: "logical_tasks", key: "log-active", payload: activeLogicalPayload)

        let completeLogical = makeTask(id: "log-done", group: "hls", taskType: "LogicalTask", protocolName: "hls")
        let completeLogicalPayload = String(data: try JSONSerialization.data(withJSONObject: [
            "logicalTaskJsonString": jsonStringFor(task: completeLogical)!,
            "status": TaskStatus.complete.rawValue
        ]), encoding: .utf8)!
        try insertKv(namespace: "logical_tasks", key: "log-done", payload: completeLogicalPayload)

        let childChunkTask = makeTask(id: "chunk-1", group: chunkGroup)
        try insertKv(namespace: "paused_tasks", key: "chunk-1", payload: jsonStringFor(task: childChunkTask)!)
        let childSubTask = makeTask(id: "sub-1", group: "hls", parentTaskId: "log-active")
        try insertKv(namespace: "paused_tasks", key: "sub-1", payload: jsonStringFor(task: childSubTask)!)
        try insertKv(namespace: "paused_tasks", key: "corrupt-task", payload: "{not valid json")

        let hqTask = makeTask(id: "hq-1", group: "batch", priority: 2, creationTime: 500)
        let hqPayload = String(data: try JSONSerialization.data(withJSONObject: [
            "task": try JSONSerialization.jsonObject(with: jsonStringFor(task: hqTask)!.data(using: .utf8)!)
        ]), encoding: .utf8)!
        let escapedHq = hqPayload.replacingOccurrences(of: "'", with: "''")
        try nativeStore.inTransaction { db in
            _ = nativeStore.execLocked(
                db,
                "INSERT INTO holding_queue (task_id, priority, created_at_ms, group_name, host, payload) VALUES ('hq-1', 2, 500, 'batch', 'example.com', '\(escapedHq)');"
            )
        }

        let cleaned = nativeStore.cleanupLegacyV1StorageIfNeeded(taskStore: taskStore, nowMs: 10_000)
        XCTAssertTrue(cleaned)
        XCTAssertEqual(taskStore.getSetting(key: TaskStoreConstants.settingMigratedV1ToV2), "1")

        let events = taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus)
        XCTAssertEqual(Set(events.keys), Set(["paused-1", "dep-1", "log-active", "hq-1"]))
        let decoder = JSONDecoder()
        for (taskId, rawUpdate) in events {
            let update = try decoder.decode(TaskStatusUpdate.self, from: rawUpdate.data(using: .utf8)!)
            XCTAssertEqual(update.task.taskId, taskId)
            XCTAssertEqual(update.taskStatus, .failed)
            XCTAssertEqual(update.exception?.description, "Task failed due to storage upgrade")
        }

        // Legacy tables were dropped
        let hasKv = nativeStore.withDatabase { db -> Bool in
            guard let db else { return false }
            var exists = false
            // sqlite_master lookup
            let err = sqlite3_exec(db, "SELECT 1 FROM kv_store LIMIT 1;", nil, nil, nil)
            exists = (err == SQLITE_OK)
            return exists
        }
        let hasHq = nativeStore.withDatabase { db -> Bool in
            guard let db else { return false }
            return sqlite3_exec(db, "SELECT 1 FROM holding_queue LIMIT 1;", nil, nil, nil) == SQLITE_OK
        }
        XCTAssertFalse(hasKv)
        XCTAssertFalse(hasHq)

        // Idempotent second call
        XCTAssertFalse(nativeStore.cleanupLegacyV1StorageIfNeeded(taskStore: taskStore, nowMs: 20_000))
    }

    func testFailedResumableCascadeDeletesAndStateFilteredDeletion() {
        taskStore.upsertTask(makeRow(taskId: "dep-a", group: "g1", state: .dependent))
        taskStore.upsertTask(makeRow(taskId: "dep-b", group: "g1", state: .dependent))
        taskStore.upsertTask(makeRow(taskId: "run-1", group: "g1", state: .running))
        taskStore.upsertTask(makeRow(taskId: "fail-1", group: "g1", state: .failedResumable))
        taskStore.setDependencies(taskId: "dep-a", dependsOnIds: ["run-1"])
        taskStore.setDependencies(taskId: "dep-b", dependsOnIds: ["run-1"])

        XCTAssertEqual(taskStore.queryTasksByIds(["dep-a", "fail-1"]).map { $0.taskId }.sorted(), ["dep-a", "fail-1"])

        // State-filtered deleteTasksByIds skips dep-a (not .running) and removes run-1 only
        let deletedRun = taskStore.deleteTasksByIds(["dep-a", "run-1"], states: [.running])
        XCTAssertEqual(deletedRun.map { $0.taskId }, ["run-1"])
        XCTAssertTrue(taskStore.hasTask(taskId: "dep-a"))

        // deleteTask cascades dependency rows
        _ = taskStore.deleteTask(taskId: "dep-a")
        XCTAssertTrue(taskStore.getDependencies(taskId: "dep-a").isEmpty)
        XCTAssertEqual(taskStore.findDependentTaskIds(dependsOnId: "run-1"), ["dep-b"])

        // deleteTasksByGroup cascades remaining dependency rows and removes failedResumable when requested
        let deletedGroup = taskStore.deleteTasksByGroup("g1", states: [.dependent, .failedResumable], includeChildren: true)
        XCTAssertEqual(Set(deletedGroup.map { $0.taskId }), Set(["dep-b", "fail-1"]))
        XCTAssertTrue(taskStore.findDependentTaskIds(dependsOnId: "run-1").isEmpty)
    }

    func testTwoIndependentNativeStoreInstancesDoNotCollideOnQueueSpecificKey() {
        let secondPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("bd_task_store_2_\(UUID().uuidString).sqlite")
        let secondNative = NativeStore(databasePath: secondPath)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: secondPath + suffix)
            }
        }
        let secondStore = TaskStore(nativeStore: secondNative)

        // Calling secondStore from inside taskStore's transaction must still dispatch onto secondNative's queue
        // rather than colliding on a shared static DispatchSpecificKey.
        try? taskStore.inTransaction {
            taskStore.putSetting(key: "one", value: "1", updatedAtMs: 1)
            try? secondStore.inTransaction {
                secondStore.putSetting(key: "two", value: "2", updatedAtMs: 2)
                XCTAssertEqual(secondStore.getSetting(key: "two"), "2")
            }
        }
        XCTAssertEqual(taskStore.getSetting(key: "one"), "1")
        XCTAssertEqual(secondStore.getSetting(key: "two"), "2")
    }

    func testExtractResumeBytesSupportsPlistAndSecureArchive() throws {
        let plistDict: [String: Any] = ["NSURLSessionResumeBytesReceived": NSNumber(value: 4096)]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0)
        XCTAssertEqual(RetryPolicy.extractResumeBytes(from: plistData), 4096)

        let archivedData = try NSKeyedArchiver.archivedData(
            withRootObject: plistDict as NSDictionary,
            requiringSecureCoding: true
        )
        XCTAssertEqual(RetryPolicy.extractResumeBytes(from: archivedData), 4096)
        XCTAssertNil(RetryPolicy.extractResumeBytes(from: Data("not-a-plist".utf8)))
        XCTAssertNil(RetryPolicy.extractResumeBytes(from: nil))
    }

    func testParseTaskRecordDeleteArgsRejectsMalformedInputs() {
        XCTAssertEqual(
            BDPlugin.parseTaskRecordDeleteArgs([NSNull(), NSNull(), NSNull()]),
            .all
        )
        XCTAssertEqual(
            BDPlugin.parseTaskRecordDeleteArgs(["id1", NSNull(), NSNull()]),
            .byId("id1")
        )
        XCTAssertEqual(
            BDPlugin.parseTaskRecordDeleteArgs([NSNull(), "g1", NSNull()]),
            .byGroup("g1")
        )
        XCTAssertEqual(
            BDPlugin.parseTaskRecordDeleteArgs([NSNull(), NSNull(), ["a", "b"]]),
            .byIds(["a", "b"])
        )

        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs(nil))
        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs("bad"))
        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs([NSNull(), NSNull()]))
        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs([123, NSNull(), NSNull()]))
        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs([NSNull(), 456, NSNull()]))
        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs([NSNull(), NSNull(), "bad"]))
        XCTAssertNil(BDPlugin.parseTaskRecordDeleteArgs([NSNull(), NSNull(), ["ok", 2]]))
    }

    func testIsProtectedContainerPathBlocksSqliteDir() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dbPath = appSupport
            .appendingPathComponent("background_downloader", isDirectory: true)
            .appendingPathComponent("background_downloader.sqlite")
            .path
        XCTAssertTrue(isProtectedContainerPath(dbPath))

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        XCTAssertFalse(isProtectedContainerPath(docs.appendingPathComponent("file.bin").path))
    }
}
