import Flutter
import Foundation
import XCTest
@testable import background_downloader

private final class MockTransferDispatcher: TransferDispatching {
    struct DispatchedCall {
        let task: Task
        let generation: Int64
        let resumeDataAsBase64String: String
        let earliestBeginDate: Date?
        let skipEnqueuedStatusUpdate: Bool
    }

    var shouldSucceed = true
    var dispatchedCalls = [DispatchedCall]()
    var sentinels = [(task: Task, generation: Int64, earliestBeginDate: Date)]()
    var activeExternalIds = Set<String>()

    func dispatch(
        task: Task,
        generation: Int64,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool
    ) async -> DispatchResult {
        dispatchedCalls.append(
            DispatchedCall(
                task: task,
                generation: generation,
                resumeDataAsBase64String: resumeDataAsBase64String,
                earliestBeginDate: earliestBeginDate,
                skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
            )
        )
        return DispatchResult(success: shouldSucceed)
    }

    func dispatchLogicalSentinel(task: Task, generation: Int64, earliestBeginDate: Date) async -> Bool {
        sentinels.append((task: task, generation: generation, earliestBeginDate: earliestBeginDate))
        return shouldSucceed
    }

    func allSessionTasks() async -> [URLSessionTask] { [] }
    func sessionTasks(group: String?) async -> [URLSessionTask] { [] }
    func externalActiveCheck(taskId: String) async -> Bool { activeExternalIds.contains(taskId) }
}

// RecordingMethodChannel removed: EventOutbox accepts channelInvoker directly.

final class TaskCoordinatorTests: XCTestCase {

    private var tempDbPath: String!
    private var nativeStore: NativeStore!
    private var taskStore: TaskStore!
    private var registry: ActiveTransferRegistry!
    private var outbox: EventOutbox!
    private var dispatcher: MockTransferDispatcher!
    private var coordinator: TaskCoordinator!

    override func setUp() {
        super.setUp()
        tempDbPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("bd_coord_\(UUID().uuidString).sqlite")
        nativeStore = NativeStore(databasePath: tempDbPath)
        taskStore = TaskStore(nativeStore: nativeStore)
        registry = ActiveTransferRegistry()
        outbox = EventOutbox(
            taskStore: taskStore,
            channelProvider: { nil },
            forceFailProvider: { false },
            timeoutSeconds: 0.2,
            enterBackgroundCallback: {},
            leaveBackgroundCallback: {}
        )
        dispatcher = MockTransferDispatcher()
        coordinator = TaskCoordinator(
            taskStore: taskStore,
            registry: registry,
            outbox: outbox,
            dispatcher: dispatcher,
            holdingQueueConfig: .inactive,
            enableWatchdog: false
        )
    }

