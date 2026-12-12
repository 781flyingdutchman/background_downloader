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

    func testMigratorImportsAllV1NamespacesIsolatesCorruptRowsAndIsIdempotent() throws {
        let encoder = JSONEncoder()

        // 1. logical_tasks (also in paused_tasks -> logical_tasks wins)
        let logicalTask = makeTask(id: "log-1", group: "hls", taskType: "LogicalTask", protocolName: "hls")
        let logicalJson = jsonStringFor(task: logicalTask)!
        let logicalDict: [String: Any] = [
            "taskId": "log-1",
            "protocol": "hls",
            "group": "hls",
            "logicalTaskJsonString": logicalJson,
            "notificationConfigJsonString": "{\"running\":{\"title\":\"L\",\"body\":\"B\"}}",
            "workingDirectoryRelativePath": "background_downloader/logical_tasks/log-1/work",
            "state": ["phase": 2],
            "status": TaskStatus.paused.rawValue
        ]
        let logicalPayload = String(data: try JSONSerialization.data(withJSONObject: logicalDict), encoding: .utf8)!
        nativeStore.put(namespace: .logicalTasks, key: "log-1", payload: logicalPayload)
        nativeStore.put(namespace: .pausedTasks, key: "log-1", payload: logicalJson)
        nativeStore.put(namespace: .logicalTasks, key: "corrupt-logical", payload: "{bad")

        // 2. dependent_tasks
        let depTask = makeTask(id: "dep-1", group: "chain")
        let depItem = DependentItem(
            task: depTask,
            rawTaskJsonString: jsonStringFor(task: depTask)!,
            notificationConfigJsonString: nil,
            remainingDependencyIds: ["pre-1", "pre-2"],
            startAfterRequires: TaskStatus.complete.rawValue,
            createdAtMs: 1234,
            matchedAny: false
        )
        nativeStore.put(namespace: .dependentTasks, key: "dep-1", payload: String(data: try encoder.encode(depItem), encoding: .utf8)!)
        nativeStore.put(namespace: .dependentTasks, key: "corrupt-dep", payload: "bad")

        // 3. scheduled_tasks
        let schedTask = makeTask(id: "sched-1", group: "sched")
        let schedItem = ScheduledItem(
            task: schedTask,
            rawTaskJsonString: jsonStringFor(task: schedTask)!,
            notificationConfigJsonString: nil,
            scheduledAtMs: 2000,
            earliestStartTimeMs: 9000,
            isLogicalTask: false,
            scheduleToken: 1
        )
        nativeStore.put(namespace: .scheduledTasks, key: "sched-1", payload: String(data: try encoder.encode(schedItem), encoding: .utf8)!)

        // 4. retry_tasks + retry_state
        let retryTask = makeTask(id: "retry-1", group: "net").copyWith(retries: 5, retriesRemaining: 3)
        let retryItem = RetryItem(
            task: retryTask,
            notificationConfigJsonString: "{\"error\":{\"title\":\"E\",\"body\":\"B\"}}",
            resumeDataAsBase64String: "cmVzdW1l",
            scheduledAtMs: 3000,
            retryAtMs: 7000,
            scheduleToken: 2
        )
        nativeStore.put(namespace: .retryTasks, key: "retry-1", payload: String(data: try encoder.encode(retryItem), encoding: .utf8)!)
        nativeStore.put(namespace: .retryState, key: "retry-1", payload: String(data: try encoder.encode(RetryProgressState(highWaterMarkBytes: 4096, totalRetriesUsed: 2)), encoding: .utf8)!)
        nativeStore.put(namespace: .retryState, key: "corrupt-rs", payload: "{oops")

        // 5. holding_queue + temp_upload_files
        let hqTask = makeTask(id: "hq-1", group: "batch", priority: 2, creationTime: 500)
        nativeStore.put(EnqueueItem(task: hqTask, notificationConfigJsonString: nil, resumeDataAsBase64String: ""))
        nativeStore.put(namespace: .tempUploadFiles, key: "hq-1", payload: "/tmp/upload_hq1.bin")

        // 6. paused_tasks + resume_data
        let pausedTask = makeTask(id: "paused-1", group: "dl").copyWith(allowPause: true)
        nativeStore.put(namespace: .pausedTasks, key: "paused-1", payload: jsonStringFor(task: pausedTask)!)
        nativeStore.put(namespace: .resumeData, key: "paused-1", payload: String(data: try encoder.encode(ResumeData(task: pausedTask, data: "cGF1c2Vk")), encoding: .utf8)!)
        nativeStore.put(namespace: .resumeData, key: "corrupt-rd", payload: "{bad")

        // 7. recent_completions + updates
        nativeStore.put(namespace: .recentCompletions, key: "pre-0", payload: String(data: try encoder.encode(RecentCompletion(taskId: "pre-0", statusRawValue: TaskStatus.complete.rawValue, finishedAtMs: 8888)), encoding: .utf8)!)
        nativeStore.put(namespace: .statusUpdates, key: "u1", payload: "{\"status\":2}")
        nativeStore.put(namespace: .progressUpdates, key: "u1", payload: "{\"progress\":0.75}")

        let migrated = TaskStoreMigrator.migrateV1ToV2(nativeStore: nativeStore, taskStore: taskStore, nowMs: 10_000)
        XCTAssertTrue(migrated)
        XCTAssertEqual(taskStore.getSetting(key: TaskStoreConstants.settingMigratedV1ToV2), "1")

        let mLog = taskStore.getTask(taskId: "log-1")
        XCTAssertNotNil(mLog)
        XCTAssertEqual(mLog?.state, .paused)
        XCTAssertTrue(mLog?.compositeStateJson?.contains("phase") == true)

        let mDep = taskStore.getTask(taskId: "dep-1")
        XCTAssertEqual(mDep?.state, .dependent)
        XCTAssertEqual(mDep?.depRequiresStatus, TaskStatus.complete.rawValue)
        XCTAssertEqual(taskStore.getDependencies(taskId: "dep-1"), ["pre-1", "pre-2"])
        XCTAssertEqual(taskStore.findDependentTaskIds(dependsOnId: "pre-2"), ["dep-1"])

        let mSched = taskStore.getTask(taskId: "sched-1")
        XCTAssertEqual(mSched?.state, .scheduled)
        XCTAssertEqual(mSched?.nextRunAtMs, 9000)

        let mRetry = taskStore.getTask(taskId: "retry-1")
        XCTAssertEqual(mRetry?.state, .retrying)
        XCTAssertEqual(mRetry?.nextRunAtMs, 7000)
        XCTAssertEqual(mRetry?.retryHighWaterBytes, 4096)
        XCTAssertEqual(mRetry?.retryTotalUsed, 2)
        XCTAssertNotNil(mRetry?.resumeDataJson)

        let mHq = taskStore.getTask(taskId: "hq-1")
        XCTAssertEqual(mHq?.state, .queued)
        XCTAssertEqual(mHq?.priority, 2)
        XCTAssertEqual(mHq?.tempFilePath, "/tmp/upload_hq1.bin")

        let mPaused = taskStore.getTask(taskId: "paused-1")
        XCTAssertEqual(mPaused?.state, .paused)
        XCTAssertEqual(mPaused?.canResume, true)
        XCTAssertTrue(mPaused?.resumeDataJson?.contains("cGF1c2Vk") == true)

        XCTAssertEqual(taskStore.getRecentCompletion(taskId: "pre-0", minFinishedAtMs: 8000)?.statusOrdinal, TaskStatus.complete.rawValue)
        XCTAssertEqual(taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus), ["u1": "{\"status\":2}"])
        XCTAssertEqual(taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeProgress), ["u1": "{\"progress\":0.75}"])

        // Idempotent second call
        XCTAssertFalse(TaskStoreMigrator.migrateV1ToV2(nativeStore: nativeStore, taskStore: taskStore, nowMs: 20_000))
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

    func testMigratorSkipsLogicalTasksWhenDisabledAndImportsOrphanResumeData() throws {
        let encoder = JSONEncoder()
        let logicalTask = makeTask(id: "log-only", group: "hls", taskType: "LogicalTask", protocolName: "hls")
        let logicalDict: [String: Any] = [
            "taskId": "log-only",
            "protocol": "hls",
            "group": "hls",
            "logicalTaskJsonString": jsonStringFor(task: logicalTask)!,
            "status": TaskStatus.enqueued.rawValue
        ]
        nativeStore.put(
            namespace: .logicalTasks,
            key: "log-only",
            payload: String(data: try JSONSerialization.data(withJSONObject: logicalDict), encoding: .utf8)!
        )
        nativeStore.put(
            namespace: .pausedTasks,
            key: "log-only",
            payload: jsonStringFor(task: logicalTask)!
        )

        let orphanTask = makeTask(id: "orphan-failed", group: "net")
        let orphanResume = ResumeData(task: orphanTask, data: "b3JwaGFu")
        nativeStore.put(
            namespace: .resumeData,
            key: "orphan-failed",
            payload: String(data: try encoder.encode(orphanResume), encoding: .utf8)!
        )

        let migrated = TaskStoreMigrator.migrateV1ToV2(
            nativeStore: nativeStore,
            taskStore: taskStore,
            nowMs: 5000,
            includeLogicalTasks: false
        )
        XCTAssertTrue(migrated)
        XCTAssertNil(taskStore.getTask(taskId: "log-only"))
        let orphanRow = taskStore.getTask(taskId: "orphan-failed")
        XCTAssertEqual(orphanRow?.state, .failedResumable)
        XCTAssertEqual(orphanRow?.canResume, true)
        XCTAssertTrue(orphanRow?.resumeDataJson?.contains("b3JwaGFu") == true)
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

    func testMigrateLogicalTasksIfNeededRunsAfterV1ToV2AndCleansNativeStore() throws {
        let runningLogical = makeTask(id: "log-run", group: "hls", taskType: "LogicalTask", protocolName: "hls")
        let pausedLogical = makeTask(id: "log-pause", group: "s3", taskType: "LogicalTask", protocolName: "s3")
        let legacyPausedLogical = makeTask(id: "log-legacy-paused", group: "tus", taskType: "LogicalTask", protocolName: "tus")

        let runningDict: [String: Any] = [
            "taskId": "log-run",
            "protocol": "hls",
            "group": "hls",
            "logicalTaskJsonString": jsonStringFor(task: runningLogical)!,
            "notificationConfigJsonString": "{\"running\":{\"title\":\"Running\"}}",
            "status": TaskStatus.running.rawValue
        ]
        let pausedDict: [String: Any] = [
            "taskId": "log-pause",
            "protocol": "s3",
            "group": "s3",
            "logicalTaskJsonString": jsonStringFor(task: pausedLogical)!,
            "status": TaskStatus.paused.rawValue
        ]
        nativeStore.put(
            namespace: .logicalTasks,
            key: "log-run",
            payload: String(data: try JSONSerialization.data(withJSONObject: runningDict), encoding: .utf8)!
        )
        nativeStore.put(
            namespace: .logicalTasks,
            key: "log-pause",
            payload: String(data: try JSONSerialization.data(withJSONObject: pausedDict), encoding: .utf8)!
        )
        nativeStore.put(
            namespace: .pausedTasks,
            key: "log-legacy-paused",
            payload: jsonStringFor(task: legacyPausedLogical)!
        )

        // Simulate Phase 2B upgrade where migrated_v1_to_v2 is already "1"
        XCTAssertTrue(
            TaskStoreMigrator.migrateV1ToV2(
                nativeStore: nativeStore,
                taskStore: taskStore,
                nowMs: 1000,
                includeLogicalTasks: false
            )
        )
        XCTAssertNil(taskStore.getTask(taskId: "log-run"))
        XCTAssertNil(taskStore.getTask(taskId: "log-pause"))

        // Phase 3 migration imports all logical records & cleans legacy keys idempotently
        XCTAssertTrue(
            TaskStoreMigrator.migrateLogicalTasksIfNeeded(
                nativeStore: nativeStore,
                taskStore: taskStore,
                nowMs: 2000
            )
        )
        XCTAssertFalse(
            TaskStoreMigrator.migrateLogicalTasksIfNeeded(
                nativeStore: nativeStore,
                taskStore: taskStore,
                nowMs: 3000
            )
        )

        let rowRun = taskStore.getTask(taskId: "log-run")
        XCTAssertEqual(rowRun?.state, .running)
        XCTAssertNotNil(rowRun?.compositeStateJson)
        XCTAssertTrue(rowRun?.notificationConfigJson?.contains("Running") == true)

        let rowPause = taskStore.getTask(taskId: "log-pause")
        XCTAssertEqual(rowPause?.state, .paused)
        XCTAssertNotNil(rowPause?.compositeStateJson)

        let rowLegacy = taskStore.getTask(taskId: "log-legacy-paused")
        XCTAssertEqual(rowLegacy?.state, .paused)

        XCTAssertTrue(nativeStore.getAll(namespace: .logicalTasks).isEmpty)
        XCTAssertNil(nativeStore.get(namespace: .pausedTasks, key: "log-legacy-paused"))
    }
}
