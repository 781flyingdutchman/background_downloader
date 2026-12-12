//
//  GroupNotificationTests.swift
//  background_downloader_tests
//

import XCTest
@testable import background_downloader

class GroupNotificationTests: XCTestCase {

    private func createTask(
        taskId: String,
        url: String = "https://example.com/file",
        filename: String? = nil,
        retries: Int = 0,
        retriesRemaining: Int = 0
    ) -> Task {
        return Task(
            taskId: taskId,
            url: url,
            filename: filename ?? "file_\(taskId).txt",
            headers: [:],
            baseDirectory: BaseDirectory.applicationDocuments.rawValue,
            group: "testGroup",
            updates: Updates.statusChangeAndProgressUpdates.rawValue,
            retries: retries,
            retriesRemaining: retriesRemaining,
            displayName: "File \(taskId)",
            taskType: "DownloadTask"
        )
    }

    private func createNotificationConfig(
        groupNotificationId: String = "testGroup",
        running: NotificationContents? = nil,
        complete: NotificationContents? = nil,
        error: NotificationContents? = nil,
        paused: NotificationContents? = nil,
        canceled: NotificationContents? = nil,
        progressBar: Bool = true,
        tapOpensFile: Bool = false
    ) -> NotificationConfig {
        return NotificationConfig(
            running: running,
            complete: complete,
            error: error,
            paused: paused,
            canceled: canceled,
            progressBar: progressBar,
            tapOpensFile: tapOpensFile,
            groupNotificationId: groupNotificationId
        )
    }

    func testTaskEqualityAndHashingUsesTaskIdOnly() {
        let original = createTask(taskId: "task-1", url: "https://example.com/v1", filename: "?", retries: 2, retriesRemaining: 2)
        let retried = original.copyWith(retriesRemaining: 1)
        let renamed = original.copyWith(url: "https://example.com/v2", filename: "resolved.txt")
        let other = createTask(taskId: "task-2", url: "https://example.com/v1", filename: "?", retries: 2, retriesRemaining: 2)

        XCTAssertEqual(original, retried)
        XCTAssertEqual(original, renamed)
        XCTAssertEqual(original.hashValue, retried.hashValue)
        XCTAssertEqual(original.hashValue, renamed.hashValue)
        XCTAssertNotEqual(original, other)

        var taskSet: Set<Task> = [original]
        XCTAssertTrue(taskSet.contains(retried))
        XCTAssertTrue(taskSet.contains(renamed))
        XCTAssertFalse(taskSet.insert(retried).inserted)
        XCTAssertEqual(taskSet.count, 1)

        var map: [Task: NotificationType] = [original: .running]
        map[retried] = .complete
        XCTAssertEqual(map.count, 1)
        XCTAssertEqual(map[renamed], .complete)
    }

    func testGroupNotificationInitialState() async {
        let config = createNotificationConfig()
        let group = GroupNotification(name: "testGroup", notificationConfig: config)

        let name = await group.name
        let notificationId = await group.notificationId
        let numTotal = await group.numTotal
        let numFinished = await group.numFinished
        let numFailed = await group.numFailed
        let progress = await group.progress
        let isFinished = await group.isFinished
        let hasError = await group.hasError
        let runningTasks = await group.runningTasks

        XCTAssertEqual(name, "testGroup")
        XCTAssertEqual(notificationId, "groupNotification:testGroup")
        XCTAssertEqual(numTotal, 0)
        XCTAssertEqual(numFinished, 0)
        XCTAssertEqual(numFailed, 0)
        XCTAssertEqual(progress, 2.0, accuracy: 0.001)
        XCTAssertTrue(isFinished)
        XCTAssertFalse(hasError)
        XCTAssertTrue(runningTasks.isEmpty)
    }

    func testGroupNotificationTransitions() async {
        let config = createNotificationConfig()
        let group = GroupNotification(name: "testGroup", notificationConfig: config)
        let t1 = createTask(taskId: "1")
        let t2 = createTask(taskId: "2")

        // Enqueue t1 and t2 as running
        let update1 = await group.update(task: t1, notificationType: .running)
        XCTAssertTrue(update1)
        var numTotal = await group.numTotal
        var numFinished = await group.numFinished
        var isFinished = await group.isFinished
        var progress = await group.progress
        XCTAssertEqual(numTotal, 1)
        XCTAssertEqual(numFinished, 0)
        XCTAssertFalse(isFinished)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001)

        // Duplicate update returns false
        let duplicate = await group.update(task: t1, notificationType: .running)
        XCTAssertFalse(duplicate)

