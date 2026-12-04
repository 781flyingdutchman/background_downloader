//
//  Notifications.swift
//  background_downloader
//
//  Created on 3/19/23.
//

import Foundation
import UIKit
import os.log


/// NotificationContents
struct NotificationContents : Encodable {
    let title: String
    let body: String
    
    init(json: [String:Any]) {
        title = json["title"] as? String ?? ""
        body = json["body"] as? String ?? ""
    }
}

extension NotificationContents: Decodable {
    private enum CodingKeys: String, CodingKey {
        case title, body
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
    }
}

struct NotificationConfig : Encodable {
    let running: NotificationContents?
    let complete: NotificationContents?
    let error: NotificationContents?
    let paused: NotificationContents?
    let canceled: NotificationContents?
    let progressBar: Bool
    let tapOpensFile: Bool
    let groupNotificationId: String
}

extension NotificationConfig: Decodable {
    private enum CodingKeys: String, CodingKey {
        case running, complete, error, paused, canceled, progressBar, tapOpensFile, groupNotificationId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        running = try container.decodeIfPresent(NotificationContents.self, forKey: .running)
        complete = try container.decodeIfPresent(NotificationContents.self, forKey: .complete)
        error = try container.decodeIfPresent(NotificationContents.self, forKey: .error)
        paused = try container.decodeIfPresent(NotificationContents.self, forKey: .paused)
        canceled = try container.decodeIfPresent(NotificationContents.self, forKey: .canceled)
        progressBar = try container.decodeIfPresent(Bool.self, forKey: .progressBar) ?? false
        tapOpensFile = try container.decodeIfPresent(Bool.self, forKey: .tapOpensFile) ?? false
        groupNotificationId = try container.decodeIfPresent(String.self, forKey: .groupNotificationId) ?? ""
    }
}

enum NotificationType : Int {
    case running,
         complete,
         error,
         paused,
         canceled
}

/// Data and methods related to a notification for a group of tasks
actor GroupNotification {
    private static var registry: [String : GroupNotification] = [:]
    private static let registryLock = NSLock()

    /// Atomically gets (or creates and registers) the notification for this
    /// group. Serialised via a lock: this is called concurrently from
    /// [updateGroupNotification] for every task status update, and
    /// unsynchronised access to the shared dictionary corrupts it
    /// (EXC_BAD_ACCESS).
    static func groupNotification(named name: String, notificationConfig: NotificationConfig) -> GroupNotification {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[name] {
            return existing
        }
        let created = GroupNotification(name: name, notificationConfig: notificationConfig)
        registry[name] = created
        return created
    }

    /// Removes the notification for this group from the registry
    static func remove(named name: String) {
        registryLock.lock()
        defer { registryLock.unlock() }
        registry.removeValue(forKey: name)
    }

    let name: String
    let notificationConfig: NotificationConfig
    
    private var notifications: [Task : NotificationType]
    
    init(name: String, notificationConfig: NotificationConfig) {
        self.name = name
        self.notificationConfig = notificationConfig
        self.notifications = [:]
    }
    
    /// NotificationId derived from group name
    var notificationId: String {
        get {
            return "groupNotification:\(name)"
        }
    }
    
    /// Total number of notifications in this group
    var numTotal: Int {
        get {
            return notifications.count
        }
    }
    
    /// Progress expressed as [numFinished]/[numTotal], except
    /// return 2.0 if numTotal is 0, to suggest that progress
    /// is undetermined
    var progress: Double {
        get {
            if numTotal == 0 {
                return 2.0
            } else {
                return Double(numFinished) / Double(numTotal)
            }
        }
    }
    
    /// Number of "finished" notifications in this group.
    ///
    /// A "finished" notification is one that is not .running,
    /// so includes .complete, .error, .paused
    ///
    var numFinished: Int {
        get {
            return notifications.filter { (_, v) in v != NotificationType.running }.count
        }
    }
    
    /// Number of "failed" notifications in this group.
    ///
    /// A "failed" notification is one of type .error
    ///
    var numFailed: Int {
        get {
            return notifications.filter { (_, v) in v == NotificationType.error }.count
        }
    }
    
    /// True if all tasks finished, regardless of outcome
    var isFinished: Bool {
        get {
            return numFinished == numTotal
        }
    }
    
    ///
    /// Return true if this group has an error
    ///
    var hasError: Bool {
        get {
            return numFailed > 0
        }
    }
    
    /// Returns a Set of running tasks in this notificationGroup
    var runningTasks: Set<Task> {
        get {
            return Set(notifications.filter { (_, notificationType) in
                notificationType == NotificationType.running
            }.keys)
        }
    }
    
    /// Tuple representing this group's state. If this value
    /// does not change, the group state did not change.
    ///
    /// State is determined by the number of total, finished,
    /// and failed notifications
    private var groupState: (Int, Int, Int) {
        get {
            return (numTotal, numFinished, numFailed)
        }
    }
    
    /// Update a [task] and [notificationType] to this group,
    /// and return True if this led to change in [groupState]
    func update(task: Task, notificationType: NotificationType) -> Bool {
        guard notifications[task] != notificationType else {
            return false
        }
        let priorState = groupState
        notifications[task] = notificationType
        return priorState != groupState
    }
}