    override func tearDown() {
        coordinator = nil
        dispatcher = nil
        outbox = nil
        registry = nil
        taskStore = nil
        nativeStore = nil
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: tempDbPath + suffix)
        }
        super.tearDown()
    }

    private func makeTask(
        id: String,
        url: String = "https://example.com/file.bin",
        group: String = "default",
        priority: Int = 5,
        retries: Int = 0,
        retriesRemaining: Int = 0,
        allowPause: Bool = true,
        creationTime: Int64 = 1000,
        options: TaskOptions? = nil
    ) -> Task {
        Task(
            taskId: id,
            url: url,
            filename: "\(id).bin",
            baseDirectory: BaseDirectory.applicationDocuments.rawValue,
            group: group,
            updates: Updates.statusChangeAndProgressUpdates.rawValue,
            retries: retries,
            retriesRemaining: retriesRemaining,
            allowPause: allowPause,
            priority: priority,
            creationTime: creationTime,
            options: options,
            taskType: "DownloadTask"
        )
    }

    func testRetryPolicyExponentialBackoffAndProgressReset() throws {
        let baseTask = makeTask(id: "r1", retries: 3, retriesRemaining: 2)
        let decision1 = RetryPolicy.evaluateRetry(
            task: baseTask,
            durableBytes: 0,
            highWaterBytes: 0,
            totalRetriesUsed: 1
        )
        XCTAssertTrue(decision1.willRetry)
        XCTAssertEqual(decision1.nextRetriesRemaining, 1)
        XCTAssertEqual(decision1.delaySeconds, 4.0) // retry index 1 -> 2 << 1 = 4s

        let config = RetryConfig(
            resetRetriesOnProgress: true,
            minProgressBytes: 1000,
            maxTotalRetries: 5,
            firstRetryDelayMs: 2000,
            maxRetryDelayMs: 10000,
            jitter: 0.0
        )
        let cfgTask = makeTask(
            id: "r2",
            retries: 2,
            retriesRemaining: 0,
            options: TaskOptions(retryConfig: config)
        )
        // Without progress and retriesRemaining == 0 -> no retry
        let noProgress = RetryPolicy.evaluateRetry(
            task: cfgTask,
            durableBytes: 500,
            highWaterBytes: 0,
            totalRetriesUsed: 2
        )
        XCTAssertFalse(noProgress.willRetry)

        // With progress >= 1000 -> resets consecutive retries!
        let withProgress = RetryPolicy.evaluateRetry(
            task: cfgTask,
            durableBytes: 1500,
            highWaterBytes: 0,
            totalRetriesUsed: 2,
            jitterFactorOverride: 1.0
        )
        XCTAssertTrue(withProgress.willRetry)
        XCTAssertEqual(withProgress.nextRetriesRemaining, 1)
        XCTAssertEqual(withProgress.highWaterMarkBytes, 1500)
        XCTAssertEqual(withProgress.totalRetriesUsed, 3)
        XCTAssertEqual(withProgress.delaySeconds, 2.0)

        // extractResumeBytes from binary plist
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["NSURLSessionResumeBytesReceived": 4096],
            format: .binary,
            options: 0
        )
        XCTAssertEqual(RetryPolicy.extractResumeBytes(from: plistData), 4096)
    }

    func testSlotSchedulerConcurrencyHostGroupAndPriorityOrdering() {
        let config = HoldingQueueConfig(
            isActive: true,
            maxConcurrent: 3,
            maxConcurrentByHost: 1,
            maxConcurrentByGroup: 2
        )
        let running = [
            StoredTaskRow(
                taskId: "running-1",
                group: "g1",
                host: "a.com",
                taskType: "DownloadTask",
                priority: 5,
                creationTime: 100,
                state: .running,
                generation: 1,
                taskJson: "{}",
                createdAtMs: 100,
                updatedAtMs: 100
            )
        ]
        let queued = [
            QueuedTaskMeta(taskId: "q-same-host", priority: 1, creationTime: 200, host: "a.com", group: "g2"),
            QueuedTaskMeta(taskId: "q-host-b", priority: 2, creationTime: 300, host: "b.com", group: "g1"),
            QueuedTaskMeta(taskId: "q-host-c-blocked-group", priority: 3, creationTime: 400, host: "c.com", group: "g1"),
            QueuedTaskMeta(taskId: "q-host-d", priority: 4, creationTime: 500, host: "d.com", group: "g2")
        ]
        let selected = SlotScheduler.selectNextToStart(config: config, queued: queued, running: running)
        // q-same-host blocked (a.com=1), q-host-b fits (g1=1->2, b.com=0->1), q-host-c blocked (g1=2), q-host-d fits!
        XCTAssertEqual(selected, ["q-host-b", "q-host-d"])

        XCTAssertFalse(SlotScheduler.canStartImmediately(config: config, host: "a.com", group: "g2", queuedCount: 0, running: running))
        XCTAssertTrue(SlotScheduler.canStartImmediately(config: config, host: "z.com", group: "g2", queuedCount: 0, running: running))
    }

    func testTaskDescriptionCodecParsesV2LegacyAndFencesStaleGeneration() {
        let task = makeTask(id: "t-codec", url: "https://example.com/x")
        let json = jsonStringFor(task: task)!
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: "t-codec",
                group: "default",
                host: "example.com",
                taskType: "DownloadTask",
                priority: 5,
                creationTime: 1000,
                state: .running,
                generation: 2,
                taskJson: json,
                notificationConfigJson: "{\"running\":{\"title\":\"T\",\"body\":\"B\"}}",
                createdAtMs: 1000,
                updatedAtMs: 1000
            )
        )

        let v2Desc = TaskDescriptionCodec.encode(taskId: "t-codec", generation: 2)
        XCTAssertEqual(TaskDescriptionCodec.parse(v2Desc), .v2(taskId: "t-codec", generation: 2, isSentinel: false))
        let resolvedValid = TaskDescriptionCodec.resolve(taskDescription: v2Desc, taskStore: taskStore, registry: registry)
        XCTAssertEqual(resolvedValid?.task.taskId, "t-codec")
        XCTAssertEqual(resolvedValid?.generation, 2)
        XCTAssertFalse(resolvedValid?.isSentinel ?? true)

        // Stale generation (gen 1 vs current gen 2) returns nil!
        let staleDesc = TaskDescriptionCodec.encode(taskId: "t-codec", generation: 1)
        XCTAssertNil(TaskDescriptionCodec.resolve(taskDescription: staleDesc, taskStore: taskStore, registry: registry))

        // Sentinel encoding
        let sentinelDesc = TaskDescriptionCodec.encodeSentinel(taskId: "t-codec", generation: 2)
        let resolvedSentinel = TaskDescriptionCodec.resolve(taskDescription: sentinelDesc, taskStore: taskStore, registry: registry)
        XCTAssertEqual(resolvedSentinel?.isSentinel, true)

        // Legacy v1 running task (not in TaskStore) resolves cleanly
        let legacyTask = makeTask(id: "legacy-run")
        let legacyJson = jsonStringFor(task: legacyTask)! + separatorString + "{}"
        let resolvedLegacy = TaskDescriptionCodec.resolve(taskDescription: legacyJson, taskStore: taskStore, registry: registry)
        XCTAssertEqual(resolvedLegacy?.task.taskId, "legacy-run")
        XCTAssertEqual(resolvedLegacy?.isLegacy, true)
    }

    func testDependencyEvaluatorWaitRecentCompletionMismatchCycleAndExpiration() {
        let eval = DependencyEvaluator(taskStore: taskStore)
        let pre = makeTask(id: "pre-1")
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: "pre-1",
                group: "default",
                host: "example.com",
                taskType: "DownloadTask",
                priority: 5,
                creationTime: 1000,
                state: .running,
                generation: 1,
                taskJson: jsonStringFor(task: pre)!,
                createdAtMs: 1000,
                updatedAtMs: 1000
            )
        )

        // Active prerequisite -> wait(["pre-1"], false)
        let depTask = makeTask(id: "dep-1", options: TaskOptions(startAfterTaskIds: ["pre-1"], startAfterRequires: TaskStatus.complete.rawValue))
        XCTAssertEqual(eval.evaluateDependencies(task: depTask, nowMs: 2000, externalActiveCheck: { _ in false }), .wait(["pre-1"], false))

        let depRow = StoredTaskRow(
            taskId: "dep-1",
            group: "default",
            host: "example.com",
            taskType: "DownloadTask",
            priority: 5,
            creationTime: 2000,
            state: .dependent,
            generation: 1,
            taskJson: jsonStringFor(task: depTask)!,
            depRequiresStatus: TaskStatus.complete.rawValue,
            createdAtMs: 2000,
            updatedAtMs: 2000
        )
        _ = eval.commitDependentIfStillWaiting(row: depRow, remainingIds: ["pre-1"], initialMatchedAny: false, nowMs: 2000)

        // Cycle check
        let cyclic = makeTask(id: "pre-1", options: TaskOptions(startAfterTaskIds: ["dep-1"]))
        XCTAssertEqual(eval.evaluateDependencies(task: cyclic, nowMs: 2100, externalActiveCheck: { _ in false }), .discard)

        // Prerequisite completes -> dep-1 becomes toLaunch
        _ = taskStore.deleteTask(taskId: "pre-1")
        let res = eval.onTaskFinalStatus(taskId: "pre-1", status: .complete, nowMs: 3000)
        XCTAssertEqual(res.toLaunch.map { $0.taskId }, ["dep-1"])

        // 10s recent completion window allows immediate start
        let immediateAfter = makeTask(id: "dep-2", options: TaskOptions(startAfterTaskIds: ["pre-1"], startAfterRequires: TaskStatus.complete.rawValue))
        XCTAssertEqual(eval.evaluateDependencies(task: immediateAfter, nowMs: 8000, externalActiveCheck: { _ in false }), .startImmediately)
        // Expired after 10s -> discard
        XCTAssertEqual(eval.evaluateDependencies(task: immediateAfter, nowMs: 15000, externalActiveCheck: { _ in false }), .discard)
    }

    func testCoordinatorLifecycleEnqueueRetryPauseCancelHoldingQueueAndFencing() async {
        // 1. HoldingQueue maxConcurrent = 1: second task stays .queued until first finishes
        await coordinator.configureHoldingQueue(maxConcurrent: 1, maxConcurrentByHost: 10, maxConcurrentByGroup: 10)
        let t1 = makeTask(id: "t1", priority: 5, retries: 1, retriesRemaining: 1)
        let t2 = makeTask(id: "t2", priority: 2)
        let ok1 = await coordinator.enqueue(taskJsonString: jsonStringFor(task: t1)!, decodedTask: t1, notificationConfigJsonString: nil)
        XCTAssertTrue(ok1)
        await coordinator.advanceQueue()
        let ok2 = await coordinator.enqueue(taskJsonString: jsonStringFor(task: t2)!, decodedTask: t2, notificationConfigJsonString: nil)
        XCTAssertTrue(ok2)
        await coordinator.advanceQueue()
        XCTAssertEqual(taskStore.getTask(taskId: "t1")?.state, .running)
        XCTAssertEqual(taskStore.getTask(taskId: "t2")?.state, .queued)
        XCTAssertEqual(dispatcher.dispatchedCalls.map { $0.task.taskId }, ["t1"])

        // 2. Stale generation completion is ignored!
        coordinator.completeTransferSync(task: t1, generation: 999, status: .complete)
        XCTAssertEqual(taskStore.getTask(taskId: "t1")?.state, .running)

        // 3. Failure with retriesRemaining > 0 moves t1 to .retrying, releases slot so t2 starts!
        let genT1 = taskStore.getTask(taskId: "t1")!.generation
        coordinator.completeTransferSync(
            task: t1,
            generation: genT1,
            status: .failed,
            taskException: TaskException(type: .connection, description: "timeout")
        )
        // Wait briefly for detached async followup (retry dispatch + advanceQueue)
        try? await _Concurrency.Task.sleep(nanoseconds: 100_000_000)
        await coordinator.advanceQueue()
        XCTAssertEqual(taskStore.getTask(taskId: "t1")?.state, .retrying)
        XCTAssertEqual(taskStore.getTask(taskId: "t2")?.state, .running)

        // 4. Pause blocked on .retrying, succeeds on .queued after enqueueing t3 while slot full
        let pauseRetrying = await coordinator.pause(taskId: "t1")
        XCTAssertFalse(pauseRetrying)
        let t3 = makeTask(id: "t3", allowPause: true)
        _ = await coordinator.enqueue(taskJsonString: jsonStringFor(task: t3)!, decodedTask: t3, notificationConfigJsonString: nil)
        XCTAssertEqual(taskStore.getTask(taskId: "t3")?.state, .queued)
        let pausedT3 = await coordinator.pause(taskId: "t3")
        XCTAssertTrue(pausedT3)
        XCTAssertEqual(taskStore.getTask(taskId: "t3")?.state, .paused)
        XCTAssertEqual(coordinator.pausedTasksJsonStrings(group: nil).count, 1)

        // 5. Cancel removes t1 (retrying) and t3 (paused) and drain works cleanly
        let cancelOk = await coordinator.cancel(taskIds: ["t1", "t3"])
        XCTAssertTrue(cancelOk)
        XCTAssertNil(taskStore.getTask(taskId: "t1"))
        XCTAssertNil(taskStore.getTask(taskId: "t3"))

        // 6. Disable HoldingQueue + complete t2 cleans all state
        await coordinator.disableHoldingQueue()
        coordinator.completeTransferSync(task: t2, generation: taskStore.getTask(taskId: "t2")?.generation, status: .complete)
        try? await _Concurrency.Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(taskStore.countTasks(), 0)
    }

    func testEventOutboxDeliversFifoAndPersistsFallbackWhenForcedOrDisconnected() async {
        let lock = NSLock()
        var recordedMethods = [String]()
        var forceFail = false
        let liveOutbox = EventOutbox(
            taskStore: taskStore,
            channelInvoker: { method, _, completion in
                lock.withLock {
                    recordedMethods.append(method)
                }
                completion(true)
                return true
            },
            forceFailProvider: { forceFail },
            timeoutSeconds: 0.5,
            enterBackgroundCallback: {},
            leaveBackgroundCallback: {}
        )
        let task = makeTask(id: "evt-1")
        liveOutbox.enqueueStatusUpdate(task: task, statusUpdate: TaskStatusUpdate(task: task, taskStatus: .enqueued))
        liveOutbox.enqueueProgressUpdate(task: task, progress: 0.5, expectedFileSize: 100, networkSpeed: 1.0, timeRemainingMillis: 1000)

        // Enable forceFail: channel STILL invoked, AND fallback persisted to TaskStore.undelivered_events!
        forceFail = true
        liveOutbox.enqueueStatusUpdate(task: task, statusUpdate: TaskStatusUpdate(task: task, taskStatus: .complete))
        await liveOutbox.flush()

        XCTAssertEqual(lock.withLock { recordedMethods }, ["statusUpdate", "progressUpdate", "statusUpdate"])
        let popped = taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus)
        XCTAssertNotNil(popped["evt-1"])

        // Disconnected channel fallback
        outbox.enqueueProgressUpdate(task: task, progress: 0.25, expectedFileSize: 100, networkSpeed: -1, timeRemainingMillis: -1000)
        await outbox.flush()
        let poppedProg = taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeProgress)
        XCTAssertNotNil(poppedProg["evt-1"])
    }

    func testCompositeParentIdSlotExclusionAndNativeChunkRouting() async {
        // 1. compositeParentId identifies both logical sub-tasks and chunkGroup tasks
        let subTask = makeTask(
            id: "sub-task-1",
            options: TaskOptions(subTaskOptions: SubTaskOptions(parentTaskId: "log-parent"))
        )
        XCTAssertEqual(logicalParentId(task: subTask), "log-parent")
        XCTAssertEqual(compositeParentId(task: subTask), "log-parent")

        let chunkTask = Task(
            url: "https://example.com/chunk.bin",
            filename: "c1",
            baseDirectory: BaseDirectory.temporary.rawValue,
            group: chunkGroup,
            updates: Updates.statusChangeAndProgressUpdates.rawValue,
            metaData: "{\"parentTaskId\":\"pd-parent\",\"from\":\"0\",\"to\":\"99\"}",
            taskType: "DownloadTask"
        )
        XCTAssertNil(logicalParentId(task: chunkTask))
        XCTAssertEqual(chunkParentId(task: chunkTask), "pd-parent")
        XCTAssertEqual(compositeParentId(task: chunkTask), "pd-parent")

        // 2. SlotScheduler excludes LogicalTask parents and children from active slot usage
        let nowMs: Int64 = 1000
        let logicalParentRow = StoredTaskRow(
            taskId: "log-parent",
            group: "hls",
            host: "example.com",
            taskType: "LogicalTask",
            parentTaskId: nil,
            priority: 5,
            creationTime: 100,
            state: .running,
            generation: 1,
            taskJson: "{}",
            compositeStateJson: "{\"taskId\":\"log-parent\"}",
            createdAtMs: nowMs,
            updatedAtMs: nowMs
        )
        let logicalChildRow = StoredTaskRow(
            taskId: "log-child",
            group: "hls",
            host: "example.com",
            taskType: "DownloadTask",
            parentTaskId: "log-parent",
            priority: 5,
            creationTime: 101,
            state: .running,
            generation: 1,
            taskJson: "{}",
            createdAtMs: nowMs,
            updatedAtMs: nowMs
        )
        let selected = SlotScheduler.selectNextToStart(
            config: HoldingQueueConfig(isActive: true, maxConcurrent: 1, maxConcurrentByHost: 1, maxConcurrentByGroup: 1),
            queued: [QueuedTaskMeta(taskId: "q-next", priority: 5, creationTime: 102, host: "example.com", group: "hls")],
            running: [logicalParentRow, logicalChildRow]
        )
        XCTAssertEqual(selected, ["q-next"])

        // 3. completeTransferSync preserves compositeStateJson on paused LogicalTask
        taskStore.upsertTask(logicalParentRow)
        let pausedLogical = Task(
            taskId: "log-parent",
            url: "https://example.com/p",
            filename: "p",
            baseDirectory: BaseDirectory.applicationDocuments.rawValue,
            group: "hls",
            updates: Updates.statusChangeAndProgressUpdates.rawValue,
            allowPause: true,
            taskType: "LogicalTask",
            protocolName: "hls"
        )
        coordinator.completeTransferSync(task: pausedLogical, generation: nil, status: .paused)
        let pausedRow = taskStore.getTask(taskId: "log-parent")
        XCTAssertEqual(pausedRow?.state, .paused)
        XCTAssertEqual(pausedRow?.compositeStateJson, "{\"taskId\":\"log-parent\"}")
        let allPaused = coordinator.pausedTasksJsonStrings(group: nil)
        XCTAssertEqual(allPaused.count, 1)
        await outbox.flush()
        let logParentEvents = taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus)
        XCTAssertNotNil(logParentEvents["log-parent"])

        // 4. Chunk completion and retry do NOT leak into EventOutbox or pausedTasks
        let chunkRow = StoredTaskRow(
            taskId: chunkTask.taskId,
            group: chunkGroup,
            host: "example.com",
            taskType: "DownloadTask",
            parentTaskId: "pd-parent",
            priority: 5,
            creationTime: 200,
            state: .running,
            generation: 1,
            taskJson: jsonStringFor(task: chunkTask)!,
            createdAtMs: nowMs,
            updatedAtMs: nowMs
        )
        taskStore.upsertTask(chunkRow)
        coordinator.completeTransferSync(task: chunkTask, generation: 1, status: .paused, resumeData: Data("res".utf8))
        XCTAssertEqual(taskStore.getTask(taskId: chunkTask.taskId)?.state, .paused)
        XCTAssertEqual(coordinator.pausedTasksJsonStrings(group: chunkGroup).count, 0)

        let retryingChunk = chunkTask.copyWith(retries: 1, retriesRemaining: 1)
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: retryingChunk.taskId,
                group: chunkGroup,
                host: "example.com",
                taskType: "DownloadTask",
                parentTaskId: "pd-parent",
                priority: 5,
                creationTime: 200,
                state: .running,
                generation: 2,
                taskJson: jsonStringFor(task: retryingChunk)!,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
        )
        coordinator.completeTransferSync(task: retryingChunk, generation: 2, status: .failed)
        XCTAssertEqual(taskStore.getTask(taskId: retryingChunk.taskId)?.state, .retrying)
        await outbox.flush()
        XCTAssertTrue(taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus).isEmpty)

        // 5. updateProgress(generation: nil) preserves mimeType/charSet stored under TaskStore generation
        let mimeTaskId = "mime-preserve-\(UUID().uuidString)"
        let mimeTask = makeTask(id: mimeTaskId)
        let sharedRow = StoredTaskRow(
            taskId: mimeTaskId,
            group: mimeTask.group,
            host: "example.com",
            taskType: mimeTask.taskType,
            parentTaskId: nil,
            priority: mimeTask.priority,
            creationTime: mimeTask.creationTime,
            state: .running,
            generation: 1,
            taskJson: jsonStringFor(task: mimeTask)!,
            createdAtMs: nowMs,
            updatedAtMs: nowMs
        )
        TaskStore.shared.upsertTask(sharedRow)
        defer {
            _ = TaskStore.shared.deleteTask(taskId: mimeTaskId)
            ActiveTransferRegistry.shared.removeState(taskId: mimeTaskId, expectedGeneration: 1)
        }
        ActiveTransferRegistry.shared.setMimeType("application/zip", charSet: nil, taskId: mimeTaskId, generation: 1)
        updateProgress(task: mimeTask, totalBytesExpected: 1000, totalBytesDone: 500)
        let preserved = ActiveTransferRegistry.shared.mimeAndCharSet(taskId: mimeTaskId, generation: 1)
        XCTAssertEqual(preserved.0, "application/zip")
        XCTAssertNil(preserved.1)
    }

    func testBumpOrRemoveInactiveRowPreservesGenerationMonotonicity() async {
        let task = makeTask(id: "re-enqueue-gen")
        let taskJson = jsonStringFor(task: task)!
        let nowMs: Int64 = 10_000
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: task.taskId,
                group: task.group,
                host: "example.com",
                taskType: task.taskType,
                priority: task.priority,
                creationTime: task.creationTime,
                state: .paused,
                generation: 4,
                taskJson: taskJson,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
        )

        let ok = await coordinator.enqueue(
            taskJsonString: taskJson,
            decodedTask: task,
            notificationConfigJsonString: nil
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(dispatcher.dispatchedCalls.last?.generation, 5)
        XCTAssertEqual(taskStore.getTask(taskId: task.taskId)?.generation, 5)
    }

    func testDependencyEvaluatorCascadesFailuresTransitively() {
        let eval = DependencyEvaluator(taskStore: taskStore)
        let taskA = makeTask(id: "chain-a")
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: taskA.taskId,
                group: "default",
                host: "example.com",
                taskType: "DownloadTask",
                priority: 5,
                creationTime: 1000,
                state: .running,
                generation: 1,
                taskJson: jsonStringFor(task: taskA)!,
                createdAtMs: 1000,
                updatedAtMs: 1000
            )
        )

        let taskB = makeTask(
            id: "chain-b",
            options: TaskOptions(startAfterTaskIds: ["chain-a"], startAfterRequires: TaskStatus.complete.rawValue)
        )
        let rowB = StoredTaskRow(
            taskId: taskB.taskId,
            group: "default",
            host: "example.com",
            taskType: "DownloadTask",
            priority: 5,
            creationTime: 2000,
            state: .dependent,
            generation: 1,
            taskJson: jsonStringFor(task: taskB)!,
            depRequiresStatus: TaskStatus.complete.rawValue,
            createdAtMs: 2000,
            updatedAtMs: 2000
        )
        _ = eval.commitDependentIfStillWaiting(row: rowB, remainingIds: ["chain-a"], initialMatchedAny: false, nowMs: 2000)

        let taskC = makeTask(
            id: "chain-c",
            options: TaskOptions(startAfterTaskIds: ["chain-b"], startAfterRequires: TaskStatus.complete.rawValue)
        )
        let rowC = StoredTaskRow(
            taskId: taskC.taskId,
            group: "default",
            host: "example.com",
            taskType: "DownloadTask",
            priority: 5,
            creationTime: 3000,
            state: .dependent,
            generation: 1,
            taskJson: jsonStringFor(task: taskC)!,
            depRequiresStatus: TaskStatus.complete.rawValue,
            createdAtMs: 3000,
            updatedAtMs: 3000
        )
        _ = eval.commitDependentIfStillWaiting(row: rowC, remainingIds: ["chain-b"], initialMatchedAny: false, nowMs: 3000)

        _ = taskStore.deleteTask(taskId: "chain-a")
        let result = eval.onTaskFinalStatus(taskId: "chain-a", status: .failed, nowMs: 4000)
        XCTAssertTrue(result.toLaunch.isEmpty)
        XCTAssertEqual(Set(result.toCancel.map { $0.taskId }), Set(["chain-b", "chain-c"]))
        XCTAssertNil(taskStore.getTask(taskId: "chain-b"))
        XCTAssertNil(taskStore.getTask(taskId: "chain-c"))
        XCTAssertEqual(taskStore.getRecentCompletion(taskId: "chain-b", minFinishedAtMs: 0)?.statusOrdinal, TaskStatus.canceled.rawValue)
    }

    func testEventOutboxTimeoutDoesNotCrashOnLateCallback() async {
        var capturedCallback: ((Any?) -> Void)?
        let timeoutOutbox = EventOutbox(
            taskStore: taskStore,
            channelProvider: { nil },
            channelInvoker: { _, _, callback in
                capturedCallback = callback
                return true
            },
            forceFailProvider: { false },
            timeoutSeconds: 0.05,
            enterBackgroundCallback: {},
            leaveBackgroundCallback: {}
        )
        let task = makeTask(id: "outbox-timeout-1")
        let statusUpdate = TaskStatusUpdate(task: task, taskStatus: .failed)
        timeoutOutbox.enqueueStatusUpdate(task: task, statusUpdate: statusUpdate)
        await timeoutOutbox.flush()

        // Invoke late channel callback after timeout already resumed continuation.
        XCTAssertNotNil(capturedCallback)
        capturedCallback?(true)

        let fallbacks = taskStore.popAllUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus)
        XCTAssertEqual(fallbacks.count, 1)
    }

    func testResumePreservesRetryBudgetAndRollsBackOnDispatchFailure() async {
        let task = makeTask(id: "resume-rollback-1", retries: 5, retriesRemaining: 3, allowPause: true)
        let taskJson = jsonStringFor(task: task)!
        let resumeBase64 = Data("resume-bytes".utf8).base64EncodedString()
        let resumeJsonData = try! JSONEncoder().encode(ResumeData(task: task, data: resumeBase64))
        let resumeJsonString = String(data: resumeJsonData, encoding: .utf8)!
        let nowMs: Int64 = 12_000
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: task.taskId,
                group: task.group,
                host: "example.com",
                taskType: task.taskType,
                priority: task.priority,
                creationTime: task.creationTime,
                state: .paused,
                generation: 2,
                taskJson: taskJson,
                resumeDataJson: resumeJsonString,
                canResume: true,
                retryHighWaterBytes: 4096,
                retryTotalUsed: 2,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
        )

        dispatcher.shouldSucceed = false
        let resumedOk = await coordinator.resume(task: task, taskJsonString: taskJson, notificationConfigJsonString: nil)
        XCTAssertFalse(resumedOk)

        let rolledBack = taskStore.getTask(taskId: task.taskId)
        XCTAssertEqual(rolledBack?.state, .paused)
        XCTAssertEqual(rolledBack?.generation, 4)
        XCTAssertEqual(rolledBack?.retryHighWaterBytes, 4096)
        XCTAssertEqual(rolledBack?.retryTotalUsed, 2)
        XCTAssertEqual(rolledBack?.resumeDataJson, resumeJsonString)
    }

    func testRetryPolicyClampsExtremeAndNaNDelays() {
        let retryConfig = RetryConfig(
            resetRetriesOnProgress: true,
            minProgressBytes: 1024,
            maxTotalRetries: 10,
            firstRetryDelayMs: Int64.max / 2,
            maxRetryDelayMs: Int64.max,
            jitter: Double.nan
        )
        let task = makeTask(
            id: "retry-clamp-1",
            retries: 3,
            retriesRemaining: 2,
            options: TaskOptions(retryConfig: retryConfig)
        )
        let decision = RetryPolicy.evaluateRetry(
            task: task,
            durableBytes: 0,
            highWaterBytes: 0,
            totalRetriesUsed: 1
        )
        XCTAssertTrue(decision.willRetry)
        XCTAssertTrue(decision.delaySeconds.isFinite)
        XCTAssertGreaterThanOrEqual(decision.delaySeconds, 1.0)
        XCTAssertLessThanOrEqual(decision.delaySeconds, 86_400.0)
    }

    func testRecoverOrphanedReadyDependentsLaunchesZeroEdgeRow() async {
        let depTask = makeTask(id: "orphan-ready-1")
        let nowMs: Int64 = 15_000
        taskStore.upsertTask(
            StoredTaskRow(
                taskId: depTask.taskId,
                group: depTask.group,
                host: "example.com",
                taskType: depTask.taskType,
                priority: depTask.priority,
                creationTime: depTask.creationTime,
                state: .dependent,
                generation: 1,
                taskJson: jsonStringFor(task: depTask)!,
                depRequiresStatus: TaskStatus.complete.rawValue,
                depMatchedAny: false,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
        )

        await coordinator.recoverOrphanedReadyDependents()
        XCTAssertEqual(dispatcher.dispatchedCalls.map { $0.task.taskId }, ["orphan-ready-1"])
        XCTAssertEqual(taskStore.getTask(taskId: depTask.taskId)?.state, .running)
    }
}