        let update2 = await group.update(task: t2, notificationType: .running)
        XCTAssertTrue(update2)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        isFinished = await group.isFinished
        XCTAssertEqual(numTotal, 2)
        XCTAssertEqual(numFinished, 0)
        XCTAssertFalse(isFinished)

        // Finish t1 as complete
        let finish1 = await group.update(task: t1, notificationType: .complete)
        XCTAssertTrue(finish1)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        progress = await group.progress
        isFinished = await group.isFinished
        let hasError = await group.hasError
        XCTAssertEqual(numTotal, 2)
        XCTAssertEqual(numFinished, 1)
        XCTAssertEqual(progress, 0.5, accuracy: 0.001)
        XCTAssertFalse(isFinished)
        XCTAssertFalse(hasError)

        // Finish t2 as canceled
        let finish2 = await group.update(task: t2, notificationType: .canceled)
        XCTAssertTrue(finish2)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        progress = await group.progress
        isFinished = await group.isFinished
        let runningTasks = await group.runningTasks
        XCTAssertEqual(numTotal, 2)
        XCTAssertEqual(numFinished, 2)
        XCTAssertEqual(progress, 1.0, accuracy: 0.001)
        XCTAssertTrue(isFinished)
        XCTAssertFalse(hasError)
        XCTAssertTrue(runningTasks.isEmpty)
    }

    func testGroupNotificationWithError() async {
        let config = createNotificationConfig()
        let group = GroupNotification(name: "testGroup", notificationConfig: config)
        let t1 = createTask(taskId: "1")
        let t2 = createTask(taskId: "2")

        _ = await group.update(task: t1, notificationType: .running)
        _ = await group.update(task: t2, notificationType: .running)

        // t1 finishes with error
        let err1 = await group.update(task: t1, notificationType: .error)
        XCTAssertTrue(err1)
        var numFailed = await group.numFailed
        var hasError = await group.hasError
        var isFinished = await group.isFinished
        XCTAssertEqual(numFailed, 1)
        XCTAssertTrue(hasError)
        XCTAssertFalse(isFinished)

        // t2 canceled
        let cancel2 = await group.update(task: t2, notificationType: .canceled)
        XCTAssertTrue(cancel2)
        let numFinished = await group.numFinished
        numFailed = await group.numFailed
        isFinished = await group.isFinished
        hasError = await group.hasError
        XCTAssertEqual(numFinished, 2)
        XCTAssertEqual(numFailed, 1)
        XCTAssertTrue(isFinished)
        XCTAssertTrue(hasError)
    }

    func testGroupNotificationRetryAndModifiedFieldsDoNotInflateTotals() async {
        let config = createNotificationConfig()
        let group = GroupNotification(name: "testGroup", notificationConfig: config)
        let t1 = createTask(taskId: "1", filename: "?", retries: 2, retriesRemaining: 2)

        let start1 = await group.update(task: t1, notificationType: .running)
        XCTAssertTrue(start1)
        var numTotal = await group.numTotal
        var numFinished = await group.numFinished
        XCTAssertEqual(numTotal, 1)
        XCTAssertEqual(numFinished, 0)

        // Retry decrements retriesRemaining -> same taskId, remains running without inflating numTotal
        let t1Retry = t1.copyWith(retriesRemaining: 1)
        let retry1 = await group.update(task: t1Retry, notificationType: .running)
        XCTAssertFalse(retry1)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        XCTAssertEqual(numTotal, 1)
        XCTAssertEqual(numFinished, 0)

        // Server-suggested filename updates filename -> completes without leaving stale "?" entry behind
        let t1Renamed = t1Retry.copyWith(filename: "resolved.txt")
        let finish1 = await group.update(task: t1Renamed, notificationType: .complete)
        XCTAssertTrue(finish1)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        var isFinished = await group.isFinished
        var hasError = await group.hasError
        XCTAssertEqual(numTotal, 1)
        XCTAssertEqual(numFinished, 1)
        XCTAssertTrue(isFinished)
        XCTAssertFalse(hasError)

        // Re-enqueue a failed task with a fresh presigned URL -> clears error and completes
        let t2 = createTask(taskId: "2", url: "https://example.com/old-url")
        let start2 = await group.update(task: t2, notificationType: .running)
        let fail2 = await group.update(task: t2, notificationType: .error)
        XCTAssertTrue(start2)
        XCTAssertTrue(fail2)
        hasError = await group.hasError
        XCTAssertTrue(hasError)

        let t2Fresh = t2.copyWith(url: "https://example.com/fresh-url")
        let reEnqueue2 = await group.update(task: t2Fresh, notificationType: .running)
        XCTAssertTrue(reEnqueue2)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        var numFailed = await group.numFailed
        hasError = await group.hasError
        isFinished = await group.isFinished
        XCTAssertEqual(numTotal, 2)
        XCTAssertEqual(numFinished, 1)
        XCTAssertEqual(numFailed, 0)
        XCTAssertFalse(hasError)
        XCTAssertFalse(isFinished)

        let finish2 = await group.update(task: t2Fresh, notificationType: .complete)
        XCTAssertTrue(finish2)
        numTotal = await group.numTotal
        numFinished = await group.numFinished
        numFailed = await group.numFailed
        hasError = await group.hasError
        isFinished = await group.isFinished
        XCTAssertEqual(numTotal, 2)
        XCTAssertEqual(numFinished, 2)
        XCTAssertEqual(numFailed, 0)
        XCTAssertFalse(hasError)
        XCTAssertTrue(isFinished)
    }

    func testGroupNotificationDirectFailureStateChangeDetected() async {
        let config = createNotificationConfig()
        let group = GroupNotification(name: "testGroup", notificationConfig: config)
        let t1 = createTask(taskId: "1")

        let start1 = await group.update(task: t1, notificationType: .running)
        let err1 = await group.update(task: t1, notificationType: .error)
        XCTAssertTrue(start1)
        XCTAssertTrue(err1)
        var numFailed = await group.numFailed
        var hasError = await group.hasError
        XCTAssertEqual(numFailed, 1)
        XCTAssertTrue(hasError)

        // Direct transition from .error -> .complete changes numFailed even though numTotal/numFinished are unchanged
        let complete1 = await group.update(task: t1, notificationType: .complete)
        XCTAssertTrue(complete1)
        let numTotal = await group.numTotal
        let numFinished = await group.numFinished
        numFailed = await group.numFailed
        hasError = await group.hasError
        XCTAssertEqual(numTotal, 1)
        XCTAssertEqual(numFinished, 1)
        XCTAssertEqual(numFailed, 0)
        XCTAssertFalse(hasError)
    }

    func testNotificationConfigContentsForAllTypes() {
        let running = NotificationContents(json: ["title": "Run", "body": "Running"])
        let complete = NotificationContents(json: ["title": "Done", "body": "Complete"])
        let error = NotificationContents(json: ["title": "Err", "body": "Error"])
        let paused = NotificationContents(json: ["title": "Pause", "body": "Paused"])
        let canceled = NotificationContents(json: ["title": "Cancel", "body": "Canceled"])
        let config = createNotificationConfig(
            running: running,
            complete: complete,
            error: error,
            paused: paused,
            canceled: canceled
        )

        XCTAssertEqual(config.contents(for: .running)?.title, "Run")
        XCTAssertEqual(config.contents(for: .complete)?.title, "Done")
        XCTAssertEqual(config.contents(for: .error)?.title, "Err")
        XCTAssertEqual(config.contents(for: .paused)?.title, "Pause")
        XCTAssertEqual(config.contents(for: .canceled)?.title, "Cancel")
    }

    func testGroupNotificationRegistryExistingAndRaceSafeRemove() {
        let groupName = "phase4_race_safe_\(UUID().uuidString)"
        let config = createNotificationConfig(groupNotificationId: groupName)

        XCTAssertNil(GroupNotification.existing(named: groupName))
        let first = GroupNotification.groupNotification(named: groupName, notificationConfig: config)
        XCTAssertTrue(GroupNotification.existing(named: groupName) === first)

        let replacement = GroupNotification(name: groupName, notificationConfig: config)
        // Should not remove `first` because `ifSame` does not match `first`
        GroupNotification.remove(named: groupName, ifSame: replacement)
        XCTAssertTrue(GroupNotification.existing(named: groupName) === first)

        GroupNotification.remove(named: groupName, ifSame: first)
        XCTAssertNil(GroupNotification.existing(named: groupName))
    }

    func testRegisterEnqueueFailureDoesNotBlockForFiveSeconds() async {
        let groupName = "phase4_nonblocking_\(UUID().uuidString)"
        let config = createNotificationConfig(
            groupNotificationId: groupName,
            running: NotificationContents(json: ["title": "Downloading", "body": "{numFinished}/{numTotal}"])
        )
        let configData = try! JSONEncoder().encode(config)
        let configJson = String(data: configData, encoding: .utf8)!
        let task = createTask(taskId: "nonblocking-task-1")

        let start = Date()
        await registerEnqueue(task: task, notificationConfigJsonString: configJson, success: false)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0)

        GroupNotification.remove(named: groupName)
    }
}