enum NotificationCategory : String, CaseIterable {
    case runningWithPause = "running_with_pause";
    case runningWithoutPause = "running_without_pause";
    case paused = "paused"
    case complete = "complete"
    case error = "error"
    case canceled = "canceled"
}

/// List of all category identifiers
let ourCategories = NotificationCategory.allCases.map { $0.rawValue }

/// Update notification for this [task], based on [notificationType] and [notificationConfig]
func updateNotification(task: Task, notificationType: NotificationType, notificationConfig: NotificationConfig?) {
    _Concurrency.Task { @MainActor in // run using concurrency on main thread
        if (await getPermissionStatus(for: .notifications)) != .granted {
            return
        }
        if !BDPlugin.haveregisteredNotificationCategories {
            registerNotificationCategories()
            BDPlugin.haveregisteredNotificationCategories = true
        }
        let notificationCenter = UNUserNotificationCenter.current()
        if notificationConfig?.groupNotificationId.isEmpty ?? true {
            // regular notification
            var notification: NotificationContents?
            switch notificationType {
            case .running:
                notification = notificationConfig?.running
            case .complete:
                notification = notificationConfig?.complete
            case .error:
                notification = notificationConfig?.error
            case .paused:
                notification = notificationConfig?.paused
            case .canceled:
                notification = notificationConfig?.canceled
            }
            if notification == nil {
                // remove a previous notification for this task (e.g. 'running'), as on Android
                notificationCenter.removeDeliveredNotifications(withIdentifiers: [task.taskId])
                return
            }
            let content = UNMutableNotificationContent()
            content.title = await replaceTokens(input: notification!.title, task: task)
            content.body = await replaceTokens(input: notification!.body, task: task)
            content.userInfo = [
                "task": jsonStringFor(task: task) ?? "",
                "notificationConfig": jsonStringFor(notificationConfig: notificationConfig!) ?? "",
                "notificationType": notificationType.rawValue
            ]
            addNotificationActions(task: task, notificationType: notificationType, content: content, notificationConfig: notificationConfig!)
            let request = UNNotificationRequest(identifier: task.taskId,
                                                content: content, trigger: nil)
            do {
                try await notificationCenter.add(request)
            } catch {
                os_log("Notification error %@", log: log, type: .info, error.localizedDescription)
            }
        } else {
            // group notification
            await updateGroupNotification(task: task, notificationType: notificationType, notificationConfig: notificationConfig!)
        }
    }
}


/**
 * Update notification for this [taskWorker] in group
 * [notificationGroupName] and type [notificationType].
 *
 * A group notification aggregates the state of all tasks in a group and
 * presents a notification based on that value
 */
func updateGroupNotification(
    task: Task,
    notificationType: NotificationType,
    notificationConfig: NotificationConfig
) async {
    let groupNotificationId = notificationConfig.groupNotificationId
    let groupNotification = GroupNotification.groupNotification(named: groupNotificationId, notificationConfig: notificationConfig)
    let stateChange = await groupNotification.update(task: task, notificationType: notificationType)
    if stateChange {
        // need to update the group notification
        let notificationCenter = UNUserNotificationCenter.current()
        let hasError = await groupNotification.hasError
        let isFinished = await groupNotification.isFinished
        var notification: NotificationContents?
        if isFinished {
            if hasError {
                notification = groupNotification.notificationConfig.error
            } else {
                notification = groupNotification.notificationConfig.complete
            }
        } else {
            notification = groupNotification.notificationConfig.running
        }
        let notificationId = await groupNotification.notificationId
        if let notification = notification {
            // need to show a notification
            let content = UNMutableNotificationContent()
            content.title = await replaceTokens(input: notification.title, task: task, progress: await groupNotification.progress, notificationGroup: groupNotification)
            content.body = await replaceTokens(input: notification.body, task: task, progress: await groupNotification.progress, notificationGroup: groupNotification)
            // check if the notification title or body have changed relative to what may
            // already be delivered, to avoid flashing notifications without change
            var shouldPost = isFinished
            if !shouldPost {
                let existingNotifications = await notificationCenter.deliveredNotifications()
                let previousNotification = existingNotifications.filter { 
                    $0.request.identifier == notificationId
                }
                shouldPost = previousNotification.isEmpty || previousNotification.first?.request.content.title != content.title || previousNotification.first?.request.content.body != content.body
            }
            if shouldPost
            {
                content.categoryIdentifier = !isFinished
                    ? NotificationCategory.runningWithoutPause.rawValue
                    : (hasError ? NotificationCategory.error.rawValue : NotificationCategory.complete.rawValue)
                let request = UNNotificationRequest(identifier: notificationId,
                                                    content: content, trigger: nil)
                do {
                    try await notificationCenter.add(request)
                } catch {
                    os_log("Notification error %@", log: log, type: .info, error.localizedDescription)
                }
            }
        } else {
            // remove notification
            notificationCenter.removeDeliveredNotifications(withIdentifiers: [notificationId])
        }
        if isFinished {
            // remove only if not re-activated within 5 seconds
            try? await _Concurrency.Task.sleep(nanoseconds: 5_000_000_000)
            if await groupNotification.isFinished {
                GroupNotification.remove(named: groupNotificationId)
            }
        }
    }
}


