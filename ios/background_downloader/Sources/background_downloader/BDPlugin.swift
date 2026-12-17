import Flutter
import UIKit
import BackgroundTasks
import os.log
import MobileCoreServices

let log = OSLog.init(subsystem: "BackgroundDownloader", category: "Downloader")

/// Main Downloader plugin object, handles incoming methodCalls
public class BDPlugin: NSObject, FlutterPlugin, UNUserNotificationCenterDelegate {
    
    static let instance = BDPlugin()
    
    private static var _defaultResourceTimeout = 4 * 60 * 60.0 // in seconds
    public static var defaultResourceTimeout: Double {
        get { propertyLock.withLock { _defaultResourceTimeout } }
        set { propertyLock.withLock { _defaultResourceTimeout = newValue } }
    }
    private static var _defaultRequestTimeout = 60.0 // in seconds
    public static var defaultRequestTimeout: Double {
        get { propertyLock.withLock { _defaultRequestTimeout } }
        set { propertyLock.withLock { _defaultRequestTimeout = newValue } }
    }
    public static var keyResumeDataMap = "com.bbflight.background_downloader.resumeDataMap.v2"
    public static var keyStatusUpdateMap = "com.bbflight.background_downloader.statusUpdateMap.v2"
    public static var keyProgressUpdateMap = "com.bbflight.background_downloader.progressUpdateMap.v2"
    public static var keyConfigLocalize = "com.bbflight.background_downloader.config.localize"
    public static var keyConfigResourceTimeout = "com.bbflight.background_downloader.config.resourceTimeout"
    public static var keyConfigRequestTimeout = "com.bbflight.background_downloader.config.requestTimeout"
    public static var keyConfigProxyAdress = "com.bbflight.background_downloader.config.proxyAddress"
    public static var keyConfigProxyPort = "com.bbflight.background_downloader.config.proxyPort"
    public static var keyConfigCheckAvailableSpace = "com.bbflight.background_downloader.config.checkAvailableSpace"
    public static var keyConfigExcludeFromCloudBackup = "com.bbflight.background_downloader.config.excludeFromCloudBackup"
    public static var keyConfigSkipExistingFiles = "com.bbflight.background_downloader.config.skipExistingFiles"
    public static var keyConfigHoldingQueueActive = "com.bbflight.background_downloader.config.holdingQueue.active"
    public static var keyConfigHoldingQueueMaxConcurrent = "com.bbflight.background_downloader.config.holdingQueue.maxConcurrent"
    public static var keyConfigHoldingQueueMaxConcurrentByHost = "com.bbflight.background_downloader.config.holdingQueue.maxConcurrentByHost"
    public static var keyConfigHoldingQueueMaxConcurrentByGroup = "com.bbflight.background_downloader.config.holdingQueue.maxConcurrentByGroup"
    public static var keyRequireWiFi = "com.bbflight.background_downloader.requireWiFi"
    public static var keyTempUploadFilesMap = "com.bbflight.background_downloader.tempUploadFilesMap"
    public static var keyCallbackDispatcherRawHandle = "com.bbflight.background_downloader.callbackDispatcherRawHandle"
    public static var keyLogicalTaskHandlers = "com.bbflight.background_downloader.logicalTaskHandlers"
    private static var _forceFailPostOnBackgroundChannel = false
    public static var forceFailPostOnBackgroundChannel: Bool {
        get { propertyLock.withLock { _forceFailPostOnBackgroundChannel } }
        set { propertyLock.withLock { _forceFailPostOnBackgroundChannel = newValue } }
    }

    private static var _haveregisteredNotificationCategories = false
    static var haveregisteredNotificationCategories: Bool {
        get { propertyLock.withLock { _haveregisteredNotificationCategories } }
        set { propertyLock.withLock { _haveregisteredNotificationCategories = newValue } }
    }
    private static var _requireWiFi = RequireWiFi.asSetByTask // global setting
    static var requireWiFi: RequireWiFi {
        get { propertyLock.withLock { _requireWiFi } }
        set { propertyLock.withLock { _requireWiFi = newValue } }
    }

    func deleteChunkFilesIfParallel(task: Task, resumeData: ResumeData?) {
        guard isParallelDownloadTask(task: task),
              let data = resumeData?.data.data(using: .utf8),
              let chunks = try? JSONDecoder().decode([Chunk].self, from: data) else {
            return
        }
        let fileManager = FileManager.default
        for chunk in chunks {
            TaskCoordinator.shared.deleteResumeDataSync(taskId: chunk.task.taskId)
            if let chunkPath = getFilePath(for: chunk.task), fileManager.fileExists(atPath: chunkPath) {
                try? fileManager.removeItem(atPath: chunkPath)
            }
        }
    }

    static var propertyLock: NSLock = NSLock() // used to synchronize access to static properties

    static func registerTempUploadFile(taskId: String, url: URL) {
        TaskCoordinator.shared.updateTempFilePath(taskId: taskId, path: url.path)
    }

    static func removeTempUploadFile(taskId: String) {
        TaskCoordinator.shared.removeTempUploadFile(taskId: taskId)
    }
    
    private static var _backgroundChannel: FlutterMethodChannel? // for native <-> plugin comms
    public static var backgroundChannel: FlutterMethodChannel? {
        get { propertyLock.withLock { _backgroundChannel } }
        set { propertyLock.withLock { _backgroundChannel = newValue } }
    }
    private static var _callbackChannel: FlutterMethodChannel? // for native to trigger task callbacks
    public static var callbackChannel: FlutterMethodChannel? {
        get { propertyLock.withLock { _callbackChannel } }
        set { propertyLock.withLock { _callbackChannel = newValue } }
    }
    private static var primaryMessengerId: ObjectIdentifier?
    public static var flutterPluginRegistrantCallback: FlutterPluginRegistrantCallback?
    static var isRegisteringHeadlessCallbackEngine = false