/// Register that [task] was enqueued, with [success] or failure
///
/// This is only relevant for tasks that are part of a group notification, so that the
/// 'numTotal' count is based on enqueued tasks, not on running tasks (which may be limited
/// by holdingQueue or OS restrictions).
/// [notificationConfigJsonString] is only used to detect if this task has a group notification
func registerEnqueue(task: Task, notificationConfigJsonString: String?, success: Bool) async {
    guard let notificationConfigJsonString = notificationConfigJsonString,
          let notificationConfig = notificationConfigFrom(jsonString: notificationConfigJsonString),
          !notificationConfig.groupNotificationId.isEmpty
    else { return }
    await updateGroupNotification(task: task, notificationType: success ? .running : .error, notificationConfig: notificationConfig)
}



/// Add action buttons to the notification
///
/// Which button(s) depends on the [notificationType]. Action buttons are defined when defining the notification categories
func addNotificationActions(task: Task, notificationType: NotificationType, content: UNMutableNotificationContent, notificationConfig: NotificationConfig) {
    BDPlugin.propertyLock.withLock( {
        switch notificationType {
        case .running:
            content.categoryIdentifier = BDPlugin.taskIdsThatCanResume.contains(task.taskId) && notificationConfig.paused != nil ? NotificationCategory.runningWithPause.rawValue : NotificationCategory.runningWithoutPause.rawValue
        case .paused:
            content.categoryIdentifier = NotificationCategory.paused.rawValue
        case .complete:
            content.categoryIdentifier = NotificationCategory.complete.rawValue
        case .error:
            content.categoryIdentifier = NotificationCategory.error.rawValue
        case .canceled:
            content.categoryIdentifier = NotificationCategory.canceled.rawValue
        }
    })
}

/// Returns the notificationType related to this [status]
func notificationTypeForTaskStatus(status: TaskStatus) -> NotificationType {
    switch status {
        case .enqueued, .running: return NotificationType.running
        case .complete: return NotificationType.complete
        case .paused: return NotificationType.paused
        case .canceled: return NotificationType.canceled
        default: return NotificationType.error
    }
}

private let notificationTokenRegEx = try! NSRegularExpression(
    pattern: "\\{(displayName|filename|metadata|progress|networkSpeed|timeRemaining|numFinished|numFailed|numTotal)\\}",
    options: .caseInsensitive
)

/// Replace special tokens such as {filename} and {metadata} with their respective values in a single pass
/// so untrusted {filename} values cannot trigger secondary expansion of {metadata} or regex template escapes.
func replaceTokens(input: String, task: Task, progress: Double? = nil, notificationGroup: GroupNotification? = nil) async -> String {
    let unpacked = unpack(packedString: task.filename)
    let safeFilename = unpacked.filename ?? task.filename
    let progressValue = progress == nil ? "" : "\(Int(progress! * 100))%"
    let numFinishedValue: String?
    let numFailedValue: String?
    let numTotalValue: String?
    if let group = notificationGroup {
        numFinishedValue = "\(await group.numFinished)"
        numFailedValue = "\(await group.numFailed)"
        numTotalValue = "\(await group.numTotal)"
    } else {
        numFinishedValue = nil
        numFailedValue = nil
        numTotalValue = nil
    }

    let nsRange = NSRange(input.startIndex..<input.endIndex, in: input)
    let matches = notificationTokenRegEx.matches(in: input, options: [], range: nsRange)
    if matches.isEmpty {
        return input
    }
    var result = ""
    var cursor = input.startIndex
    for match in matches {
        guard let fullRange = Range(match.range, in: input),
              let tokenRange = Range(match.range(at: 1), in: input)
        else {
            continue
        }
        result.append(contentsOf: input[cursor..<fullRange.lowerBound])
        let tokenName = input[tokenRange].lowercased()
        let replacement: String?
        switch tokenName {
        case "displayname":
            replacement = task.displayName
        case "filename":
            replacement = safeFilename
        case "metadata":
            replacement = task.metaData
        case "progress":
            replacement = progressValue
        case "networkspeed":
            replacement = "-- MB/s"
        case "timeremaining":
            replacement = "--:--"
        case "numfinished":
            replacement = numFinishedValue
        case "numfailed":
            replacement = numFailedValue
        case "numtotal":
            replacement = numTotalValue
        default:
            replacement = nil
        }
        result.append(replacement ?? String(input[fullRange]))
        cursor = fullRange.upperBound
    }
    result.append(contentsOf: input[cursor..<input.endIndex])
    return result
}

/// Registers notification categories and actions for the different notification types
func registerNotificationCategories() {
    // get values from shared preferences
    let defaults = UserDefaults.standard
    let localize = defaults.dictionary(forKey: BDPlugin.keyConfigLocalize)
    
    // define the actions
    let cancelAction = UNNotificationAction(identifier: "cancel_action",
                                            title: localize?["Cancel"] as? String ?? "Cancel",
                                            options: [])
    let cancelInactiveAction = UNNotificationAction(identifier: "cancel_inactive_action",
                                                    title: localize?["Cancel"] as? String ?? "Cancel",
                                                    options: [])
    let pauseAction = UNNotificationAction(identifier: "pause_action",
                                           title: localize?["Pause"] as? String ?? "Pause",
                                           options: [])
    let resumeAction = UNNotificationAction(identifier: "resume_action",
                                            title: localize?["Resume"] as? String ?? "Resume",
                                            options: [])
    // Define the notification categories using these actions
    let runningWithPauseCategory =
    UNNotificationCategory(identifier: NotificationCategory.runningWithPause.rawValue,
                           actions: [cancelAction, pauseAction],
                           intentIdentifiers: [],
                           hiddenPreviewsBodyPlaceholder: "",
                           options: .customDismissAction)
    let runningWithoutPauseCategory =
    UNNotificationCategory(identifier: NotificationCategory.runningWithoutPause.rawValue,
                           actions: [cancelAction],
                           intentIdentifiers: [],
                           hiddenPreviewsBodyPlaceholder: "",
                           options: .customDismissAction)
    let pausedCategory =
    UNNotificationCategory(identifier: NotificationCategory.paused.rawValue,
                           actions: [cancelInactiveAction, resumeAction],
                           intentIdentifiers: [],
                           hiddenPreviewsBodyPlaceholder: "",
                           options: .customDismissAction)
    let completeCategory =
    UNNotificationCategory(identifier: NotificationCategory.complete.rawValue,
                           actions: [],
                           intentIdentifiers: [],
                           hiddenPreviewsBodyPlaceholder: "",
                           options: .customDismissAction)
    let errorCategory =
    UNNotificationCategory(identifier: NotificationCategory.error.rawValue,
                           actions: [],
                           intentIdentifiers: [],
                           hiddenPreviewsBodyPlaceholder: "",
                           options: .customDismissAction)
    let canceledCategory =
    UNNotificationCategory(identifier: NotificationCategory.canceled.rawValue,
                           actions: [],
                           intentIdentifiers: [],
                           hiddenPreviewsBodyPlaceholder: "",
                           options: .customDismissAction)
    // Register the notification categories, preserving any registered by other plugins or the host app.
    let notificationCenter = UNUserNotificationCenter.current()
    let newCategories: Set<UNNotificationCategory> = [runningWithPauseCategory, runningWithoutPauseCategory, pausedCategory, completeCategory, errorCategory, canceledCategory]
    notificationCenter.getNotificationCategories { existingCategories in
        let preserved = existingCategories.filter { !ourCategories.contains($0.identifier) }
        notificationCenter.setNotificationCategories(preserved.union(newCategories))
    }
}

/// Returns a JSON string for this NotificationConfig, or nil
func jsonStringFor(notificationConfig: NotificationConfig) -> String? {
    let jsonEncoder = JSONEncoder()
    guard let jsonResultData = try? jsonEncoder.encode(notificationConfig)
    else {
        return nil
    }
    return String(data: jsonResultData, encoding: .utf8)
    
}

/// Returns a NotificationConfig from the supplied jsonString, or nil
func notificationConfigFrom(jsonString: String) -> NotificationConfig? {
    let decoder = JSONDecoder()
    let notificationConfig: NotificationConfig? = try? decoder.decode(NotificationConfig.self, from: (jsonString).data(using: .utf8)!)
    return notificationConfig
}