    /// Optional closure called on task status changes.
    /// Set in native iOS code (e.g. AppDelegate) for advanced use cases like Live Activities or Widgets.
    public static var onNativeTaskStatusChange: ((Task, TaskStatusUpdate) -> Void)?

    /// Optional closure called on task progress updates.
    /// Set in native iOS code (e.g. AppDelegate) for advanced use cases like Live Activity progress bars.
    public static var onNativeTaskProgressChange: ((Task, Double) -> Void)?
    
    public static func register(with registrar: FlutterPluginRegistrar) {
        if isRegisteringHeadlessCallbackEngine {
            os_log("Skipping BDPlugin.register for headless callback engine", log: log, type: .debug)
            return
        }
        let channel = FlutterMethodChannel(name: "com.bbflight.background_downloader", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: channel)
        let callbackChannel = FlutterMethodChannel(name: "com.bbflight.background_downloader.callbacks", binaryMessenger: registrar.messenger())
        registrar.addApplicationDelegate(instance)
        let messengerId = ObjectIdentifier(registrar.messenger())
        let isPrimary = propertyLock.withLock {
            if _backgroundChannel == nil {
                _backgroundChannel = FlutterMethodChannel(name: "com.bbflight.background_downloader.background", binaryMessenger: registrar.messenger())
                BDPlugin._callbackChannel = callbackChannel
                BDPlugin.primaryMessengerId = messengerId
                return true
            }
            return false
        }
        if isPrimary {
            registrar.publish(instance)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    CallbackManager.shared.registerMainChannel(callbackChannel)
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        CallbackManager.shared.registerMainChannel(callbackChannel)
                    }
                }
            }
        }
        UriUtilsMethodCallHelper.register(with: registrar) // not a real plugin, but has a methodCallHandler
        requireWiFi = RequireWiFi(rawValue: UserDefaults.standard.integer(forKey: BDPlugin.keyRequireWiFi))!
        _ = TaskStore.shared
        _ = TaskCoordinator.shared
        if isPrimary {
            _Concurrency.Task {
                await TaskCoordinator.shared.recoverOrphanedReadyDependents()
            }
        }
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        let messengerId = ObjectIdentifier(registrar.messenger())
        let shouldUnregister = BDPlugin.propertyLock.withLock {
            if BDPlugin.primaryMessengerId == messengerId {
                BDPlugin._backgroundChannel = nil
                BDPlugin._callbackChannel = nil
                BDPlugin.primaryMessengerId = nil
                return true
            }
            return false
        }
        if shouldUnregister {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    CallbackManager.shared.unregisterMainChannel()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        CallbackManager.shared.unregisterMainChannel()
                    }
                }
            }
        }
    }
    
    @objc
    public static func setPluginRegistrantCallback(_ callback: @escaping FlutterPluginRegistrantCallback) {
        flutterPluginRegistrantCallback = callback
    }
    
    
    /// Handler for Flutter plugin method channel calls
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        _Concurrency.Task { @MainActor () -> Void in
            // to allow async/await
            switch call.method {
            case "reset":
                await methodReset(call: call, result: result)
            case "enqueue":
                await methodEnqueue(call: call, result: result)
            case "enqueueAll":
                methodEnqueueAll(call: call, result: result)
            case "resume":
                await methodResume(call: call, result: result)
            case "taskCanResume":
                await methodTaskCanResume(call: call, result: result)
            case "pausedTasks":
                methodPausedTasks(call: call, result: result)
            case "getResumeData":
                methodGetResumeData(call: call, result: result)
            case "setResumeData":
                methodSetResumeData(call: call, result: result)
            case "removeResumeData":
                methodRemoveResumeData(call: call, result: result)
            case "allTasks":
                await methodAllTasks(call: call, result: result)
            case "cancelTasksWithIds":
                await methodCancelTasksWithIds(call: call, result: result)
            case "taskForId":
                await methodTaskForId(call: call, result: result)
            case "pause":
                await methodPause(call: call, result: result)
            case "pauseAll":
                await methodPauseAll(call: call, result: result)
            case "updateNotification":
                methodUpdateNotification(call: call, result: result)
            case "moveToSharedStorage":
                await methodMoveToSharedStorage(call: call, result: result)
            case "pathInSharedStorage":
                await methodPathInSharedStorage(call: call, result: result)
            case "openFile":
                methodOpenFile(call: call, result: result)
            case "requireWiFi":
                methodRequireWiFi(call: call, result: result)
            case "getRequireWiFiSetting":
                methodGetRequireWiFiSetting(result: result)
                /// Native task_records SQLite backing for Dart Database / NativePersistentStorage
            case "taskRecordStore":
                methodTaskRecordStore(call: call, result: result)
            case "taskRecordGet":
                methodTaskRecordGet(call: call, result: result)
            case "taskRecordGetAll":
                methodTaskRecordGetAll(call: call, result: result)
            case "taskRecordDelete":
                methodTaskRecordDelete(call: call, result: result)
            case "taskRecordVersion":
                methodTaskRecordVersion(result: result)
            case "taskRecordSetMigrated":
                methodTaskRecordSetMigrated(call: call, result: result)
                /// internal use
            case "popStatusUpdates":
                await methodPopStatusUpdates(result: result)
            case "popProgressUpdates":
                await methodPopProgressUpdates(result: result)
            case "registerCallbackDispatcher":
                methodRegisterCallbackDispatcher(call: call, result: result)
            case "registerLogicalTaskHandler":
                methodRegisterLogicalTaskHandler(call: call, result: result)
            case "unregisterLogicalTaskHandler":
                methodUnregisterLogicalTaskHandler(call: call, result: result)
                /// Permissions
            case "permissionStatus":
                await methodPermissionStatus(call: call, result: result)
            case "requestPermission":
                await methodRequestPermission(call: call, result: result)
                /// configuration
            case "configLocalize":
                storeInUserDefaults(key: BDPlugin.keyConfigLocalize, value: call.arguments, result: result)
            case "configResourceTimeout":
                storeInUserDefaults(key: BDPlugin.keyConfigResourceTimeout, value: call.arguments, result: result)
            case "configRequestTimeout":
                storeInUserDefaults(key: BDPlugin.keyConfigRequestTimeout, value: call.arguments, result: result)
            case "configProxyAddress":
                storeInUserDefaults(key: BDPlugin.keyConfigProxyAdress, value: call.arguments, result: result)
            case "configProxyPort":
                storeInUserDefaults(key: BDPlugin.keyConfigProxyPort, value: call.arguments, result: result)
            case "configCheckAvailableSpace":
                storeInUserDefaults(key: BDPlugin.keyConfigCheckAvailableSpace, value: call.arguments, result: result)
            case "configHoldingQueue":
                await methodConfigHoldingQueue(call: call, result: result)
            case "configExcludeFromCloudBackup":
                storeInUserDefaults(key: BDPlugin.keyConfigExcludeFromCloudBackup, value: call.arguments, result: result)
            case "configSkipExistingFiles":
                storeInUserDefaults(key: BDPlugin.keyConfigSkipExistingFiles, value: call.arguments as? Int, result: result)
            case "platformVersion":
                result(UIDevice.current.systemVersion)
            case "forceFailPostOnBackgroundChannel",
                 "testSuggestedFilename",
                 "testActiveNotifications",
                 "testCancelAllNotifications":
                #if DEBUG
                switch call.method {
                case "forceFailPostOnBackgroundChannel":
                    methodForceFailPostOnBackgroundChannel(call: call, result: result)
                case "testSuggestedFilename":
                    methodTestSuggestedFilename(call: call, result: result)
                case "testActiveNotifications":
                    await methodTestActiveNotifications(result: result)
                case "testCancelAllNotifications":
                    methodTestCancelAllNotifications(result: result)
                default:
                    result(FlutterMethodNotImplemented)
                }
                #else
                result(FlutterMethodNotImplemented)
                #endif
            default:
                os_log("Invalid method: %@", log: log, type: .error, call.method)
                result(FlutterMethodNotImplemented)
            }
        }
    }
    
    /// Enqueues one task
    ///
    /// Returns true if successful
    private func methodEnqueue(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let args = call.arguments as! [Any]
        let taskJsonString = args[0] as! String
        let notificationConfigJsonString = args[1] as? String
        let isResume = args.count == 5
        let resumeDataAsBase64String = isResume
        ? args[2] as? String ?? ""
        : ""
        guard let decodedTask = taskFrom(jsonString: taskJsonString) else {
            os_log("Could not decode %@ to Task", log: log, taskJsonString)
            postResult(result: result, value: false)
            return
        }
        let ok = await TaskCoordinator.shared.enqueue(
            taskJsonString: taskJsonString,
            decodedTask: decodedTask,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: resumeDataAsBase64String,
            isResume: isResume
        )
        postResult(result: result, value: ok)
    }

    /// Resumes a paused or failed resumable task from native TaskStore
    private func methodResume(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let args = call.arguments as? [Any],
              let taskJsonString = args.first as? String,
              let task = taskFrom(jsonString: taskJsonString) else {
            postResult(result: result, value: false)
            return
        }
        let notificationConfigJsonString = args.count > 1 ? args[1] as? String : nil
        let ok = await TaskCoordinator.shared.resume(
            task: task,
            taskJsonString: taskJsonString,
            notificationConfigJsonString: notificationConfigJsonString
        )
        postResult(result: result, value: ok)
    }

    private func methodTaskCanResume(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let taskJsonString = call.arguments as? String,
              let task = taskFrom(jsonString: taskJsonString) else {
            postResult(result: result, value: false)
            return
        }
        let canResume = await TaskCoordinator.shared.taskCanResume(task: task)
        postResult(result: result, value: canResume)
    }

    private func methodPausedTasks(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let group = call.arguments as? String
        let jsonStrings = TaskCoordinator.shared.pausedTasksJsonStrings(group: group)
        result(jsonStrings)
    }

    private func methodGetResumeData(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let taskId = call.arguments as? String,
              let resumeData = TaskCoordinator.shared.getResumeData(taskId: taskId),
              let encoded = try? JSONEncoder().encode(resumeData),
              let jsonString = String(data: encoded, encoding: .utf8) else {
            result(nil)
            return
        }
        result(jsonString)
    }

    private func methodSetResumeData(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let raw = call.arguments as? String,
              let data = raw.data(using: .utf8),
              let resumeData = try? JSONDecoder().decode(ResumeData.self, from: data) else {
            result(false)
            return
        }
        TaskCoordinator.shared.saveResumeData(resumeData)
        result(true)
    }

    private func methodRemoveResumeData(call: FlutterMethodCall, result: @escaping FlutterResult) {
        TaskCoordinator.shared.deleteResumeDataSync(taskId: call.arguments as? String)
        result(nil)
    }
    
    /// Enqueues a list of tasks
    ///
    /// Returns a list of equal length of booleans indicating whether each individual enqueue succeeded
    private func methodEnqueueAll(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [Any],
              let taskListJsonString = args[0] as? String,
              let notificationConfigListJsonString = args[1] as? String,
              let tasks = try? JSONDecoder().decode([Task].self, from: taskListJsonString.data(using: .utf8)!),
              let notificationConfigs = try? JSONDecoder().decode([NotificationConfig?].self, from: notificationConfigListJsonString.data(using: .utf8)!) else {
            os_log("Invalid arguments to enqueueAll: %@", log: log, String(describing: call.arguments))
            postResult(result: result, value: [])
            return
        }
        let rawTaskDicts = (try? JSONSerialization.jsonObject(with: taskListJsonString.data(using: .utf8)!)) as? [[String: Any]]
        _Concurrency.Task.detached { // Run the loop off the main thread
            var results: [Bool] = []
            for (index, task) in tasks.enumerated() {
                let notificationConfig = notificationConfigs.indices.contains(index) ? notificationConfigs[index] : nil
                let notificationConfigJsonString = notificationConfig != nil ? try? String(data: JSONEncoder().encode(notificationConfig), encoding: .utf8) : nil
                let rawJson: String?
                if isLogicalTask(task: task),
                   let rawTaskDicts,
                   rawTaskDicts.indices.contains(index),
                   let data = try? JSONSerialization.data(withJSONObject: rawTaskDicts[index]),
                   let str = String(data: data, encoding: .utf8) {
                    rawJson = str
                } else {
                    rawJson = jsonStringFor(task: task)
                }
                guard let taskJsonString = rawJson else {
                    os_log("Failed to serialize taskId %@", log: log, task.taskId)
                    results.append(false)
                    continue
                }
                let ok = await TaskCoordinator.shared.enqueue(
                    taskJsonString: taskJsonString,
                    decodedTask: task,
                    notificationConfigJsonString: notificationConfigJsonString,
                    resumeDataAsBase64String: "",
                    isResume: false
                )
                results.append(ok)
            }
            let finalResults = results
            await MainActor.run {
                postResult(result: result, value: finalResults)
            }
        }
    }
    
    
    /// Resets the downloadworker by cancelling all ongoing download tasks
    ///
    /// Returns the number of tasks canceled
    private func methodReset(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let group = call.arguments as! String
        let counter = await TaskCoordinator.shared.reset(group: group)
        result(counter)
    }
    
    /// Returns a list with all tasks in progress, as a list of JSON strings, optionally filtered by [group]
    private func methodAllTasks(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let group: String?
        let includeWaitingToRetry: Bool
        if let args = call.arguments as? [Any] {
            group = args.first as? String
            includeWaitingToRetry = args.count > 1 ? (args[1] as? Bool ?? true) : true
        } else {
            group = call.arguments as? String
            includeWaitingToRetry = true
        }
        let tasksAsListOfJsonStrings = await TaskCoordinator.shared.allTasksJsonStrings(
            group: group,
            includeWaitingToRetry: includeWaitingToRetry
        )
        result(tasksAsListOfJsonStrings)
    }
    
    /// Cancels ongoing or paused tasks whose taskId is in the list provided with this call
    ///
    /// Returns true if all cancellations were successful
    private func methodCancelTasksWithIds(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let taskIds = call.arguments as! [String]
        let ok = await cancelTasksNatively(taskIds: taskIds)
        result(ok)
    }

    func cancelTasksNatively(taskIds: [String]) async -> Bool {
        return await TaskCoordinator.shared.cancel(taskIds: taskIds)
    }
    
    /// Returns Task for this taskId, or nil
    private func methodTaskForId(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let taskId = call.arguments as! String
        let json = await TaskCoordinator.shared.taskJsonString(forId: taskId)
        result(json)
    }
    
    /// Pauses Task for this taskId. Returns true of pause likely successful, false otherwise
    ///
    /// If pause is not successful, task will be canceled (attempted)
    private func methodPause(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let taskId = call.arguments as! String
        let pauseResult = await pauseSingleTask(taskId: taskId)
        result(pauseResult)
    }
    
    /// Pauses a list of tasks.  Uses the same approach as methodEnqueueAll
    ///
    /// Returns a list of equal length of booleans indicating whether each individual pause succeeded
    private func methodPauseAll(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let taskIds = call.arguments as? [String] else {
            result(FlutterError(code: "INVALID_ARGUMENT", message: "Expected a list of task IDs", details: nil))
            return
        }
        
        _Concurrency.Task.detached { // Run off the main thread
            var results: [Bool] = []
            for taskId in taskIds {
                let pauseResult = await self.pauseSingleTask(taskId: taskId)
                results.append(pauseResult)
            }
            
            let finalResults = results
            await MainActor.run { // Send results back to the main thread
                result(finalResults)
            }
        }
    }
    
    /// Attempts to pause a single task.
    func pauseSingleTask(taskId: String) async -> Bool {
        return await TaskCoordinator.shared.pause(taskId: taskId)
    }
    
    /// Update the notification for this task
    /// Args are:
    /// - task
    /// - notificationConfig - cannot be null
    /// - taskStatus as ordinal in TaskStatus enum. If null, delete the notification
    private func methodUpdateNotification(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as! [Any]
        let taskJsonString = args[0] as! String
        let notificationConfigJsonString = args[1] as! String
        let taskStatusOrdinal = args[2] as? Int
        guard let task = taskFrom(jsonString: taskJsonString),
              let notificationConfig = notificationConfigFrom(jsonString: notificationConfigJsonString)
        else {
            os_log("Cannot decode Task or NotificationConfig", log: log)
            result(nil)
            return
        }
        let status = taskStatusOrdinal.flatMap { TaskStatus(rawValue: $0) }
        if status == nil || isFinalState(status: status!) {
            _ = TaskStore.shared.deleteTask(taskId: task.taskId)
            TaskCoordinator.shared.deleteResumeDataSync(taskId: task.taskId)
        }
        if let status = status {
            let notificationType = notificationTypeForTaskStatus(status: status)
            updateNotification(task: task, notificationType: notificationType, notificationConfig: notificationConfig)
        } else {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [task.taskId])
        }
        result(nil)
    }
    
    
    /// Returns a JSON String of a map of status updates, keyed by taskId, that has been stored
    /// locally because they could not be delivered to the Dart side.
    /// Local storage of this map is then cleared
    private func methodPopStatusUpdates(result: @escaping FlutterResult) async {
        await popUndeliveredEvents(eventType: TaskStoreConstants.eventTypeStatus, result: result)
    }
    
    /// Returns a JSON String of a map of progress updates, keyed by taskId, that has been stored
    /// locally because they could not be delivered to the Dart side.
    /// Local storage of this map is then cleared
    private func methodPopProgressUpdates(result: @escaping FlutterResult) async {
        await popUndeliveredEvents(eventType: TaskStoreConstants.eventTypeProgress, result: result)
    }
    
    /// Flushes `EventOutbox`, then pops and returns locally stored map for [eventType] as a JSON String.
    private func popUndeliveredEvents(eventType: String, result: @escaping FlutterResult) async {
        await EventOutbox.shared.flush()
        let map = TaskStore.shared.popAllUndeliveredEvents(eventType: eventType)
        guard !map.isEmpty,
              let jsonData = try? JSONSerialization.data(withJSONObject: map),
              let jsonString = String(data: jsonData, encoding: .utf8)
        else {
            result("{}")
            return
        }
        result(jsonString)
    }
    
    /// Moves a file represented by the first argument to a SharedStorage destination
    ///
    /// Results in the new filePath (or Uri, if asUriString is true) if successful, or nil
    private func methodMoveToSharedStorage(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let args = call.arguments as! [Any]
        guard
            let filePath = args[0] as? String,
            let destination = SharedStorage.init(rawValue: args[1] as? Int ?? 0),
            let directory = args[2] as? String,
            let asUriString = args[4] as? Bool
        else {
            result(nil)
            return
        }
        result(await moveToSharedStorage(filePathOrUriString: filePath, destination: destination, directory: directory, asUriString: asUriString))
    }
    
    /// Results path in SharedStorage (or Uri, if asUriString is true) if successful, or nil
    private func methodPathInSharedStorage(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let args = call.arguments as! [Any]
        guard
            let filePath = args[0] as? String,
            let destination = SharedStorage(rawValue: args[1] as? Int ?? 0),
            let directory = args[2] as? String,
            let asUriString = args[3] as? Bool
        else {
            result(nil)
            return
        }
        result(await pathInSharedStorage(filePath: filePath, destination: destination, directory: directory, asUriString: asUriString))
    }
    
    
    /// Opens to file represented by the Task or filePath using iOS standard
    ///
    /// Results in true if successful
    private func methodOpenFile(call: FlutterMethodCall, result: @escaping FlutterResult) {
        var success = false
        defer {
            result(success)
        }
        guard let args = call.arguments as? [Any?], args.count >= 3 else {
            return
        }
        let taskJsonMapString = args[0] as? String
        var filePath = args[1] as? String
        var securityScopedUrl: URL? = nil
        if filePath == nil {
            guard let taskJsonMapString,
                  let task = taskFrom(jsonString: taskJsonMapString) else {
                return
            }
            if isUriTask(task: task) {
                let unpacked = unpack(packedString: task.filename)
                if let uri = unpacked.uri {
                    let resolvedFileUrl = decodeToFileUrl(uri: uri)
                    if let directoryUri = uriFromStringValue(maybePacked: task.directory) {
                        guard let resolvedDirUrl = decodeToFileUrl(uri: directoryUri),
                              let resolvedFileUrl = resolvedFileUrl,
                              isFileURL(resolvedFileUrl, within: resolvedDirUrl) else {
                            os_log("Refusing to open file outside task directoryUri", log: log, type: .error)
                            return
                        }
                    }
                    securityScopedUrl = uri.scheme == "urlbookmark" ? resolvedFileUrl : nil
                    filePath = resolvedFileUrl?.path
                } else {
                    filePath = getFilePath(for: task)
                }
            } else {
                filePath = getFilePath(for: task)
            }
        }
        guard let resolvedPath = filePath else {
            os_log("File path is nil", log: log, type: .info)
            return
        }
        let exists = if let scoped = securityScopedUrl {
            withSecurityScopedAccess(to: scoped) {
                FileManager.default.fileExists(atPath: resolvedPath)
            }
        } else {
            FileManager.default.fileExists(atPath: resolvedPath)
        }
        if !exists {
            os_log("File does not exist: %@", log: log, type: .info, resolvedPath)
            return
        }
        let mimeType = args[2] as? String
        success = doOpenFile(filePath: resolvedPath, mimeType: mimeType, securityScopedUrl: securityScopedUrl)
    }
    
    /**
     * Set WiFi requirement globally, based on requirement.
     *
     * Affects future tasks and reschedules enqueued, inactive tasks
     * with the new setting.
     * Reschedules active tasks if rescheduleRunning is true,
     * otherwise leaves those running with their prior setting
     *
     * - requirement is first argument (enum)
     * - rescheduleRunning is second argument (bool)
     *
     * Returns true if successful
     */
    private func methodRequireWiFi(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as! [Any]
        guard let newRequireWiFi = RequireWiFi(rawValue: args[0] as? Int ?? 0) else {
            result(false)
            return
        }
        let rescheduleRunning = args[1] as? Bool ?? false
        let alsoRestartUploads = args.count > 2 ? args[2] as? Bool ?? false : false
        WiFiQueue.shared.requireWiFiChange(requireWiFi: newRequireWiFi, rescheduleRunningTasks: rescheduleRunning, alsoRestartUploads: alsoRestartUploads)
        result(true)
    }
    
    /// Returns current globval setting for 'RequireWiFi' as an ordinal / rawValue
    private func methodGetRequireWiFiSetting(result: @escaping FlutterResult) {
        let defaults = UserDefaults.standard
        result(defaults.integer(forKey: BDPlugin.keyRequireWiFi))
    }
    
    /// Update the status of one chunk (part of a ParallelDownloadTask), and returns
    /// the status of the parent task based on the 'sum' of its children, or null
    /// if unchanged
    ///
    /// Arguments are the parent TaskId, chunk taskId, taskStatusOrdinal, exceptionJsonString, responseBody
    // MARK: - Native task_records SQLite backing for Dart Database / NativePersistentStorage

    enum TaskRecordDeleteTarget: Equatable {
        case all
        case byGroup(String)
        case byId(String)
        case byIds([String])
    }

    static func parseTaskRecordDeleteArgs(_ arguments: Any?) -> TaskRecordDeleteTarget? {
        guard let args = arguments as? [Any?], args.count == 3 else {
            return nil
        }
        let rawTaskId = args[0]
        let taskId: String?
        if rawTaskId == nil || rawTaskId is NSNull {
            taskId = nil
        } else if let str = rawTaskId as? String {
            taskId = str
        } else {
            return nil
        }

        let rawGroup = args[1]
        let group: String?
        if rawGroup == nil || rawGroup is NSNull {
            group = nil
        } else if let str = rawGroup as? String {
            group = str
        } else {
            return nil
        }

        let rawTaskIds = args[2]
        let taskIds: [String]?
        if rawTaskIds == nil || rawTaskIds is NSNull {
            taskIds = nil
        } else if let list = rawTaskIds as? [Any?] {
            var parsed = [String]()
            parsed.reserveCapacity(list.count)
            for item in list {
                guard let str = item as? String else { return nil }
                parsed.append(str)
            }
            taskIds = parsed
        } else {
            return nil
        }

        if let taskIds { return .byIds(taskIds) }
        if let taskId { return .byId(taskId) }
        if let group { return .byGroup(group) }
        return .all
    }

    private func methodTaskRecordStore(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [Any?],
              args.count >= 7,
              let taskId = args[0] as? String,
              let group = args[1] as? String,
              let statusOrdinal = (args[2] as? NSNumber)?.intValue,
              let progress = (args[3] as? NSNumber)?.doubleValue,
              let expectedFileSize = (args[4] as? NSNumber)?.int64Value,
              let creationTimeMs = (args[5] as? NSNumber)?.int64Value,
              let recordJson = args[6] as? String else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for taskRecordStore", details: nil))
            return
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard TaskStore.shared.upsertTaskRecord(
            StoredTaskRecordRow(
                taskId: taskId,
                group: group,
                statusOrdinal: statusOrdinal,
                progress: progress,
                expectedFileSize: expectedFileSize,
                creationTime: creationTimeMs,
                recordJson: recordJson,
                updatedAtMs: nowMs
            )
        ) else {
            result(FlutterError(code: "SQLITE_ERROR", message: "Failed to persist task record", details: nil))
            return
        }
        result(true)
    }

    private func methodTaskRecordGet(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let taskId = call.arguments as? String else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected String taskId", details: nil))
            return
        }
        result(TaskStore.shared.getTaskRecord(taskId: taskId)?.recordJson)
    }

    private func methodTaskRecordGetAll(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [Any?], args.count >= 2 else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for taskRecordGetAll", details: nil))
            return
        }
        let rawGroup = args[0]
        let group: String?
        if rawGroup == nil || rawGroup is NSNull {
            group = nil
        } else if let str = rawGroup as? String {
            group = str
        } else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected String? group", details: nil))
            return
        }
        let rawStatus = args[1]
        let statusOrdinal: Int?
        if rawStatus == nil || rawStatus is NSNull {
            statusOrdinal = nil
        } else if let num = rawStatus as? NSNumber {
            statusOrdinal = num.intValue
        } else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected Int? statusOrdinal", details: nil))
            return
        }
        let rows = TaskStore.shared.queryTaskRecords(group: group, statusOrdinal: statusOrdinal)
        result(rows.map { $0.recordJson })
    }

    private func methodTaskRecordDelete(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let target = Self.parseTaskRecordDeleteArgs(call.arguments) else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for taskRecordDelete", details: nil))
            return
        }
        switch target {
        case .byIds(let taskIds):
            _ = TaskStore.shared.deleteTaskRecordsByIds(taskIds)
        case .byId(let taskId):
            _ = TaskStore.shared.deleteTaskRecord(taskId: taskId)
        case .byGroup(let group):
            _ = TaskStore.shared.deleteAllTaskRecords(group: group)
        case .all:
            _ = TaskStore.shared.deleteAllTaskRecords(group: nil)
        }
        result(true)
    }

    private func methodTaskRecordVersion(result: @escaping FlutterResult) {
        let migrated = TaskStore.shared.getSetting(key: TaskStoreConstants.settingMigratedLocalStoreTaskRecords) == "1"
        result(["NativeSqlite", 1, migrated] as [Any])
    }

    private func methodTaskRecordSetMigrated(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let migrated = call.arguments as? Bool else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected Bool argument", details: nil))
            return
        }
        #if !DEBUG
        if !migrated {
            result(FlutterMethodNotImplemented)
            return
        }
        #endif
        if migrated {
            guard TaskStore.shared.putSetting(
                key: TaskStoreConstants.settingMigratedLocalStoreTaskRecords,
                value: "1",
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            ) else {
                result(FlutterError(code: "SQLITE_ERROR", message: "Failed to persist migration setting", details: nil))
                return
            }
        } else {
            _ = TaskStore.shared.deleteSetting(key: TaskStoreConstants.settingMigratedLocalStoreTaskRecords)
        }
        result(true)
    }

    /// Return the authorization status of a permission, passed as the rawValue of the
    /// [Permissionequest] enum
    private func methodPermissionStatus(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let rawValue = call.arguments as? Int,
              let permissionType = PermissionType(rawValue: rawValue) else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid PermissionType", details: nil))
            return
        }
        let status = await getPermissionStatus(for: permissionType)
        result(status.rawValue)
    }
    
    /// Request this permission, passed as the rawValue of the [Permissionequest] enum
    private func methodRequestPermission(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let rawValue = call.arguments as? Int,
              let permissionType = PermissionType(rawValue: rawValue) else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid PermissionType", details: nil))
            return
        }
        let status = await requestPermission(for: permissionType)
        result(status.rawValue)
    }
    
    /// Store or remove a configuration in shared preferences
    ///
    /// If the value is nil, the configuration is removed
    private func storeInUserDefaults(key: String, value: Any?, result: @escaping FlutterResult) {
        let defaults = UserDefaults.standard
        if value != nil {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        result(nil)
    }
    
    /// Configure the HoldingQueue (and create if necessary)
    private func methodConfigHoldingQueue(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let args = call.arguments as! [Any]
        if args.isEmpty {
            await TaskCoordinator.shared.disableHoldingQueue()
        } else {
            let maxConcurrent = args[0] as! Int
            let maxConcurrentByHost = args[1] as! Int
            let maxConcurrentByGroup = args[2] as! Int
            await TaskCoordinator.shared.configureHoldingQueue(
                maxConcurrent: maxConcurrent,
                maxConcurrentByHost: maxConcurrentByHost,
                maxConcurrentByGroup: maxConcurrentByGroup
            )
        }
        result(nil)
    }
    
    /// Sets or resets flag to force failing posting on background channel
    ///
    /// For testing only
    private func methodForceFailPostOnBackgroundChannel(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let value = call.arguments as? Bool else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected Bool argument", details: nil))
            return
        }
        BDPlugin.forceFailPostOnBackgroundChannel = value
        result(nil)
    }
    
    /// Tests the content-disposition and url translation
    ///
    /// For testing only
    private func methodTestSuggestedFilename(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [Any?],
              args.count >= 2,
              let taskJsonString = args[0] as? String,
              let contentDisposition = args[1] as? String,
              let task = taskFrom(jsonString: taskJsonString) else {
            result("")
            return
        }
        let resultTask = taskWithSuggestedFilenameFromResponseHeaders(task: task, responseHeaders: ["Content-Disposition" : contentDisposition], unique: true)
        result(resultTask.filename)
    }

    /// Returns currently delivered OS notifications for this app (for testing only)
    private func methodTestActiveNotifications(result: @escaping FlutterResult) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let categories = await center.notificationCategories()
        var actionsByCategory: [String: [String]] = [:]
        for category in categories {
            actionsByCategory[category.identifier] = category.actions.map { $0.title }
        }
        let items: [[String: Any]] = delivered.map { notification in
            let content = notification.request.content
            return [
                "id": notification.request.identifier,
                "title": content.title,
                "body": content.body,
                "categoryIdentifier": content.categoryIdentifier,
                "progress": -1,
                "progressMax": -1,
                "indeterminate": false,
                "actions": actionsByCategory[content.categoryIdentifier] ?? [],
                "isForeground": false
            ]
        }
        result(items)
    }

    /// Removes all delivered OS notifications and clears group notification state (for testing only)
    private func methodTestCancelAllNotifications(result: @escaping FlutterResult) {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        GroupNotification.removeAll()
        result(nil)
    }
    
    /// Store rawHandle for callbackDispatcher in UserDefaults
    private func methodRegisterCallbackDispatcher(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let defaults = UserDefaults.standard
        if let handle = (call.arguments as? NSNumber)?.int64Value {
            os_log("Registering callbackDispatcher handle %lld", log: log, type: .debug, handle)
            defaults.set(handle, forKey: BDPlugin.keyCallbackDispatcherRawHandle)
            postResult(result: result, value: true)
        } else {
            defaults.removeObject(forKey: BDPlugin.keyCallbackDispatcherRawHandle)
            postResult(result: result, value: false)
        }
    }

    /// Register a LogicalTaskHandler for [protocol]
    private func methodRegisterLogicalTaskHandler(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [Any],
              args.count >= 3,
              let protocolName = args[0] as? String,
              let rawHandle = (args[1] as? NSNumber)?.int64Value,
              let registerPlugins = args[2] as? Bool else {
            postResult(result: result, value: false)
            return
        }
        let ok = LogicalTaskManager.shared.registerHandler(
            protocolName: protocolName,
            rawHandle: rawHandle,
            registerPlugins: registerPlugins
        )
        postResult(result: result, value: ok)
    }

    /// Unregister a LogicalTaskHandler for [protocol]
    private func methodUnregisterLogicalTaskHandler(call: FlutterMethodCall, result: @escaping FlutterResult) {
        if let protocolName = call.arguments as? String {
            LogicalTaskManager.shared.unregisterHandler(protocolName: protocolName)
        }
        result(nil)
    }

    //MARK: UIApplicationDelegate

    /// Reconnects the background URLSession when the app is woken up by iOS, including from
    /// UIScene / FlutterImplicitEngineDelegate AppDelegates that forward directly to BDPlugin.
    @objc
    public static func handleEventsForBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) -> Bool {
        if identifier == UrlSessionDelegate.sessionIdentifier {
            os_log("Application asked to handleEventsForBackgroundURLSession", log: log, type: .info)
            UrlSessionDelegate.setBackgroundCompletionHandler(completionHandler)
            UrlSessionDelegate.createUrlSession()
            return true
        }
        return false
    }

    /// When the app restarts, recreate the urlSession if needed, and store the completion handler
    public func application(_ application: UIApplication,
                            handleEventsForBackgroundURLSession identifier: String,
                            completionHandler: @escaping () -> Void) -> Bool {
        return BDPlugin.handleEventsForBackgroundURLSession(identifier: identifier, completionHandler: completionHandler)
    }
    
    
    //MARK: UNUserNotificationCenterDelegate
    
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard ourCategories.contains(notification.request.content.categoryIdentifier) else {
            // Leave foreign notifications for the host app / other plugins to present
            return
        }
        if #available(iOS 14.0, *) {
            completionHandler(UNNotificationPresentationOptions.list)
        } else {
            completionHandler(UNNotificationPresentationOptions.alert)
        }
    }
    
    /// Respond to notification actions (general tap and button taps)
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard ourCategories.contains(response.notification.request.content.categoryIdentifier) else {
            // Only handle "our" categories, in case another plugin is a notification center delegate
            return
        }
        _Concurrency.Task { @MainActor in
            defer { completionHandler() }
            let userInfo = response.notification.request.content.userInfo
            if response.actionIdentifier == "cancel_action",
               let groupNotificationId = userInfo["groupNotificationId"] as? String {
                if let groupNotification = GroupNotification.existing(named: groupNotificationId) {
                    let runningIds = await groupNotification.runningTasks.map { $0.taskId }
                    if !runningIds.isEmpty {
                        _ = await TaskCoordinator.shared.cancel(taskIds: runningIds)
                    }
                }
                return
            }
            guard
                let taskAsJsonString = userInfo["task"] as? String,
                let task = taskFrom(jsonString: taskAsJsonString)
            else {
                os_log("No task for notification tap", log: log, type: .info)
                return
            }
            switch response.actionIdentifier {
            case "pause_action":
                if !(await self.pauseSingleTask(taskId: task.taskId)) {
                    os_log("Could not pause task in response to notification action", log: log, type: .info)
                }
                
            case "cancel_action":
                _ = await TaskCoordinator.shared.cancel(taskIds: [task.taskId])
                
            case "cancel_inactive_action":
                let wasTracked = await TaskCoordinator.shared.taskJsonString(forId: task.taskId) != nil
                _ = await TaskCoordinator.shared.cancel(taskIds: [task.taskId])
                if !wasTracked && !isLogicalTask(task: task) {
                    TaskCoordinator.shared.deleteResumeDataSync(taskId: task.taskId)
                    processStatusUpdate(task: task, status: .canceled)
                }
                
            case "resume_action":
                let notificationConfigString = userInfo["notificationConfig"] as? String
                if isLogicalTask(task: task) {
                    _ = await TaskCoordinator.shared.resume(
                        task: task,
                        taskJsonString: taskAsJsonString,
                        notificationConfigJsonString: notificationConfigString
                    )
                    break
                }
                if await TaskCoordinator.shared.isTaskKnownOrActive(taskId: task.taskId) {
                    os_log("TaskId %@ is already active; ignoring duplicate resume", log: log, type: .info, task.taskId)
                    break
                }
                let resumeDataAsBase64String = TaskCoordinator.shared.getResumeData(taskId: task.taskId)?.data ?? ""
                if resumeDataAsBase64String.isEmpty {
                    os_log("Resume data for taskId %@ no longer available: restarting", log: log, type: .info, task.taskId)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    _Concurrency.Task {
                        let ok = await TaskCoordinator.shared.enqueue(
                            taskJsonString: taskAsJsonString,
                            decodedTask: task,
                            notificationConfigJsonString: notificationConfigString,
                            resumeDataAsBase64String: resumeDataAsBase64String,
                            isResume: true
                        )
                        if !ok {
                            os_log("Could not enqueue taskId %@ to resume", log: log, type: .info, task.taskId)
                        }
                    }
                }
                
            case UNNotificationDefaultActionIdentifier:
                // general notification tap (no button)
                guard
                    let notificationType = userInfo["notificationType"] as? Int
                else {
                    os_log("No notificationType for notification tap", log: log, type: .info)
                    return
                }
                _ = postOnBackgroundChannel(method: "notificationTap", task: task, arg: notificationType)
                // check 'tapOpensfile'
                if notificationType == NotificationType.complete.rawValue {
                    guard let notificationConfigString = userInfo["notificationConfig"] as? String,
                          let notificationConfigData = notificationConfigString.data(using: .utf8),
                          let notificationConfig = try? JSONDecoder().decode(NotificationConfig.self, from: notificationConfigData)
                    else {
                        os_log("Could not extract notification config for notification tap on .complete", log: log, type: .info)
                        return
                    }
                    if notificationConfig.tapOpensFile {
                        var filePath: String? = nil
                        var securityScopedUrl: URL? = nil
                        if isUriTask(task: task) {
                            let unpacked = unpack(packedString: task.filename)
                            if let uri = unpacked.uri {
                                let resolvedFileUrl = decodeToFileUrl(uri: uri)
                                if let directoryUri = uriFromStringValue(maybePacked: task.directory) {
                                    if let resolvedDirUrl = decodeToFileUrl(uri: directoryUri),
                                       let resolvedFileUrl = resolvedFileUrl,
                                       isFileURL(resolvedFileUrl, within: resolvedDirUrl) {
                                        securityScopedUrl = uri.scheme == "urlbookmark" ? resolvedFileUrl : nil
                                        filePath = resolvedFileUrl.path
                                    } else {
                                        os_log("Refusing to open notification file outside task directoryUri", log: log, type: .error)
                                    }
                                } else {
                                    securityScopedUrl = uri.scheme == "urlbookmark" ? resolvedFileUrl : nil
                                    filePath = resolvedFileUrl?.path
                                }
                            } else {
                                filePath = getFilePath(for: task)
                            }
                        } else {
                            filePath = getFilePath(for: task)
                        }
                        if let filePath = filePath {
                            if !doOpenFile(filePath: filePath, mimeType: nil, securityScopedUrl: securityScopedUrl) {
                                os_log("Failed to open file on notification tap", log: log, type: .info)
                            }
                        } else {
                            os_log("Could not extract filePath for notification tap on .complete", log: log, type: .info)
                        }
                    }
                }
                // dismiss notification if it is a 'complete' or 'error' notification
                if notificationType == NotificationType.complete.rawValue || notificationType == NotificationType.error.rawValue {
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [response.notification.request.identifier])
                }
                
            default:
                do {}
            }
        }
    }
}
